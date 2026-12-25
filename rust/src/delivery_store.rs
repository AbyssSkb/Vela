//! Files in this tree belong to one local endpoint, not to the peer.
use crate::failure_code::FailureCode;
use anyhow::{ensure, Context, Result};
use serde::{de::DeserializeOwned, Serialize};
use std::{
    fs::{self, File},
    io::Read,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

pub(crate) const LIFETIME_MS: u64 = 7 * 24 * 60 * 60 * 1000;
pub(crate) const MAX_PENDING_BYTES: u64 = 32 * 1024 * 1024 * 1024;
pub(crate) const MAX_PENDING: usize = 128;

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

pub(crate) fn valid_id(id: &str, bytes: usize) -> bool {
    id.len() == bytes * 2
        && id
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub(crate) fn check_space(dir: &Path, required: u64) -> Result<()> {
    let free = crate::api::folder::directory_space(dir)?;
    if free.saturating_sub(256 * 1024 * 1024) < required || free < 256 * 1024 * 1024 {
        return Err(FailureCode::StorageFull.error("not enough space to keep a local copy"));
    }
    Ok(())
}

pub(crate) fn write_atomic(path: &Path, value: &impl Serialize) -> Result<()> {
    let parent = path.parent().context("missing delivery directory")?;
    let mut temporary = tempfile::NamedTempFile::new_in(parent)?;
    serde_json::to_writer(temporary.as_file_mut(), value)?;
    temporary.as_file().sync_all()?;
    temporary.persist(path).map_err(|e| e.error)?;
    #[cfg(unix)]
    File::open(parent)?.sync_all()?;
    Ok(())
}

pub(crate) fn read_json<T: DeserializeOwned>(path: &Path, max_bytes: u64) -> Result<T> {
    let meta = path.symlink_metadata()?;
    ensure!(
        meta.is_file() && meta.len() <= max_bytes,
        "invalid delivery manifest"
    );
    let mut input = File::options();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        input.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = input.read(true).open(path)?;
    let mut data = Vec::with_capacity(meta.len() as usize);
    file.take(max_bytes + 1).read_to_end(&mut data)?;
    ensure!(
        data.len() as u64 <= max_bytes,
        "oversized delivery manifest"
    );
    Ok(serde_json::from_slice(&data)?)
}

pub(crate) fn lock(root: &Path) -> Result<File> {
    let mut dir = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        dir.mode(0o700);
    }
    dir.recursive(true).create(root)?;
    ensure!(root.symlink_metadata()?.is_dir(), "invalid delivery root");
    let file = File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .read(true)
        .open(root.join(".lock"))?;
    file.try_lock()
        .context("this delivery store is already in use")?;
    Ok(file)
}
