use super::*;
use crate::outbox_store::{OutboxStore, Status};
use std::sync::atomic::Ordering;

fn payload() -> Vec<u8> {
    (0..4 * 1024 * 1024)
        .map(|i| (i ^ (i >> 13)) as u8)
        .collect()
}

async fn interrupt(
    sender: &VelaNode,
    receiver: &VelaNode,
    destination: &Path,
    offer: &DeliveryHeader,
    wire: &[u8],
) -> u64 {
    let (_connection, mut send, mut recv) = open_offer(sender, receiver, offer).await;
    let request = receiver.next_request().await.unwrap();
    let job = receiver.new_transfer_job().unwrap();
    let target = destination.to_string_lossy().into_owned();
    let (result, offset) = tokio::join!(
        async {
            if offer.header.files.is_empty() {
                request.receive_file(target, &job, None).await.map(|_| ())
            } else {
                request.receive_files(target, &job, None).await.map(|_| ())
            }
        },
        async {
            assert_eq!(recv.read_u8().await.unwrap(), delivery::ACCEPT);
            let offset = recv.read_u64().await.unwrap();
            send.write_all(wire).await.unwrap();
            send.finish().unwrap();
            offset
        }
    );
    assert_eq!(
        FailureCode::of(&result.unwrap_err()),
        Some(FailureCode::Network)
    );
    assert!(fs::read_dir(destination).unwrap().next().is_none());
    offset
}

#[tokio::test]
async fn restart_seeks_across_batch_boundaries_and_publishes_without_overwriting() {
    timeout(LIMIT, async {
        let root = tempfile::tempdir().unwrap();
        let files = tempfile::tempdir().unwrap();
        let a = generate_secret();
        let b = generate_secret();
        let sender = start_local_test_node(a.clone()).await.unwrap();
        let (receiver, _) = node(root.path(), &b).await;
        pair(&sender, &receiver).await;
        let content = payload();
        let split = content.len() / 2;
        let first = root.path().join("1");
        let second = root.path().join("2");
        let name = "received.bin";
        fs::create_dir(&first).unwrap();
        fs::create_dir(&second).unwrap();
        let first = first.join(name);
        let second = second.join(name);
        fs::write(&first, b"prefix").unwrap();
        fs::write(&second, &content).unwrap();
        let store = OutboxStore::open(root.path().join(sender.id()).join("outbox")).unwrap();
        let paths = [
            first.to_str().unwrap().to_owned(),
            second.to_str().unwrap().to_owned(),
        ];
        let mut record = store
            .prepare(&receiver.id(), &paths, "batch", || false)
            .unwrap();
        record.status = Status::Sending;
        let offer = record.offer.clone();
        record.offer.delivery.as_mut().unwrap().known = true;
        store.save(&record).unwrap();
        let wire = [b"prefix".as_slice(), &record.digests[0], &content[..split]].concat();
        assert_eq!(
            interrupt(&sender, &receiver, files.path(), &offer, &wire).await,
            0
        );
        let parts = root.path().join(receiver.id()).join("inbox").join(format!(
            "{}-{}.parts",
            sender.id(),
            record.id()
        ));
        assert_eq!(parts.join("1").metadata().unwrap().len(), split as u64);
        fs::remove_file(first).unwrap();
        fs::remove_file(second).unwrap();
        sender.close().await;
        receiver.close().await;
        fs::write(files.path().join(name), "existing").unwrap();
        let (restored, book) = node(root.path(), &a).await;
        let (peer, _) = node(root.path(), &b).await;
        book.add_endpoint_info(peer.endpoint.addr());
        pair(&restored, &peer).await;
        let incoming = peer.next_request().await.unwrap();
        assert!(incoming.previously_accepted());
        let marker = files.path().join("complete.json");
        let saved = incoming
            .receive_files(
                files.path().to_string_lossy().into_owned(),
                &peer.new_transfer_job().unwrap(),
                Some(marker.to_string_lossy().into_owned()),
            )
            .await
            .unwrap();
        assert_eq!(fs::read(files.path().join(name)).unwrap(), b"existing");
        assert_eq!(fs::read(&saved[0]).unwrap(), b"prefix");
        assert_eq!(fs::read(&saved[1]).unwrap(), content);
        assert!(!parts.exists());
        let entries: Vec<serde_json::Value> =
            serde_json::from_slice(&fs::read(marker).unwrap()).unwrap();
        assert_eq!(entries[1]["path"], saved[1]);
        assert_eq!(entries[1]["sha256"], hex::encode(record.digests[1]));
        assert_eq!(
            status(&restored, "delivered").await.done,
            6 + content.len() as u64
        );
        let tail = (content.len() - split) as u64;
        assert_eq!(
            restored
                .presence
                .activity
                .sent_bytes
                .load(Ordering::Relaxed),
            tail
        );
        assert_eq!(
            peer.presence
                .activity
                .received_bytes
                .load(Ordering::Relaxed),
            tail
        );
        restored.close().await;
        peer.close().await;
    })
    .await
    .unwrap();
}

fn file_offer(content: &[u8]) -> DeliveryHeader {
    DeliveryHeader {
        header: RequestHeader {
            name: "payload.bin".into(),
            size: content.len() as u64,
            kind: "file".into(),
            files: vec![],
        },
        delivery: Some(DeliveryTag {
            id: "ec".repeat(16),
            digest: hex::encode(Sha256::digest(Sha256::digest(content))),
            known: false,
            resume: true,
        }),
    }
}

#[tokio::test]
async fn corrupt_checkpoint_restarts_once_from_zero_and_unpair_removes_private_data() {
    timeout(LIMIT, async {
        let root = tempfile::tempdir().unwrap();
        let files = tempfile::tempdir().unwrap();
        let sender = start_local_test_node(generate_secret()).await.unwrap();
        let (receiver, _) = node(root.path(), &generate_secret()).await;
        pair(&sender, &receiver).await;
        let content = payload();
        let split = content.len() / 2 + 137;
        let mut offer = file_offer(&content);
        let parts = root.path().join(receiver.id()).join("inbox").join(format!(
            "{}-{}.parts",
            sender.id(),
            "ec".repeat(16)
        ));
        assert_eq!(
            interrupt(&sender, &receiver, files.path(), &offer, &content[..split]).await,
            0
        );
        fs::write(parts.join("0"), vec![33; split]).unwrap();
        offer.delivery.as_mut().unwrap().known = true;
        let tail = [&content[split..], &Sha256::digest(&content)].concat();
        assert_eq!(
            interrupt(&sender, &receiver, files.path(), &offer, &tail).await,
            split as u64
        );
        assert!(!parts.exists());
        assert_eq!(
            interrupt(&sender, &receiver, files.path(), &offer, &content[..split]).await,
            0
        );
        assert!(parts.exists());
        receiver.replace_trusted_peers(vec![]).await.unwrap();
        assert!(!parts.exists());
        pair(&sender, &receiver).await;
        let (_conn, _send, mut recv) = open_offer(&sender, &receiver, &offer).await;
        assert_eq!(recv.read_u8().await.unwrap(), delivery::UNKNOWN);
        sender.close().await;
        receiver.close().await;
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn receipt_only_peer_always_gets_zero_and_explicit_cancellation_discards_partial() {
    timeout(LIMIT, async {
        let root = tempfile::tempdir().unwrap();
        let files = tempfile::tempdir().unwrap();
        let sender = start_local_test_node(generate_secret()).await.unwrap();
        let (receiver, _) = node(root.path(), &generate_secret()).await;
        pair(&sender, &receiver).await;
        let content = payload();
        let mut offer = file_offer(&content);
        let parts = root.path().join(receiver.id()).join("inbox").join(format!(
            "{}-{}.parts",
            sender.id(),
            "ec".repeat(16)
        ));
        offer.delivery.as_mut().unwrap().resume = false;
        assert_eq!(
            interrupt(
                &sender,
                &receiver,
                files.path(),
                &offer,
                &content[..600_000]
            )
            .await,
            0
        );
        assert!(!parts.exists());
        offer.delivery.as_mut().unwrap().known = true;
        offer.delivery.as_mut().unwrap().resume = true;
        let (conn, mut send, mut recv) = open_offer(&sender, &receiver, &offer).await;
        let incoming = receiver.next_request().await.unwrap();
        let job = receiver.new_transfer_job().unwrap();
        let (result, _) = tokio::join!(
            incoming.receive_file(files.path().to_string_lossy().into_owned(), &job, None),
            async {
                assert_eq!(recv.read_u8().await.unwrap(), delivery::ACCEPT);
                assert_eq!(recv.read_u64().await.unwrap(), 0);
                send.write_all(&content[..600_000]).await.unwrap();
                assert_eq!(recv.read_u8().await.unwrap(), 2);
                assert!(recv.read_u64().await.unwrap() > 0);
                conn.close(delivery::CANCELLED.into(), b"cancelled");
            }
        );
        assert_eq!(
            FailureCode::of(&result.unwrap_err()),
            Some(FailureCode::Cancelled)
        );
        assert!(!parts.exists());
        assert!(fs::read_dir(files.path()).unwrap().next().is_none());
        sender.close().await;
        receiver.close().await;
    })
    .await
    .unwrap();
}

#[tokio::test]
async fn unsolicited_offset_is_rejected_before_payload() {
    let root = tempfile::tempdir().unwrap();
    let (sender, book) = node(root.path(), &generate_secret()).await;
    let receiver = start_local_test_node(generate_secret()).await.unwrap();
    pair(&sender, &receiver).await;
    book.add_endpoint_info(receiver.endpoint.addr());
    let path = root.path().join("test");
    fs::write(&path, b"data").unwrap();
    let (sent, _) = timeout(LIMIT, async {
        tokio::join!(submit(&sender, &receiver, &path), async {
            let request = receiver.next_request().await.unwrap();
            let mut response = request.send.lock().await.take().unwrap();
            response.write_u8(delivery::ACCEPT).await.unwrap();
            response.write_u64(5).await.unwrap();
            request.wait_for_connection_close().await;
        })
    })
    .await
    .unwrap();
    assert!(sent
        .unwrap_err()
        .to_string()
        .contains("invalid receive offset"));
    assert_eq!(
        sender.presence.activity.sent_bytes.load(Ordering::Relaxed),
        0
    );
    assert_eq!(status(&sender, "failed").await.done, 0);
    sender.close().await;
    receiver.close().await;
}
