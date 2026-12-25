use super::*;
use crate::api::node::host::service::Receiver;
use crate::api::node::relay::RelayPower;

#[tokio::test]
async fn pause_interrupts_observers_without_closing_the_listener() {
    let dir = tempfile::tempdir().unwrap();
    let (node, _) = node(dir.path(), &generate_secret()).await;
    node.replace_trusted_peers(Vec::new()).await.unwrap();
    let host = Receiver::new(|| panic!("no offer"));
    assert!(host.park(&node).await.is_err());
    let presence = node.wait_presence_snapshot(0).await.unwrap().revision;
    let outbox = node.wait_outbox(0).await.unwrap().revision;
    let (request, snapshot, queue, _) = timeout(LIMIT, async {
        tokio::join!(
            node.next_request(),
            node.wait_presence_snapshot(presence),
            node.wait_outbox(outbox),
            async {
                tokio::task::yield_now().await;
                node.pause_observers(true);
            }
        )
    })
    .await
    .unwrap();
    for error in [request.err(), snapshot.err(), queue.err()] {
        assert_eq!(
            FailureCode::of(&error.unwrap()),
            Some(FailureCode::NodeClosed)
        );
    }
    node.pause_observers(false);
    assert_eq!(node.wait_outbox(0).await.unwrap().revision, outbox);
    assert!(!node.endpoint.is_closed());
    node.close().await;
}

#[tokio::test]
async fn offer_on_either_side_of_handoff_wakes_once_and_keeps_the_same_endpoint() {
    for already_queued in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let (sender, book) = node(dir.path(), &generate_secret()).await;
        let (mobile, _) = node(dir.path(), &generate_secret()).await;
        pair(&sender, &mobile).await;
        book.add_endpoint_info(mobile.endpoint.addr());
        let source = dir.path().join("arrival.txt");
        fs::write(&source, "kept in flight").unwrap();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let host = Receiver::new(move || tx.send(()).unwrap());
        mobile.pause_observers(true);
        if !already_queued {
            host.park(&mobile).await.unwrap();
        }
        let (sent, attached) = timeout(LIMIT, async {
            tokio::join!(submit(&sender, &mobile, &source), async {
                if already_queued {
                    mobile.offer_arrived.notified().await;
                    host.park(&mobile).await.unwrap();
                }
                rx.recv().await.unwrap();
                mobile.close().await;
                assert!(!mobile.endpoint.is_closed());
                let attached = host
                    .take(mobile.endpoint.id(), &RelayPower::new(&RelayMap::empty()))
                    .await
                    .unwrap()
                    .unwrap();
                assert!(Arc::ptr_eq(
                    &mobile.incoming_requests,
                    &attached.incoming_requests
                ));
                assert!(attached
                    .configure_delivery(dir.path().join("other").to_string_lossy().into_owned())
                    .await
                    .is_err());
                attached
                    .configure_delivery(dir.path().to_string_lossy().into_owned())
                    .await
                    .unwrap();
                attached
                    .replace_trusted_peers(vec![sender.id()])
                    .await
                    .unwrap();
                let saved = receive(&attached, dir.path()).await;
                assert_eq!(fs::read_to_string(saved).unwrap(), "kept in flight");
                attached
            })
        })
        .await
        .unwrap();
        assert!(sent.unwrap());
        assert!(rx.try_recv().is_err());
        assert!(mobile.next_request().await.is_err());
        attached.close().await;
        sender.close().await;
    }
}

#[tokio::test]
async fn sleeping_outbox_resumes_on_native_wake_without_dart_then_stops_cleanly() {
    let dir = tempfile::tempdir().unwrap();
    let secret = generate_secret();
    let (sender, book) = node(dir.path(), &secret).await;
    let (receiver, _) = node(dir.path(), &generate_secret()).await;
    pair(&sender, &receiver).await;
    let source = dir.path().join("queued.txt");
    fs::write(&source, "on wake").unwrap();
    assert!(!timeout(LIMIT, submit(&sender, &receiver, &source))
        .await
        .unwrap()
        .unwrap());
    let id = status(&sender, "waiting").await.id;
    sender.set_runtime_activity(true, true).await;
    sender.pause_observers(true);
    let host = Receiver::new(|| panic!("outgoing work must not wake Flutter"));
    host.park(&sender).await.unwrap();
    book.add_endpoint_info(receiver.endpoint.addr());
    host.update(false, true);
    let saved = receive(&receiver, dir.path()).await;
    assert_eq!(fs::read_to_string(saved).unwrap(), "on wake");
    let policy = RelayPower::new(&RelayMap::empty());
    let attached = host
        .take(sender.endpoint.id(), &policy)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(status(&attached, "delivered").await.id, id);
    attached.pause_observers(true);
    host.park(&attached).await.unwrap();
    host.stop();
    assert!(host
        .take(sender.endpoint.id(), &policy)
        .await
        .unwrap()
        .is_none());
    assert!(sender.endpoint.is_closed());
    let (restarted, _) = node(dir.path(), &secret).await;
    assert_eq!(status(&restarted, "delivered").await.id, id);
    restarted.close().await;
    receiver.close().await;
}

#[tokio::test]
async fn new_identity_or_relay_policy_cannot_inherit_parked_trust() {
    for change_key in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let (mobile, _) = node(dir.path(), &generate_secret()).await;
        mobile.replace_trusted_peers(Vec::new()).await.unwrap();
        mobile.pause_observers(true);
        let host = Receiver::new(|| panic!("no offer"));
        host.park(&mobile).await.unwrap();
        let (id, policy) = if change_key {
            (
                SecretKey::from_bytes(&[9; 32]).public(),
                RelayPower::new(&RelayMap::empty()),
            )
        } else {
            (mobile.endpoint.id(), RelayPower::custom(&RelayMap::empty()))
        };
        assert!(host.take(id, &policy).await.unwrap().is_none());
        assert!(mobile.endpoint.is_closed());
    }
}
