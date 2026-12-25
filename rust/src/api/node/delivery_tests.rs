use super::*;
use crate::protocol::{delivery, DeliveryHeader, DeliveryTag};
use iroh::address_lookup::memory::MemoryLookup;
use sha2::Sha256;
use std::{fs, path::Path, time::Duration};
use tokio::time::timeout;

const LIMIT: Duration = Duration::from_secs(10);

#[path = "host_tests.rs"]
mod host_lifecycle;
#[path = "resume_tests.rs"]
mod resume;

async fn node(root: &Path, secret: &[u8]) -> (VelaNode, MemoryLookup) {
    let book = MemoryLookup::new();
    let endpoint = Endpoint::builder(presets::Minimal)
        .secret_key(SecretKey::from_bytes(secret.try_into().unwrap()))
        .relay_mode(RelayMode::Disabled)
        .address_lookup(book.clone())
        .alpns(vec![alpn::TRANSFER.to_vec(), alpn::PRESENCE.to_vec()])
        .bind()
        .await
        .unwrap();
    let node =
        runtime::start_node_with_endpoint(endpoint, relay::RelayPower::new(&RelayMap::empty()));
    node.configure_delivery(root.to_string_lossy().into_owned())
        .await
        .unwrap();
    (node, book)
}

async fn pair(a: &VelaNode, b: &VelaNode) {
    b.replace_trusted_peers(vec![a.id()]).await.unwrap();
    a.replace_trusted_peers(vec![b.id()]).await.unwrap();
}

async fn submit(a: &VelaNode, b: &VelaNode, source: &Path) -> Result<bool> {
    a.new_transfer_job()?
        .submit(
            b.id(),
            vec![source.to_string_lossy().into_owned()],
            "file".into(),
        )
        .await
}

async fn status(node: &VelaNode, expected: &str) -> OutboxItem {
    timeout(LIMIT, async {
        let mut revision = 0;
        loop {
            let mut snapshot = node.wait_outbox(revision).await.unwrap();
            if snapshot.entries.len() == 1 && snapshot.entries[0].status == expected {
                return snapshot.entries.pop().unwrap();
            }
            revision = snapshot.revision;
        }
    })
    .await
    .unwrap()
}

async fn receive(node: &VelaNode, root: &Path) -> String {
    let request = timeout(LIMIT, node.next_request()).await.unwrap().unwrap();
    request
        .receive_file(
            root.to_string_lossy().into_owned(),
            &node.new_transfer_job().unwrap(),
            Some(root.join("completion.json").to_string_lossy().into_owned()),
        )
        .await
        .unwrap()
}

#[tokio::test]
async fn offline_snapshot_survives_source_removal_and_restarts_only_after_trust() {
    let dir = tempfile::tempdir().unwrap();
    let secret = generate_secret();
    let (sender, _) = node(dir.path(), &secret).await;
    let (receiver, _) = node(dir.path(), &generate_secret()).await;
    pair(&sender, &receiver).await;
    let path = dir.path().join("local.txt");
    fs::write(&path, "captured").unwrap();
    assert!(!timeout(LIMIT, submit(&sender, &receiver, &path))
        .await
        .unwrap()
        .unwrap());
    let queued = status(&sender, "waiting").await;
    fs::remove_file(&path).unwrap();
    sender.close().await;
    let (restored, book) = node(dir.path(), &secret).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    assert_eq!(status(&restored, "waiting").await.id, queued.id);
    assert!(timeout(Duration::from_millis(120), receiver.next_request())
        .await
        .is_err());
    restored
        .replace_trusted_peers(vec![receiver.id()])
        .await
        .unwrap();
    let saved = receive(&receiver, dir.path()).await;
    assert_eq!(fs::read_to_string(saved).unwrap(), "captured");
    let delivered = status(&restored, "delivered").await;
    assert_eq!(delivered.id, queued.id);
    assert_eq!(delivered.done, 8);
    assert!(restored.retry_delivery(delivered.id.clone()).await.is_err());
    restored.dismiss_delivery(delivered.id).await.unwrap();
    assert!(restored.wait_outbox(0).await.unwrap().entries.is_empty());
    restored.close().await;
    receiver.close().await;
}

#[tokio::test]
async fn new_network_retries_a_transient_deferral_and_explicit_decline_is_final() {
    let dir = tempfile::tempdir().unwrap();
    let (sender, book) = node(dir.path(), &generate_secret()).await;
    let (receiver, _) = node(dir.path(), &generate_secret()).await;
    pair(&sender, &receiver).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    let path = dir.path().join("send.txt");
    fs::write(&path, "defer me").unwrap();
    let (queued, _) = timeout(LIMIT, async {
        tokio::join!(submit(&sender, &receiver, &path), async {
            receiver
                .next_request()
                .await
                .unwrap()
                .defer()
                .await
                .unwrap()
        })
    })
    .await
    .unwrap();
    assert!(!queued.unwrap());
    let entry = status(&sender, "waiting").await;
    sender.network_change(false).await;
    let offer = timeout(Duration::from_secs(2), receiver.next_request())
        .await
        .unwrap()
        .unwrap();
    assert!(!offer.previously_accepted());
    offer.decline().await.unwrap();
    assert_eq!(status(&sender, "declined").await.id, entry.id);
    assert!(sender.retry_delivery(entry.id).await.is_err());
    sender.close().await;
    receiver.close().await;
}

#[tokio::test]
async fn cancel_unpair_and_repair_cannot_revive_a_waiting_delivery() {
    let dir = tempfile::tempdir().unwrap();
    let secret = generate_secret();
    let (sender, book) = node(dir.path(), &secret).await;
    let (receiver, _) = node(dir.path(), &generate_secret()).await;
    pair(&sender, &receiver).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    let path = dir.path().join("cancel.txt");
    fs::write(&path, "private").unwrap();
    sender.set_runtime_activity(true, true).await;
    for action in ["cancel", "remove", "repair"] {
        assert!(!submit(&sender, &receiver, &path).await.unwrap());
        let id = status(&sender, "waiting").await.id;
        match action {
            "cancel" => sender.cancel_delivery(id).await.unwrap(),
            "remove" => {
                sender.replace_trusted_peers(Vec::new()).await.unwrap();
                sender
                    .replace_trusted_peers(vec![receiver.id()])
                    .await
                    .unwrap();
            }
            _ => {
                sender.begin_pairing(receiver.id()).await.unwrap();
                sender.end_pairing(receiver.id()).await.unwrap();
            }
        }
        assert!(sender.wait_outbox(0).await.unwrap().entries.is_empty());
    }
    sender.close().await;
    let (restored, book) = node(dir.path(), &secret).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    restored
        .replace_trusted_peers(vec![receiver.id()])
        .await
        .unwrap();
    assert!(restored.wait_outbox(0).await.unwrap().entries.is_empty());
    assert!(timeout(Duration::from_millis(120), receiver.next_request())
        .await
        .is_err());
    restored.close().await;
    receiver.close().await;
}

#[tokio::test]
async fn cancel_during_acceptance_releases_the_sender_and_interrupts_the_offer() {
    let dir = tempfile::tempdir().unwrap();
    let (sender, book) = node(dir.path(), &generate_secret()).await;
    let (receiver, _) = node(dir.path(), &generate_secret()).await;
    pair(&sender, &receiver).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    let path = dir.path().join("cancel.txt");
    fs::write(&path, "private").unwrap();
    let (result, _) = timeout(LIMIT, async {
        tokio::join!(submit(&sender, &receiver, &path), async {
            let offer = receiver.next_request().await.unwrap();
            let item = status(&sender, "sending").await;
            sender.cancel_delivery(item.id).await.unwrap();
            offer.wait_for_connection_close().await;
        })
    })
    .await
    .unwrap();
    assert_eq!(
        FailureCode::of(&result.unwrap_err()),
        Some(FailureCode::Cancelled)
    );
    assert!(sender.wait_outbox(0).await.unwrap().entries.is_empty());
    sender.close().await;
    receiver.close().await;
}

#[tokio::test]
async fn legacy_receipt_loss_never_resends_even_after_restart() {
    let dir = tempfile::tempdir().unwrap();
    let secret = generate_secret();
    let (sender, book) = node(dir.path(), &secret).await;
    let receiver = start_local_test_node(generate_secret()).await.unwrap();
    pair(&sender, &receiver).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    let source = dir.path().join("legacy.txt");
    fs::write(&source, "one").unwrap();
    let (sent, _) = timeout(LIMIT, async {
        tokio::join!(submit(&sender, &receiver, &source), async {
            let request = receiver.next_request().await.unwrap();
            let mut send = request.send.lock().await.take().unwrap();
            send.write_u8(delivery::LEGACY).await.unwrap();
            let mut data = [0; 35];
            request
                .recv
                .lock()
                .await
                .take()
                .unwrap()
                .read_exact(&mut data)
                .await
                .unwrap();
            assert_eq!(&data[..3], b"one");
            request._connection.close(0u32.into(), b"receipt lost");
        })
    })
    .await
    .unwrap();
    assert_eq!(
        FailureCode::of(&sent.unwrap_err()),
        Some(FailureCode::ResultUnknown)
    );
    let item = status(&sender, "unknown").await;
    sender.close().await;
    let (restored, book) = node(dir.path(), &secret).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    restored
        .replace_trusted_peers(vec![receiver.id()])
        .await
        .unwrap();
    assert_eq!(status(&restored, "unknown").await.id, item.id);
    assert!(restored.retry_delivery(item.id).await.is_err());
    restored.network_change(false).await;
    assert!(timeout(Duration::from_millis(120), receiver.next_request())
        .await
        .is_err());
    restored.close().await;
    receiver.close().await;
}

async fn open_offer(
    sender: &VelaNode,
    receiver: &VelaNode,
    offer: &DeliveryHeader,
) -> (
    iroh::endpoint::Connection,
    iroh::endpoint::SendStream,
    iroh::endpoint::RecvStream,
) {
    let conn = sender
        .endpoint
        .connect(receiver.endpoint.addr(), alpn::TRANSFER)
        .await
        .unwrap();
    let (mut send, recv) = conn.open_bi().await.unwrap();
    let header = serde_json::to_vec(offer).unwrap();
    send.write_u32(header.len() as u32).await.unwrap();
    send.write_all(&header).await.unwrap();
    (conn, send, recv)
}

#[tokio::test]
async fn replay_after_receiver_restart_recovers_the_receipt_without_a_second_save() {
    let root = tempfile::tempdir().unwrap();
    let files = tempfile::tempdir().unwrap();
    let sender = start_local_test_node(generate_secret()).await.unwrap();
    let key = generate_secret();
    let (receiver, _) = node(root.path(), &key).await;
    pair(&sender, &receiver).await;
    let payload = b"file bytes";
    let checksum = Sha256::digest(payload);
    let mut header = DeliveryHeader {
        header: RequestHeader {
            name: "received.txt".into(),
            size: payload.len() as u64,
            kind: "file".into(),
            files: Vec::new(),
        },
        delivery: Some(DeliveryTag {
            id: "12".repeat(16),
            digest: hex::encode(Sha256::digest(checksum)),
            known: false,
            resume: false,
        }),
    };
    let (conn, mut send, mut recv) = open_offer(&sender, &receiver, &header).await;
    let saved = timeout(LIMIT, async {
        let (saved, _) = tokio::join!(receive(&receiver, files.path()), async {
            assert_eq!(recv.read_u8().await.unwrap(), delivery::ACCEPT);
            assert_eq!(recv.read_u64().await.unwrap(), 0);
            send.write_all(payload).await.unwrap();
            send.write_all(&checksum).await.unwrap();
            send.finish().unwrap();
            // Deliberately never read the final response.
        });
        saved
    })
    .await
    .unwrap();
    assert_eq!(fs::read(saved).unwrap(), payload);
    conn.close(0u32.into(), b"receipt lost");
    receiver.close().await;
    fs::remove_file(files.path().join("completion.json")).unwrap();
    let (receiver, _) = node(root.path(), &key).await;
    receiver
        .replace_trusted_peers(vec![sender.id()])
        .await
        .unwrap();
    header.delivery.as_mut().unwrap().known = true;
    for expected in [delivery::SAVED, delivery::CONFLICT] {
        let (_conn, _send, mut recv) = open_offer(&sender, &receiver, &header).await;
        assert_eq!(
            timeout(LIMIT, recv.read_u8()).await.unwrap().unwrap(),
            expected
        );
        header.delivery.as_mut().unwrap().digest = "ff".repeat(32);
    }
    assert!(timeout(Duration::from_millis(100), receiver.next_request())
        .await
        .is_err());
    assert_eq!(fs::read_dir(files.path()).unwrap().count(), 1);
    sender.close().await;
    receiver.close().await;
}
