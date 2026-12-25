use super::*;
use crate::protocol::TransferFileHeader;

const ALICE: &str = "1111111111111111111111111111111111111111111111111111111111111111";
const BOB: &str = "2222222222222222222222222222222222222222222222222222222222222222";

fn offer() -> RequestHeader {
    RequestHeader {
        name: "note.txt".into(),
        size: 4,
        kind: "file".into(),
        files: vec![],
    }
}

fn digest() -> [u8; 32] {
    Sha256::digest(Sha256::digest(b"note")).into()
}

fn tag() -> DeliveryTag {
    DeliveryTag {
        id: "0123456789abcdef0123456789abcdef".into(),
        digest: hex::encode(digest()),
        known: false,
        resume: false,
    }
}

async fn claim(inbox: &Arc<Inbox>, sender: &str, tag: &DeliveryTag) -> Claim {
    match inbox.admit(sender, &offer(), tag).await.unwrap() {
        Admission::Offer(claim) => claim,
        Admission::Reply(code) => panic!("expected offer, got {code}"),
    }
}

async fn reply(inbox: &Arc<Inbox>, sender: &str, tag: &DeliveryTag) -> u8 {
    match inbox.admit(sender, &offer(), tag).await.unwrap() {
        Admission::Reply(code) => code,
        Admission::Offer(_) => panic!("unexpected prompt"),
    }
}

#[tokio::test]
async fn expire_only_idle_partials_and_clean_orphans_without_reusing_consent() {
    let root = tempfile::tempdir().unwrap();
    let inbox = Inbox::open(root.path().into()).await.unwrap();
    let mut tag = tag();
    tag.resume = true;
    let header = RequestHeader {
        size: partial::MIN_SIZE,
        ..offer()
    };
    let Admission::Offer(claim) = inbox.admit(ALICE, &header, &tag).await.unwrap() else {
        panic!("missing offer")
    };
    let mut attempt = claim.take().unwrap();
    let parts = attempt.reserve().await.unwrap().unwrap();
    attempt.accept().await.unwrap();
    let path = root.path().join(format!("{}-{}.parts", ALICE, tag.id));
    fs::write(path.join("0"), b"saved prefix").unwrap();
    let now = now_ms() + LIFETIME_MS;
    assert!(!inbox.ledger.lock().await.expire_partial(now).unwrap());
    assert!(path.exists());
    drop((parts, attempt, claim));
    assert!(inbox.ledger.lock().await.expire_partial(now).unwrap());
    assert!(!path.exists());
    drop(inbox);
    fs::create_dir(&path).unwrap();
    let other = root.path().join(format!("{}-{}.parts", BOB, tag.id));
    fs::create_dir(&other).unwrap();
    fs::create_dir(root.path().join("unrelated.parts")).unwrap();
    let inbox = Inbox::open(root.path().into()).await.unwrap();
    assert!(!path.exists() && !other.exists());
    assert!(root.path().join("unrelated.parts").exists());
    tag.known = true;
    assert!(matches!(
        inbox.admit(ALICE, &header, &tag).await.unwrap(),
        Admission::Reply(delivery::UNKNOWN)
    ));
}

#[tokio::test]
async fn concurrent_prompts_are_exclusive_and_a_deferral_is_not_a_decline() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = Inbox::open(dir.path().join("inbox")).await.unwrap();
    let tag = tag();
    let header = offer();
    let (first, other) = tokio::join!(
        inbox.admit(ALICE, &header, &tag),
        inbox.admit(ALICE, &header, &tag)
    );
    let prompt = match (first.unwrap(), other.unwrap()) {
        (Admission::Offer(c), Admission::Reply(delivery::BUSY))
        | (Admission::Reply(delivery::BUSY), Admission::Offer(c)) => c,
        _ => panic!("expected exactly one prompt"),
    };
    assert!(!prompt.accepted());
    let mut changed = tag.clone();
    changed.digest = "aa".repeat(32);
    assert_eq!(reply(&inbox, ALICE, &changed).await, delivery::CONFLICT);
    // Dart still owns the request after defer(), but its attempt is released.
    drop(prompt.take().unwrap());
    let new = claim(&inbox, ALICE, &tag).await;
    assert!(!new.accepted());
    drop(new);
    assert!(!claim(&inbox, ALICE, &tag).await.accepted());
}

#[tokio::test]
async fn terminal_results_survive_restart_and_never_cross_sender_or_content() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("inbox");
    let inbox = Inbox::open(root.clone()).await.unwrap();
    let mut tag = tag();
    let marker = dir.path().join("complete.json");
    let files = vec![serde_json::json!({
        "path": dir.path().join("note.txt"), "size": 4,
        "sha256": hex::encode(Sha256::digest(b"note")),
    })];
    let saved = claim(&inbox, ALICE, &tag).await.take().unwrap();
    saved.accept().await.unwrap();
    saved
        .save(digest(), Some(marker.to_str().unwrap().into()), files, None)
        .await
        .unwrap();
    drop(saved);
    // Normal Dart journal cleanup must not erase the transport receipt.
    fs::remove_file(&marker).unwrap();
    inbox.forget(ALICE).await.unwrap();
    let declined = claim(&inbox, BOB, &tag).await.take().unwrap();
    declined.decline().await.unwrap();
    drop(declined);
    drop(inbox);

    let inbox = Inbox::open(root).await.unwrap();
    tag.known = true;
    assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::SAVED);
    assert_eq!(reply(&inbox, BOB, &tag).await, delivery::DECLINED);
    let mut changed = offer();
    changed.name = "renamed.txt".into();
    assert!(matches!(
        inbox.admit(ALICE, &changed, &tag).await.unwrap(),
        Admission::Reply(delivery::CONFLICT)
    ));
    tag.digest = "00".repeat(32);
    assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::CONFLICT);
    assert_eq!(reply(&inbox, BOB, &tag).await, delivery::CONFLICT);
}

#[tokio::test]
async fn only_an_interrupted_acceptance_can_resume_and_failure_ends_it() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("inbox");
    let inbox = Inbox::open(root.clone()).await.unwrap();
    let mut tag = tag();
    let accepted = claim(&inbox, ALICE, &tag).await.take().unwrap();
    accepted.accept().await.unwrap();
    assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::BUSY);
    drop(accepted); // connection lost before the peer read ACCEPT
    assert!(claim(&inbox, ALICE, &tag).await.accepted());
    drop(inbox);

    let inbox = Inbox::open(root.clone()).await.unwrap();
    tag.known = true;
    assert_eq!(reply(&inbox, BOB, &tag).await, delivery::UNKNOWN);
    let retry = claim(&inbox, ALICE, &tag).await;
    assert!(retry.accepted());
    let cancelled = retry.take().unwrap();
    cancelled.accept().await.unwrap();
    cancelled.fail().await.unwrap();
    drop(cancelled);
    drop(inbox);
    let inbox = Inbox::open(root).await.unwrap();
    for known in [false, true] {
        tag.known = known;
        assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::FAILED);
    }
}

#[tokio::test]
async fn invalid_keys_cannot_create_claims_or_choose_paths() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = Inbox::open(dir.path().join("inbox")).await.unwrap();
    let mut invalid = tag();
    for id in [
        "",
        "../x",
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "0123456789abcdef",
    ] {
        invalid.id = id.into();
        assert_eq!(reply(&inbox, ALICE, &invalid).await, delivery::CONFLICT);
    }
    let mut invalid = tag();
    invalid.digest = "zz".repeat(32);
    assert_eq!(reply(&inbox, ALICE, &invalid).await, delivery::CONFLICT);
    assert_eq!(reply(&inbox, "../peer", &tag()).await, delivery::CONFLICT);
    let mut missing = tag();
    missing.known = true;
    assert_eq!(reply(&inbox, ALICE, &missing).await, delivery::UNKNOWN);
}

#[tokio::test]
async fn batch_order_and_aggregate_are_both_bound_before_commit() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = Inbox::open(dir.path().join("inbox")).await.unwrap();
    let mut tag = tag();
    let first = Sha256::digest(b"one");
    let second = Sha256::digest(b"two");
    tag.digest = hex::encode(
        Sha256::new()
            .chain_update(first)
            .chain_update(second)
            .finalize(),
    );
    let mut header = RequestHeader {
        kind: "batch".into(),
        name: String::new(),
        size: 6,
        files: ["one", "two"]
            .map(|name| TransferFileHeader {
                name: name.into(),
                size: 3,
            })
            .into(),
    };
    let Admission::Offer(claim) = inbox.admit(ALICE, &header, &tag).await.unwrap() else {
        panic!("expected batch prompt");
    };
    let attempt = claim.take().unwrap();
    attempt.accept().await.unwrap();
    header.files.reverse();
    assert!(matches!(
        inbox.admit(ALICE, &header, &tag).await.unwrap(),
        Admission::Reply(delivery::CONFLICT)
    ));
    let marker = dir.path().join("complete.json");
    let wrong = Sha256::new()
        .chain_update(second)
        .chain_update(first)
        .finalize();
    let result = attempt
        .save(
            wrong.into(),
            Some(marker.to_str().unwrap().into()),
            vec![],
            None,
        )
        .await;
    assert_eq!(
        FailureCode::of(&result.unwrap_err()),
        Some(FailureCode::SaveFailed)
    );
    assert!(!marker.exists());
}

#[tokio::test]
async fn revoked_claims_cannot_commit_or_mutate_a_fresh_pairing() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("inbox");
    let inbox = Inbox::open(root.clone()).await.unwrap();
    let mut tag = tag();
    let stale = claim(&inbox, ALICE, &tag).await.take().unwrap();
    let other = claim(&inbox, BOB, &tag).await.take().unwrap();
    other.accept().await.unwrap();
    drop(other);
    inbox.forget(ALICE).await.unwrap();
    let renewed = claim(&inbox, ALICE, &tag).await.take().unwrap();
    assert!(stale.accept().await.is_err());
    renewed.accept().await.unwrap();
    inbox.forget(ALICE).await.unwrap();
    let marker = dir.path().join("complete.json");
    assert!(renewed
        .save(
            digest(),
            Some(marker.to_str().unwrap().into()),
            vec![],
            None
        )
        .await
        .is_err());
    assert!(!marker.exists());
    drop((stale, renewed, inbox));

    let inbox = Inbox::open(root.clone()).await.unwrap();
    tag.known = true;
    assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::UNKNOWN);
    assert!(claim(&inbox, BOB, &tag).await.accepted());
    inbox
        .retain_peers(&HashSet::from([ALICE.to_owned()]))
        .await
        .unwrap();
    drop(inbox);
    let inbox = Inbox::open(root).await.unwrap();
    assert_eq!(reply(&inbox, BOB, &tag).await, delivery::UNKNOWN);
}

#[tokio::test]
async fn handing_off_the_store_fences_late_completions_but_preserves_authorization() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("inbox");
    let inbox = Inbox::open(root.clone()).await.unwrap();
    let tag = tag();
    let late = claim(&inbox, ALICE, &tag).await.take().unwrap();
    late.accept().await.unwrap();
    inbox.close().await;
    let next = Inbox::open(root.clone()).await.unwrap();
    assert!(claim(&next, ALICE, &tag).await.accepted());
    assert!(late.save(digest(), None, vec![], None).await.is_err());
    assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::BUSY);
    drop(next);
    let restarted = Inbox::open(root).await.unwrap();
    assert!(claim(&restarted, ALICE, &tag).await.accepted());
}

#[tokio::test]
async fn live_receipts_survive_capacity_pressure_and_abandoned_slots_are_reused() {
    let dir = tempfile::tempdir().unwrap();
    let inbox = Inbox::open(dir.path().join("inbox")).await.unwrap();
    let saved = claim(&inbox, ALICE, &tag()).await.take().unwrap();
    saved.accept().await.unwrap();
    saved.save(digest(), None, vec![], None).await.unwrap();
    drop(saved);
    let mut pending = Vec::new();
    let mut next = tag();
    for i in 1..MAX_ENTRIES {
        next.id = format!("{i:032x}");
        pending.push(claim(&inbox, BOB, &next).await);
    }
    next.id = "00".repeat(16);
    assert_eq!(reply(&inbox, BOB, &next).await, delivery::BUSY);
    assert_eq!(reply(&inbox, ALICE, &tag()).await, delivery::SAVED);
    drop(pending.pop());
    assert!(!claim(&inbox, BOB, &next).await.accepted());
}

#[tokio::test]
async fn authorization_expires_before_the_duplicate_suppression_window() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("inbox");
    let inbox = Inbox::open(root.clone()).await.unwrap();
    let mut tag = tag();
    let attempt = claim(&inbox, ALICE, &tag).await.take().unwrap();
    attempt.accept().await.unwrap();
    attempt
        .update(|receipt, path| {
            receipt.updated_ms = now_ms() - LIFETIME_MS - 1000;
            receipt.write(path)
        })
        .await
        .unwrap();
    drop((inbox, attempt));
    let inbox = Inbox::open(root).await.unwrap();
    assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::UNKNOWN);
    tag.known = true;
    assert_eq!(reply(&inbox, ALICE, &tag).await, delivery::UNKNOWN);
}

#[tokio::test]
async fn a_receipt_copied_under_another_identity_cannot_authorize_a_transfer() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("inbox");
    let inbox = Inbox::open(root.clone()).await.unwrap();
    let tag = tag();
    let attempt = claim(&inbox, ALICE, &tag).await.take().unwrap();
    attempt.accept().await.unwrap();
    let from = attempt.key.path(&root);
    drop((attempt, inbox));
    let to = Key {
        sender: BOB.into(),
        id: tag.id,
    }
    .path(&root);
    fs::rename(from, to).unwrap();
    assert!(Inbox::open(root).await.is_err());
}

#[tokio::test]
async fn restart_between_marker_and_receipt_never_reoffers_or_guesses_success() {
    for (marker_contents, expected) in [
        (Some("[{\"size\":4}]"), delivery::SAVED),
        (Some("[{\"size\":3}]"), delivery::UNKNOWN),
        (None, delivery::UNKNOWN),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("inbox");
        let inbox = Inbox::open(root.clone()).await.unwrap();
        let tag = tag();
        let attempt = claim(&inbox, ALICE, &tag).await.take().unwrap();
        attempt.accept().await.unwrap();
        let marker = dir.path().join("complete.json");
        let intent = Decision::Saving {
            marker: marker.clone(),
            sha256: hex::encode(Sha256::digest(b"[{\"size\":4}]")),
        };
        attempt
            .update(move |receipt, path| receipt.record(path, intent))
            .await
            .unwrap();
        if let Some(contents) = marker_contents {
            fs::write(&marker, contents).unwrap();
        }
        drop((attempt, inbox));

        let inbox = Inbox::open(root.clone()).await.unwrap();
        assert_eq!(reply(&inbox, ALICE, &tag).await, expected);
        drop(inbox);
        if marker_contents.is_some() {
            fs::remove_file(marker).unwrap();
        }
        let inbox = Inbox::open(root).await.unwrap();
        assert_eq!(reply(&inbox, ALICE, &tag).await, expected);
    }
}
