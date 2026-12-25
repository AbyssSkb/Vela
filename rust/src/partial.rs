//! Unfinished data stays in the private identity directory, never in Downloads.
//! A file's length is only a resume hint. The stream rechecks the entire file
//! and the offer digest before a name in the destination can become visible.
use crate::delivery_store::{check_space, valid_id, MAX_PENDING, MAX_PENDING_BYTES};
use crate::failure_code::FailureCode;
use anyhow::{ensure, Context, Result};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use tempfile::{NamedTempFile, TempPath};
use tokio::sync::{watch, OwnedMutexGuard};
use tokio::task::spawn_blocking;
use unicode_normalization::UnicodeNormalization;

pub(crate) const MIN_SIZE: u64 = 1024 * 1024;

#[cfg(test)]
#[path = "partial_tests.rs"]
mod tests;

pub(crate) fn key(name: &str) -> Option<(&str, &str)> {
    name.strip_suffix(".parts")?
        .split_once('-')
        .filter(|(sender, id)| valid_id(sender, 32) && valid_id(id, 16))
}

pub(crate) fn clear(dir: &Path) -> Result<()> {
    match fs::remove_dir_all(dir) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.into()),
    }
}

fn check_budget(dir: &Path, size: u64) -> Result<()> {
    let mut budget = MAX_PENDING_BYTES.checked_sub(size);
    let mut count = 1;
    for entry in fs::read_dir(dir.parent().context("missing inbox")?)? {
        let entry = entry?;
        if entry.path() == dir || !entry.file_name().to_str().is_some_and(|s| key(s).is_some()) {
            continue;
        }
        ensure!(entry.file_type()?.is_dir(), "unsafe partial directory");
        count += 1;
        if count > MAX_PENDING {
            break;
        }
        for item in fs::read_dir(entry.path())? {
            let item = item?;
            ensure!(item.file_type()?.is_file(), "unsafe partial file");
            let length = item.metadata()?.len();
            budget = budget.and_then(|remaining| remaining.checked_sub(length));
        }
    }
    if count > MAX_PENDING || budget.is_none() {
        return Err(FailureCode::StorageFull.error("partial receive budget exhausted"));
    }
    Ok(())
}

pub(crate) struct Parts {
    dir: PathBuf,
    lengths: Vec<u64>,
    // One reservation spans preflight through commit, even on engine handoff.
    exclusive: OwnedMutexGuard<()>,
}

impl Parts {
    pub(crate) fn open(
        dir: PathBuf,
        sizes: Vec<u64>,
        exclusive: OwnedMutexGuard<()>,
    ) -> Result<Self> {
        let size = sizes
            .iter()
            .try_fold(0u64, |sum, size| sum.checked_add(*size))
            .context("receive size overflow")?;
        check_budget(&dir, size)?;
        let create = !dir.try_exists()?;
        if create {
            check_space(dir.parent().context("missing inbox")?, size)?;
            fs::create_dir(&dir)?;
        }
        ensure!(dir.symlink_metadata()?.is_dir(), "unsafe partial directory");
        let mut lengths = vec![0; sizes.len()];
        for (index, expected) in sizes.into_iter().enumerate() {
            let path = dir.join(index.to_string());
            let meta = match path.symlink_metadata() {
                Ok(meta) => meta,
                Err(e) if e.kind() == io::ErrorKind::NotFound => break,
                Err(e) => return Err(e.into()),
            };
            ensure!(meta.is_file(), "unsafe partial file");
            #[cfg(unix)]
            {
                use std::os::unix::fs::MetadataExt;
                ensure!(meta.nlink() == 1, "linked partial file");
            }
            if meta.len() > expected {
                break;
            }
            lengths[index] = meta.len();
            if meta.len() < expected {
                break;
            }
        }
        let parts = Self {
            dir,
            lengths,
            exclusive,
        };
        if !create {
            check_space(&parts.dir, size - parts.offset())?;
        }
        Ok(parts)
    }

    pub(crate) fn offset(&self) -> u64 {
        self.lengths.iter().sum()
    }

    pub(crate) async fn file(&self, index: usize) -> Result<(u64, tokio::fs::File)> {
        let path = self.dir.join(index.to_string());
        let offset = self.lengths[index];
        let mut options = tokio::fs::OpenOptions::new();
        options.read(true).write(true);
        #[cfg(unix)]
        options
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .mode(0o600);
        if offset == 0 {
            // Drop any orphaned suffix after the first truncated file. Never
            // truncate an existing path that could have been linked elsewhere.
            match tokio::fs::remove_file(&path).await {
                Ok(()) => (),
                Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                Err(e) => return Err(e.into()),
            }
            options.create_new(true);
        }
        let file = options
            .open(path)
            .await
            .map_err(|error| FailureCode::SaveFailed.io(error, "cannot open receive checkpoint"))?;
        let metadata = file.metadata().await?;
        ensure!(
            metadata.is_file() && metadata.len() == offset,
            "partial file changed"
        );
        Ok((offset, file))
    }

    pub(crate) async fn reset(&self) -> Result<()> {
        let dir = self.dir.clone();
        spawn_blocking(move || clear(&dir)).await?
    }

    pub(crate) async fn prepare(
        self,
        target: PathBuf,
        files: Vec<(String, u64, [u8; 32])>,
        cancel: watch::Receiver<bool>,
    ) -> Result<Publication> {
        spawn_blocking(move || {
            let mut publication = Publication {
                files: Vec::with_capacity(files.len()),
                _exclusive: self.exclusive,
            };
            let mut reserved = HashSet::new();
            #[cfg(unix)]
            let same_device = {
                use std::os::unix::fs::MetadataExt;
                self.dir.metadata()?.dev() == target.metadata()?.dev()
            };
            // Other platforms may not provide comparable volume IDs on stable Rust.
            #[cfg(not(unix))]
            let same_device = false;
            for (index, (name, size, digest)) in files.into_iter().enumerate() {
                if *cancel.borrow() {
                    return Err(FailureCode::Cancelled.error("receive cancelled"));
                }
                let path = destination(&target, &name, &mut reserved)?;
                let source = self.dir.join(index.to_string());
                let staged = if same_device {
                    TempPath::try_from_path(source)?
                } else {
                    copy_to_volume(&source, &target, size, digest, &cancel)?
                };
                publication.files.push(Prepared {
                    staged,
                    path,
                    size,
                    digest,
                });
            }
            Ok(publication)
        })
        .await?
    }
}

fn copy_to_volume(
    source: &Path,
    target: &Path,
    size: u64,
    digest: [u8; 32],
    cancel: &watch::Receiver<bool>,
) -> Result<TempPath> {
    check_space(target, size)?;
    let mut temporary = NamedTempFile::new_in(target)?;
    let mut input = File::open(source)?;
    let mut buf = [0u8; 64 * 1024];
    let mut hash = Sha256::new();
    loop {
        if *cancel.borrow() {
            return Err(FailureCode::Cancelled.error("receive cancelled"));
        }
        let n = input.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hash.update(&buf[..n]);
        temporary
            .write_all(&buf[..n])
            .map_err(|error| FailureCode::SaveFailed.io(error, "cannot copy received file"))?;
    }
    ensure!(
        hash.finalize().as_slice() == digest,
        "received file changed while publishing"
    );
    temporary.as_file().sync_all()?;
    Ok(temporary.into_temp_path())
}

pub(crate) fn candidate(name: &str, index: usize) -> String {
    if index == 0 {
        return name.to_owned();
    }
    let original = Path::new(name);
    let stem = original
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(name);
    match original.extension().and_then(|s| s.to_str()) {
        Some(ext) => format!("{stem} ({index}).{ext}"),
        None => format!("{stem} ({index})"),
    }
}

fn destination(directory: &Path, name: &str, reserved: &mut HashSet<String>) -> Result<PathBuf> {
    for index in 0..10_000 {
        let next = candidate(name, index);
        let path = directory.join(&next);
        match path.symlink_metadata() {
            Ok(_) => continue,
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e.into()),
        }
        if reserved.insert(next.nfc().flat_map(char::to_lowercase).collect()) {
            return Ok(path);
        }
    }
    Err(FailureCode::SaveFailed.error("too many files with the same name"))
}

struct Prepared {
    staged: TempPath,
    path: PathBuf,
    size: u64,
    digest: [u8; 32],
}

pub(crate) struct Publication {
    files: Vec<Prepared>,
    _exclusive: OwnedMutexGuard<()>,
}

impl Publication {
    pub(crate) fn entries(&self) -> impl Iterator<Item = (&Path, u64, [u8; 32])> {
        self.files
            .iter()
            .map(|file| (file.path.as_path(), file.size, file.digest))
    }

    // Run only after the inbox has made the save intent durable.
    pub(crate) fn publish(self) -> Result<Published> {
        let mut published = Published {
            paths: Vec::with_capacity(self.files.len()),
            _exclusive: self._exclusive,
        };
        for file in self.files {
            file.staged.persist_noclobber(&file.path).map_err(|error| {
                FailureCode::SaveFailed.io(error.error, "cannot publish received file")
            })?;
            published.paths.push(file.path);
        }
        #[cfg(unix)]
        if let Some(parent) = published.paths.first().and_then(|path| path.parent()) {
            File::open(parent)?.sync_all()?;
        }
        Ok(published)
    }
}

pub(crate) struct Published {
    paths: Vec<PathBuf>,
    _exclusive: OwnedMutexGuard<()>,
}

impl Published {
    pub(crate) fn commit(mut self) -> Vec<PathBuf> {
        std::mem::take(&mut self.paths)
    }
}

impl Drop for Published {
    fn drop(&mut self) {
        for path in &self.paths {
            let _ = fs::remove_file(path);
        }
    }
}
