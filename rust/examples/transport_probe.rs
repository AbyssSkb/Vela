//! Opt-in comparison only. No Vela identities, real files, discovery or relays.
use anyhow::{ensure, Result};
use iroh::{endpoint::presets, protocol::Router, Endpoint, EndpointAddr, RelayMode};
use iroh_blobs::{
    protocol::{ChunkRanges, ChunkRangesExt, GetRequest},
    store::fs::FsStore,
    BlobsProtocol, ALPN,
};
use std::{fs, net::Ipv4Addr, path::Path, time::Instant};

const SIZE: usize = 4 * 1024 * 1024;
const HALF: u64 = SIZE as u64 / 2;

fn disk_bytes(root: &Path) -> Result<u64> {
    let mut total = 0;
    for file in fs::read_dir(root)? {
        let file = file?;
        if file.file_type()?.is_dir() {
            total += disk_bytes(&file.path())?;
        } else {
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                total += file.metadata()?.blocks() * 512;
            }
            #[cfg(not(unix))]
            {
                total += file.metadata()?.len();
            }
        }
    }
    Ok(total)
}

async fn local_endpoint() -> Result<Endpoint> {
    Ok(Endpoint::builder(presets::Minimal)
        .clear_ip_transports()
        .bind_addr((Ipv4Addr::LOCALHOST, 0))?
        .relay_mode(RelayMode::Disabled)
        .bind()
        .await?)
}

#[tokio::main(worker_threads = 2)]
async fn main() -> Result<()> {
    let root = tempfile::tempdir()?;
    let source = root.path().join("source");
    let client = root.path().join("client");
    let payload: Vec<_> = (0..SIZE).map(|i| (i ^ (i >> 13)) as u8).collect();
    let file = root.path().join("test.bin");
    fs::write(&file, &payload)?;
    let sender = FsStore::load(&source).await?;
    let started = Instant::now();
    let tag = sender.add_path(file.canonicalize()?).await?;
    sender.sync_db().await?;
    let imported_ms = started.elapsed().as_millis();
    fs::remove_file(&file)?;
    let server = local_endpoint().await?;
    let addr = EndpointAddr::new(server.id()).with_ip_addr(server.bound_sockets()[0]);
    let router = Router::builder(server)
        .accept(ALPN, BlobsProtocol::new(&sender, None))
        .spawn();
    let first = {
        let receiver = FsStore::load(&client).await?;
        let endpoint = local_endpoint().await?;
        let conn = endpoint.connect(addr.clone(), ALPN).await?;
        let prefix = GetRequest::blob_ranges(tag.hash, ChunkRanges::chunks(..HALF / 1024));
        let stats = receiver.remote().execute_get(conn, prefix).await?;
        receiver.sync_db().await?;
        receiver.shutdown().await?;
        endpoint.close().await;
        stats.total_bytes_read()
    };
    let partial_disk = disk_bytes(&client)?;
    let receiver = FsStore::load(&client).await?;
    let local = receiver.remote().local(tag.hash).await?;
    ensure!(
        !local.is_complete() && local.local_bytes() == HALF,
        "partial range lost after reopening"
    );
    let endpoint = local_endpoint().await?;
    let conn = endpoint.connect(addr, ALPN).await?;
    let second = receiver
        .remote()
        .fetch(conn, tag.hash)
        .await?
        .total_bytes_read();
    ensure!(
        (HALF..HALF + 65536).contains(&first) && (HALF..HALF + 65536).contains(&second),
        "unexpected read counts: {first}, {second}"
    );
    ensure!(receiver.remote().local(tag.hash).await?.is_complete());
    ensure!(
        receiver.get_bytes(tag.hash).await?.as_ref() == payload,
        "resumed data differs"
    );
    receiver.shutdown().await?;
    endpoint.close().await;
    router.shutdown().await?;
    println!("iroh-blobs: verified {SIZE} bytes; imported in {imported_ms} ms; reads {first} + {second} bytes across restart; receiver disk {partial_disk} -> {} bytes; sender disk {} bytes", disk_bytes(&client)?, disk_bytes(&source)?);
    Ok(())
}
