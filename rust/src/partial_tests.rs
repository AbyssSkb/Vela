use super::*;

fn exclusive() -> OwnedMutexGuard<()> {
    std::sync::Arc::new(tokio::sync::Mutex::new(()))
        .try_lock_owned()
        .unwrap()
}

fn name(id: u64) -> String {
    format!("{}-{id:032x}.parts", "ab".repeat(32))
}

#[test]
fn limits_include_other_receives_but_not_the_same_reservation_twice() {
    let root = tempfile::tempdir().unwrap();
    let first = root.path().join(name(0));
    fs::create_dir(&first).unwrap();
    fs::write(first.join("0"), b"test").unwrap();
    assert!(check_budget(&first, MAX_PENDING_BYTES).is_ok());
    let second = root.path().join(name(1));
    let error = check_budget(&second, MAX_PENDING_BYTES - 3).unwrap_err();
    assert_eq!(FailureCode::of(&error), Some(FailureCode::StorageFull));
    for id in 1..MAX_PENDING {
        fs::create_dir(root.path().join(name(id as u64))).unwrap();
    }
    let error = check_budget(&root.path().join(name(500)), 1).unwrap_err();
    assert_eq!(FailureCode::of(&error), Some(FailureCode::StorageFull));
}

#[tokio::test]
async fn holes_and_oversized_parts_do_not_skip_new_content() {
    let root = tempfile::tempdir().unwrap();
    let first = root.path().join(name(0));
    fs::create_dir(&first).unwrap();
    fs::write(first.join("0"), b"ok").unwrap();
    fs::write(first.join("1"), b"oversize").unwrap();
    fs::write(first.join("2"), b"old").unwrap();
    let parts = Parts::open(first.clone(), vec![2, 2, 3], exclusive()).unwrap();
    assert_eq!(parts.offset(), 2);
    assert_eq!(parts.file(1).await.unwrap().0, 0);
    assert_eq!(parts.file(2).await.unwrap().0, 0);
    assert_eq!(fs::read(first.join("2")).unwrap(), b"");
}

#[cfg(unix)]
#[test]
fn never_reuse_a_link_to_unrelated_content() {
    let root = tempfile::tempdir().unwrap();
    let other = root.path().join("keep");
    fs::write(&other, b"private").unwrap();
    let dir = root.path().join(name(0));
    fs::create_dir(&dir).unwrap();
    std::os::unix::fs::symlink(&other, dir.join("0")).unwrap();
    assert!(Parts::open(dir.clone(), vec![10], exclusive()).is_err());
    fs::remove_file(dir.join("0")).unwrap();
    fs::hard_link(&other, dir.join("0")).unwrap();
    assert!(Parts::open(dir.clone(), vec![10], exclusive()).is_err());
    clear(&dir).unwrap();
    assert_eq!(fs::read(other).unwrap(), b"private");
}

#[tokio::test]
async fn concurrent_name_collision_rolls_back_only_this_batch() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().join(name(0));
    fs::create_dir(&dir).unwrap();
    fs::write(dir.join("0"), b"a").unwrap();
    fs::write(dir.join("1"), b"b").unwrap();
    let parts = Parts::open(dir.clone(), vec![1, 1], exclusive()).unwrap();
    let files = vec![
        ("document".into(), 1, Sha256::digest(b"a").into()),
        ("document".into(), 1, Sha256::digest(b"b").into()),
    ];
    let batch = parts
        .prepare(root.path().into(), files, watch::channel(false).1)
        .await
        .unwrap();
    fs::write(root.path().join("document (1)"), b"created during transfer").unwrap();
    assert!(batch.publish().is_err());
    assert!(!root.path().join("document").exists());
    assert_eq!(
        fs::read(root.path().join("document (1)")).unwrap(),
        b"created during transfer"
    );
}

#[test]
fn volume_copy_checks_contents_and_cancellation_before_publication() {
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("0");
    let content = b"payload";
    fs::write(&source, content).unwrap();
    let digest = Sha256::digest(content).into();
    let (cancel, rx) = watch::channel(false);
    assert!(copy_to_volume(&source, root.path(), 7, [0; 32], &rx).is_err());
    let path = copy_to_volume(&source, root.path(), 7, digest, &rx).unwrap();
    assert_eq!(fs::read(&path).unwrap(), content);
    drop(path);
    cancel.send_replace(true);
    let error = copy_to_volume(&source, root.path(), 7, digest, &rx).unwrap_err();
    assert_eq!(FailureCode::of(&error), Some(FailureCode::Cancelled));
    assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
}
