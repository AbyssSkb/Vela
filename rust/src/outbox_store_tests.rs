use super::*;
use tempfile::TempDir;

const PEER: &str = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a";

fn fixture() -> (TempDir, OutboxStore) {
    let tmp = tempfile::tempdir().unwrap();
    let store = OutboxStore::open(tmp.path().join("outbox")).unwrap();
    (tmp, store)
}

fn source(tmp: &TempDir, name: &str, bytes: &[u8]) -> String {
    let path = tmp.path().join(name);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(&path, bytes).unwrap();
    path.into_os_string().into_string().unwrap()
}

fn queued(store: &OutboxStore, path: &str) -> Record {
    let mut record = store
        .prepare(PEER, &[path.to_owned()], "file", || false)
        .unwrap();
    record.status = Status::Waiting;
    store.save(&record).unwrap();
    record
}

#[test]
fn existing_queue_without_resume_capability_remains_deliverable() {
    let (tmp, store) = fixture();
    let mut record = queued(&store, &source(&tmp, "legacy", b"before upgrade"));
    record.offer.delivery.as_mut().unwrap().resume = false;
    store.save(&record).unwrap();
    let path = store.root.join(record.id()).join(MANIFEST);
    let manifest: serde_json::Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    assert!(manifest["record"]["offer"]["delivery"]
        .get("resume")
        .is_none());
    let restored = store.load().unwrap().pop().unwrap();
    assert_eq!(restored.status, Status::Waiting);
    assert_eq!(
        fs::read(&store.paths(&restored)[0]).unwrap(),
        b"before upgrade"
    );
}

#[test]
fn duplicate_names_survive_source_edits_deletion_and_restart() {
    let (tmp, store) = fixture();
    let paths = [
        source(&tmp, "private-one/报告.txt", b"first payload"),
        source(&tmp, "private-two/报告.txt", b"second payload"),
    ];
    let mut record = store.prepare(PEER, &paths, "batch", || false).unwrap();
    record.status = Status::Sending;
    record.offer.delivery.as_mut().unwrap().known = true;
    record.attempts = 2;
    store.save(&record).unwrap();
    let dir = store.root.join(record.id());
    let manifest = fs::read_to_string(dir.join(MANIFEST)).unwrap();
    for secret in [
        "private-one",
        "private-two",
        "first payload",
        "second payload",
    ] {
        assert!(!manifest.contains(secret));
    }
    fs::write(&paths[0], b"edited later").unwrap();
    fs::remove_file(&paths[1]).unwrap();
    let store = OutboxStore::open(store.root).unwrap();
    let records = store.load().unwrap();
    assert_eq!(records.len(), 1);
    let reloaded = &records[0];
    assert_eq!(reloaded.id(), record.id());
    assert_eq!(reloaded.status, Status::Waiting);
    assert_eq!(reloaded.attempts, 2);
    let tag = reloaded.offer.delivery.as_ref().unwrap();
    assert!(tag.known);
    let files = &reloaded.offer.header.files;
    assert_eq!(files[0].name, "报告.txt");
    assert_eq!(files[1].name, files[0].name);
    assert_eq!(reloaded.offer.header.size, 27);
    let snapshots = store.paths(reloaded);
    let mut combined = Sha256::new();
    for (i, expected) in [b"first payload".as_slice(), b"second payload"]
        .iter()
        .enumerate()
    {
        assert_eq!(snapshots[i], dir.join(PAYLOAD).join(i.to_string()));
        assert_eq!(fs::read(&snapshots[i]).unwrap(), *expected);
        let hash: [u8; 32] = Sha256::digest(expected).into();
        assert_eq!(reloaded.digests[i], hash);
        combined.update(hash);
    }
    assert_eq!(tag.digest, hex::encode(combined.finalize()));
    #[cfg(unix)]
    for path in [&store.root, &dir, &dir.join(PAYLOAD), &snapshots[0]] {
        assert_eq!(path.metadata().unwrap().permissions().mode() & 0o077, 0);
    }
}

#[test]
fn private_text_and_archives_are_independent_of_temporary_sources() {
    let (tmp, store) = fixture();
    let text = format!("{}界", "x".repeat(65535));
    for (kind, name, bytes) in [
        ("typed_text", "typed.txt", text.as_bytes()),
        ("text", "clip.txt", b"clipboard contents"),
        ("image", "image.png", b"\x89PNG"),
        ("clipboard_file", "clip.bin", b"\xff"),
        ("file", "folder.vela-folder.zip", b"PK\x03\x04"),
    ] {
        let path = source(&tmp, name, bytes);
        let mut record = store
            .prepare(PEER, std::slice::from_ref(&path), kind, || false)
            .unwrap();
        record.status = Status::Waiting;
        store.save(&record).unwrap();
        fs::remove_file(path).unwrap();
        assert_eq!(record.offer.header.name, name);
        assert_eq!(record.offer.header.kind, kind);
        assert_eq!(fs::read(&store.paths(&record)[0]).unwrap(), bytes);
        let expected = Sha256::digest(Sha256::digest(bytes));
        assert_eq!(
            record.offer.delivery.as_ref().unwrap().digest,
            hex::encode(expected)
        );
    }
    assert_eq!(store.load().unwrap().len(), 5);
}

#[test]
fn interruption_cannot_publish_unapproved_or_retired_snapshots() {
    let (tmp, store) = fixture();
    let path = source(&tmp, "input", b"test");
    let approved = queued(&store, &path);
    let staged = store.prepare(PEER, &[path], "file", || false).unwrap();
    assert!(!staged.status.pending());
    for prefix in [STAGING, RETIRED] {
        let dir = store.root.join(format!("{prefix}interrupted"));
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("0"), b"incomplete private bytes").unwrap();
    }
    fs::write(store.root.join("unrelated"), b"keep").unwrap();
    let records = store.load().unwrap();
    assert_eq!(records.len(), 1);
    assert_eq!(records[0].id(), approved.id());
    assert!(!store.root.join(staged.id()).exists());
    for prefix in [STAGING, RETIRED] {
        assert!(!store.root.join(format!("{prefix}interrupted")).exists());
    }
    store.remove(approved.id()).unwrap();
    assert!(store.save(&approved).is_err());
    assert!(store.load().unwrap().is_empty());
    assert_eq!(fs::read(store.root.join("unrelated")).unwrap(), b"keep");
}

#[test]
fn interrupted_legacy_is_unknown_and_expiry_has_its_own_retention_window() {
    let (tmp, store) = fixture();
    let path = source(&tmp, "input", b"data");
    let past = now_ms() - LIFETIME_MS;
    let mut legacy = queued(&store, &path);
    legacy.created_ms = past;
    legacy.status = Status::LegacyInFlight;
    store.save(&legacy).unwrap();
    let mut expired = queued(&store, &path);
    expired.created_ms = past;
    store.save(&expired).unwrap();
    let mut old = queued(&store, &path);
    old.status = Status::Delivered;
    write_manifest(&store.root.join(old.id()), &old, past).unwrap();
    for _ in 0..2 {
        let entries = store.load().unwrap();
        assert_eq!(entries.len(), 2);
        let unknown = entries
            .iter()
            .find(|item| item.id() == legacy.id())
            .unwrap();
        assert_eq!(unknown.status, Status::Unknown);
        assert_eq!(unknown.error.as_deref(), Some("result_unknown"));
        let timed_out = entries
            .iter()
            .find(|item| item.id() == expired.id())
            .unwrap();
        assert_eq!(timed_out.status, Status::Expired);
        for entry in &entries {
            assert!(!store.paths(entry)[0].exists());
            assert!(store.root.join(entry.id()).join(MANIFEST).is_file());
        }
        assert!(!store.root.join(old.id()).exists());
    }
}

#[test]
fn recovery_never_sends_missing_or_truncated_snapshots() {
    let (tmp, store) = fixture();
    let path = source(&tmp, "input", b"contents");
    let first = queued(&store, &path);
    let second = queued(&store, &path);
    fs::remove_file(&store.paths(&first)[0]).unwrap();
    fs::write(&store.paths(&second)[0], b"short").unwrap();
    let loaded = store.load().unwrap();
    assert_eq!(loaded.len(), 2);
    for item in loaded {
        assert_eq!(item.status, Status::Failed);
        assert_eq!(item.error.as_deref(), Some("source_changed"));
        assert!(!store.paths(&item)[0].exists());
    }
}

// Write a disk fixture independently of validation so recovery sees even
// structurally inconsistent records with an otherwise intact checksum.
fn disk_record(dir: &Path, record: &Record, completed_ms: Option<u64>) {
    fs::create_dir_all(dir).unwrap();
    let manifest = Manifest {
        record,
        completed_ms,
        checksum: checksum(record, completed_ms).unwrap(),
    };
    fs::write(dir.join(MANIFEST), serde_json::to_vec(&manifest).unwrap()).unwrap();
}

#[test]
fn invalid_metadata_cannot_redirect_a_send_or_escape_the_store() {
    let (tmp, store) = fixture();
    let path = source(&tmp, "outside/private", b"keep");
    let good = queued(&store, &path);
    // Admission checks the quota from valid manifests, so prepare both
    // records before simulating disk corruption.
    let mut damaged = queued(&store, &path);
    for index in 0..8 {
        let mut record = good.clone();
        let id = format!("{index:032x}");
        let dir = store.root.join(&id);
        record.offer.delivery.as_mut().unwrap().id = id;
        match index {
            0 => {
                record.offer.delivery.as_mut().unwrap().id = "../outside".into();
                assert!(store.paths(&record).is_empty());
                assert!(store.save(&record).is_err());
                assert!(store.remove(record.id()).is_err());
                assert!(store.clear_payload(record.id()).is_err());
            }
            1 => record.offer.delivery = None,
            2 => record.offer.header.name = "../outside/private".into(),
            3 => record.digests[0][0] ^= 1,
            4 => record.offer.delivery.as_mut().unwrap().id = good.id().into(),
            5 => record.peer = "not-a-device".into(),
            6 => record.offer.header.kind = "pair_mobile".into(),
            _ => record.digests.clear(),
        }
        disk_record(&dir, &record, None);
    }
    let manifest = store.root.join(damaged.id()).join(MANIFEST);
    let raw = fs::read_to_string(&manifest).unwrap();
    fs::write(manifest, raw.replace(PEER, &"a".repeat(64))).unwrap();
    damaged.error = Some("/private/source/path".into());
    assert!(store.save(&damaged).is_err());
    let broken = store.root.join("f".repeat(32));
    fs::create_dir(&broken).unwrap();
    fs::write(broken.join(MANIFEST), b"{").unwrap();
    let entries = store.load().unwrap();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].id(), good.id());
    assert_eq!(fs::read(path).unwrap(), b"keep");
}

#[cfg(unix)]
#[test]
fn symlink_inputs_directories_and_payloads_are_not_followed() {
    use std::os::unix::fs::symlink;
    let (tmp, store) = fixture();
    let path = source(&tmp, "outside/0", b"do not change");
    let outside = tmp.path().join("outside");
    let link = tmp.path().join("link");
    symlink(&outside, &link).unwrap();
    assert!(OutboxStore::open(link).is_err());
    let input = tmp.path().join("input");
    symlink(&path, &input).unwrap();
    assert!(store
        .prepare(PEER, &[input.to_str().unwrap().into()], "file", || false)
        .is_err());
    let directory = queued(&store, &path);
    let dir = store.root.join(directory.id());
    fs::remove_dir_all(&dir).unwrap();
    symlink(&outside, &dir).unwrap();
    assert!(store.save(&directory).is_err());
    assert!(store.clear_payload(directory.id()).is_err());
    store.remove(directory.id()).unwrap();
    let item = queued(&store, &path);
    let payload = store.root.join(item.id()).join(PAYLOAD);
    fs::remove_dir_all(&payload).unwrap();
    symlink(&outside, &payload).unwrap();
    let linked_file = queued(&store, &path);
    let copy = &store.paths(&linked_file)[0];
    fs::remove_file(copy).unwrap();
    symlink(&path, copy).unwrap();
    let recovered = store.load().unwrap();
    assert_eq!(recovered.len(), 2);
    assert!(recovered.iter().all(|entry| entry.status == Status::Failed));
    assert_eq!(fs::read(path).unwrap(), b"do not change");
    assert!(!outside.join(MANIFEST).exists());
}

#[test]
fn rejects_invalid_kinds_counts_text_encoding_and_oversized_headers() {
    let (tmp, store) = fixture();
    let input = source(&tmp, &"n".repeat(180), b"a");
    let one = std::slice::from_ref(&input);
    assert!(store
        .prepare(PEER, one, "folder_archive", || false)
        .is_err());
    assert!(store.prepare(PEER, one, "batch", || false).is_err());
    assert!(store.prepare(PEER, &[], "file", || false).is_err());
    assert!(store
        .prepare(PEER, &vec![input.clone(); 2], "image", || false)
        .is_err());
    assert!(store
        .prepare(PEER, &vec![input.clone(); 100], "batch", || false)
        .is_err());
    assert!(store
        .prepare(PEER, &vec![input.clone(); 101], "batch", || false)
        .is_err());
    assert!(store
        .prepare(PEER, &[tmp.path().to_str().unwrap().into()], "file", || {
            false
        })
        .is_err());
    for invalid in [b"\xff".as_slice(), b"\xe2\x82"] {
        fs::write(&input, invalid).unwrap();
        assert!(store.prepare(PEER, one, "text", || false).is_err());
        assert!(store.prepare(PEER, one, "typed_text", || false).is_err());
    }
    File::create(&input)
        .unwrap()
        .set_len(1024 * 1024 + 1)
        .unwrap();
    assert!(store.prepare(PEER, one, "typed_text", || false).is_err());
    assert_eq!(fs::read_dir(store.root).unwrap().count(), 0);
}

#[test]
fn cancellation_and_changes_during_copy_leave_no_snapshot() {
    let (tmp, store) = fixture();
    let input = source(&tmp, "large", &vec![42; 256 * 1024]);
    let copied_some = || {
        fs::read_dir(&store.root).unwrap().any(|entry| {
            entry
                .unwrap()
                .path()
                .join(PAYLOAD)
                .join("0")
                .metadata()
                .is_ok_and(|meta| meta.len() > 0)
        })
    };
    let paths = std::slice::from_ref(&input);
    for cancel in [true, false] {
        let error = store
            .prepare(PEER, paths, "file", || {
                if !copied_some() {
                    return false;
                }
                if cancel {
                    return true;
                }
                fs::write(&input, b"truncated").unwrap();
                false
            })
            .err()
            .unwrap();
        let expected = if cancel {
            FailureCode::Cancelled
        } else {
            FailureCode::SourceChanged
        };
        assert_eq!(FailureCode::of(&error), Some(expected));
        assert_eq!(fs::read_dir(&store.root).unwrap().count(), 0);
    }
}

#[test]
fn queue_quotas_include_unapproved_copies_and_exclude_retired_payloads() {
    let (tmp, store) = fixture();
    let path = source(&tmp, "input", b"a");
    let one = std::slice::from_ref(&path);
    let staged = store.prepare(PEER, one, "file", || false).unwrap();
    let full = Usage::default()
        .including(MAX_PENDING_BYTES - 1)
        .unwrap()
        .including(1)
        .unwrap();
    for bytes in [1, u64::MAX] {
        assert_eq!(
            FailureCode::of(&full.including(bytes).err().unwrap()),
            Some(FailureCode::StorageFull)
        );
    }
    let mut pending = staged.clone();
    pending.status = Status::Waiting;
    for index in 1..MAX_PENDING {
        pending.offer.delivery.as_mut().unwrap().id = format!("{index:032x}");
        let dir = store.root.join(pending.id());
        disk_record(&dir, &pending, None);
        fs::create_dir(dir.join(PAYLOAD)).unwrap();
        fs::write(dir.join(PAYLOAD).join("0"), b"a").unwrap();
    }
    let error = store.prepare(PEER, one, "file", || false).err().unwrap();
    assert_eq!(FailureCode::of(&error), Some(FailureCode::StorageFull));
    pending.status = Status::Delivered;
    store.save(&pending).unwrap();
    store.clear_payload(pending.id()).unwrap();
    let new = queued(&store, &path);
    assert_eq!(fs::read(&store.paths(&new)[0]).unwrap(), b"a");
}

#[test]
fn recovery_retains_only_the_most_recent_terminal_entries() {
    let (tmp, store) = fixture();
    let path = source(&tmp, "input", b"file");
    let mut record = queued(&store, &path);
    store.remove(record.id()).unwrap();
    record.status = Status::Delivered;
    let now = now_ms();
    for index in 0..=MAX_TERMINAL {
        record.offer.delivery.as_mut().unwrap().id = format!("{index:032x}");
        disk_record(
            &store.root.join(record.id()),
            &record,
            Some(now - index as u64),
        );
    }
    let retained = store.load().unwrap();
    assert_eq!(retained.len(), MAX_TERMINAL);
    assert!(!store.root.join(record.id()).exists());
    assert!(store.root.join("0".repeat(32)).is_dir());
}
