// Compiled as an example of the checked-out Rust crate, using its lockfile.
// stdin/stdout is a private pipe to the driver; no device codes in logs.
use anyhow::{Context, Result};
use rust_lib_vela::api::node::{generate_secret, start_node};
use std::io::{self, BufRead};
use std::time::Duration;

#[tokio::main]
async fn main() -> Result<()> {
    let node = start_node(generate_secret()).await?;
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
    for path in commands {
        let job = node.new_transfer_job()?;
        let send = job.send_file(id.clone(), path?, "file".into());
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
