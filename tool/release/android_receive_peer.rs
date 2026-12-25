// Compiled as an example of the checked-out Rust crate, using its lockfile.
// stdin/stdout is a private pipe to the driver; no device codes in logs.
use anyhow::{bail, ensure, Context, Result};
use rust_lib_vela::api::node::{generate_secret, start_node};
use std::io::{self, BufRead};
use std::time::Duration;

#[tokio::main]
async fn main() -> Result<()> {
    let node = start_node(generate_secret()).await?;
    node.configure_delivery(std::env::args().nth(1).context("no delivery directory")?)
        .await?;
    let name = "Desktop fixture".to_owned();
    let kind = "desktop".to_owned();
    node.set_device_info(name.clone(), kind.clone()).await?;
    node.wait_until_online().await;
    println!("online");
    let input = io::stdin();
    let mut commands = input.lock().lines();
    let id = commands.next().context("no receiver")??;
    node.begin_pairing(id.clone()).await?;
    let pairing = node.begin_outgoing_pairing(id.clone()).await?;
    pairing.request(name, kind).await?;
    node.replace_trusted_peers(vec![id.clone()]).await?;
    node.end_pairing(id.clone()).await?;
    println!("paired");
    for command in commands {
        let path = command?;
        if path == "wait-until-reachable" {
            tokio::time::timeout(Duration::from_secs(75), async {
                while node.check_peer_fresh(id.clone()).await.is_err() {
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
            })
            .await
            .context("paired phone did not return after reboot")?;
            println!("reachable");
            continue;
        }
        let job = node.new_transfer_job()?;
        if let Some(source) = path.strip_prefix("queue:") {
            // This is the fixture's only durable submission. Subsequent attempts
            // must come from the production worker, not another driver command.
            ensure!(
                !job.submit(id.clone(), vec![source.to_owned()], "file".into())
                    .await?,
                "delivery completed while Android was stopped"
            );
            let queued = node.wait_outbox(0).await?;
            let [entry] = queued.entries.as_slice() else {
                bail!("expected one queued transfer")
            };
            ensure!(entry.status == "waiting" && entry.peer_id == id);
            println!("queued");
            let mut revision = queued.revision;
            loop {
                let snapshot = node.wait_outbox(revision).await?;
                revision = snapshot.revision;
                let [current] = snapshot.entries.as_slice() else {
                    bail!("queued transfer disappeared or duplicated")
                };
                ensure!(current.id == entry.id);
                match current.status.as_str() {
                    "waiting" | "sending" => continue,
                    "delivered" => break,
                    _ => bail!("queued transfer did not receive a receipt"),
                }
            }
            println!("sent");
            continue;
        }
        // Keep the direct v3 path covered independently of durable delivery.
        let send = job.send_file(id.clone(), path, "file".into());
        tokio::pin!(send);
        let mut observed = false;
        loop {
            tokio::select! {
                result = &mut send => { result?; break; },
                _ = tokio::time::sleep(Duration::from_millis(20)), if !observed => {
                    let progress = job.progress();
                    if progress.done > 0 && progress.done < progress.total {
                        // Sender progress acknowledges bytes written by the real receiver.
                        println!("receiving");
                        observed = true;
                    }
                }
            }
        }
        println!("sent");
    }
    node.close().await;
    Ok(())
}
