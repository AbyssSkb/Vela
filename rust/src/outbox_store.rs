//! The delivery service holds the identity lock and serializes preparations.
//! Only a complete, renamed directory can be picked up for delivery.
use crate::api::node::validation::valid_file_name;
use crate::content_kind::ContentKind;
use crate::delivery_store::{
    check_space, now_ms, read_json, valid_id, write_atomic, LIFETIME_MS, MAX_PENDING,
    MAX_PENDING_BYTES,
};
use crate::failure_code::FailureCode;
use crate::protocol::{DeliveryHeader, DeliveryTag, RequestHeader, TransferFileHeader, MAX_HEADER};
use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, Metadata},
    io::{self, Read, Write},
    path::{Path, PathBuf},
};

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
#[cfg(windows)]
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};

pub(crate) const MAX_TERMINAL: usize = 128;
const MAX_MANIFEST: u64 = 64 * 1024;
const MANIFEST: &str = "record.json";
const PAYLOAD: &str = "payload";
const STAGING: &str = ".staging-";
const RETIRED: &str = ".retired-";

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum Status {
    // Copied but not yet authorized by the post-copy trust/cancellation check.
    Staged,
    Waiting,
    Sending,
    LegacyInFlight,
    Delivered,
    Declined,
    Failed,
    Unknown,
    Expired,
}

impl Status {
    pub(crate) fn pending(self) -> bool {
        matches!(self, Self::Waiting | Self::Sending | Self::LegacyInFlight)
    }

    fn holds_payload(self) -> bool {
        self == Self::Staged || self.pending()
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) struct Record {
    pub(crate) peer: String,
    pub(crate) offer: DeliveryHeader,
    pub(crate) created_ms: u64,
    pub(crate) status: Status,
    pub(crate) attempts: u32,
    pub(crate) next_attempt_ms: u64,
    pub(crate) error: Option<String>,
    pub(crate) digests: Vec<[u8; 32]>,
}

impl Record {
    pub(crate) fn id(&self) -> &str {
        &self.offer.delivery.as_ref().unwrap().id
    }

    fn validate(&self) -> Result<()> {
        let tag = self
            .offer
            .delivery
            .as_ref()
            .context("missing delivery tag")?;
        ensure!(
            valid_id(&tag.id, 16) && valid_id(&self.peer, 32),
            "invalid outbox identity"
        );
        ensure!(
            self.error.as_ref().is_none_or(|code| {
                !code.is_empty()
                    && code.len() <= 64
                    && code
                        .bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
            }),
            "invalid delivery error code"
        );
        let header = &self.offer.header;
        validate_header(header)?;
        ensure!(
            self.digests.len() == header.files.len().max(1)
                && tag.digest == digest_tag(&self.digests),
            "invalid snapshot digests"
        );
        ensure!(
            serde_json::to_vec(&self.offer)?.len() <= MAX_HEADER,
            "oversized offer"
        );
        Ok(())
    }
}

// The content digest alone doesn't protect against accidental edits to the
// recipient, accepted-extension flag, or in-flight status. Keep completion
// time separate: a newly expired transfer still gets a week in history.
#[derive(Serialize, Deserialize)]
struct Manifest<T> {
    record: T,
    completed_ms: Option<u64>,
    checksum: String,
}

fn checksum(record: &Record, completed_ms: Option<u64>) -> Result<String> {
    let mut hash = Sha256::new();
    serde_json::to_writer(&mut hash, &(record, completed_ms))?;
    Ok(hex::encode(hash.finalize()))
}

fn write_manifest(dir: &Path, record: &Record, now: u64) -> Result<()> {
    record.validate()?;
    let completed_ms = (!record.status.holds_payload()).then_some(now);
    write_atomic(
        &dir.join(MANIFEST),
        &Manifest {
            record,
            completed_ms,
            checksum: checksum(record, completed_ms)?,
        },
    )
}

fn read_manifest(dir: &Path, id: &str) -> Result<Manifest<Record>> {
    check_dir(dir)?;
    let manifest: Manifest<Record> = read_json(&dir.join(MANIFEST), MAX_MANIFEST)?;
    let record = &manifest.record;
    record.validate()?;
    ensure!(
        record.id() == id
            && manifest.completed_ms.is_none() == record.status.holds_payload()
            && manifest.checksum == checksum(record, manifest.completed_ms)?,
        "invalid outbox manifest"
    );
    Ok(manifest)
}

fn digest_tag(digests: &[[u8; 32]]) -> String {
    hex::encode(Sha256::digest(digests.as_flattened()))
}

fn validate_header(header: &RequestHeader) -> Result<()> {
    let kind = ContentKind::parse(&header.kind).context("invalid content type")?;
    if kind == ContentKind::Batch {
        ensure!(
            header.name.is_empty()
                && (2..=100).contains(&header.files.len())
                && header.files.iter().all(|f| valid_file_name(&f.name))
                && header
                    .files
                    .iter()
                    .try_fold(0u64, |sum, f| sum.checked_add(f.size))
                    == Some(header.size),
            "invalid batch transfer"
        );
    } else {
        ensure!(
            header.files.is_empty() && valid_file_name(&header.name),
            "invalid filename"
        );
        ensure!(
            kind != ContentKind::TypedText || header.size <= 1024 * 1024,
            "text is too large"
        );
    }
    Ok(())
}

#[derive(Clone, Copy, Default)]
struct Usage {
    count: usize,
    bytes: u64,
}

impl Usage {
    fn including(self, size: u64) -> Result<Self> {
        if self.count >= MAX_PENDING || size > MAX_PENDING_BYTES - self.bytes {
            return Err(FailureCode::StorageFull.error("local delivery queue is full"));
        }
        Ok(Self {
            count: self.count + 1,
            bytes: self.bytes + size,
        })
    }
}

pub(crate) struct OutboxStore {
    root: PathBuf,
}

impl OutboxStore {
    pub(crate) fn open(root: PathBuf) -> Result<Self> {
        private_dir(&root)?;
        Ok(Self { root })
    }

    pub(crate) fn load(&self) -> Result<Vec<Record>> {
        check_dir(&self.root)?;
        let now = now_ms();
        let mut usage = Usage::default();
        let mut pending = Vec::new();
        let mut terminal = Vec::new();
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(id) = name.to_str() else { continue };
            if id.starts_with(STAGING) || id.starts_with(RETIRED) {
                delete_tree(&entry.path())?;
                continue;
            }
            if !valid_id(id, 16) {
                continue;
            }
            let dir = entry.path();
            let Manifest {
                mut record,
                completed_ms,
                ..
            } = match read_manifest(&dir, id) {
                Ok(manifest) => manifest,
                Err(error) => {
                    // Never delete an otherwise recoverable queue on an I/O failure.
                    if error
                        .downcast_ref::<io::Error>()
                        .is_some_and(|e| e.kind() != io::ErrorKind::NotFound)
                    {
                        return Err(error);
                    }
                    self.remove(id)?;
                    continue;
                }
            };
            if record.status == Status::Staged {
                self.remove(id)?;
                continue;
            }
            if let Some(completed) = completed_ms {
                if now.saturating_sub(completed) >= LIFETIME_MS {
                    self.remove(id)?;
                    continue;
                }
            } else {
                let previous = record.status;
                if previous == Status::LegacyInFlight {
                    record.status = Status::Unknown;
                    record.error = Some("result_unknown".into());
                } else if now.saturating_sub(record.created_ms) >= LIFETIME_MS {
                    record.status = Status::Expired;
                    record.error = None;
                } else {
                    match usage.including(record.offer.header.size) {
                        Err(_) => {
                            record.status = Status::Failed;
                            record.error = Some("storage_full".into());
                        }
                        Ok(_) if !verify_payload(&dir, &record)? => {
                            record.status = Status::Failed;
                            record.error = Some("source_changed".into());
                        }
                        Ok(next) => {
                            usage = next;
                            record.status = Status::Waiting;
                        }
                    }
                }
                if previous != record.status {
                    record.next_attempt_ms = 0;
                    write_manifest(&dir, &record, now)?;
                }
            }
            if record.status.pending() {
                pending.push(record);
            } else {
                self.clear_payload(id)?;
                let completed = completed_ms.unwrap_or(now);
                let index = terminal.partition_point(|(time, _)| *time <= completed);
                terminal.insert(index, (completed, record));
                if terminal.len() > MAX_TERMINAL {
                    self.remove(terminal.remove(0).1.id())?;
                }
            }
        }
        pending.extend(terminal.into_iter().map(|(_, record)| record));
        Ok(pending)
    }

    pub(crate) fn prepare(
        &self,
        peer: &str,
        paths: &[String],
        kind: &str,
        cancelled: impl Fn() -> bool,
    ) -> Result<Record> {
        check_cancel(&cancelled)?;
        ensure!(valid_id(peer, 32), "invalid device ID");
        let kind = ContentKind::parse(kind).context("invalid content type")?;
        let header = source_header(paths, kind, &cancelled)?;
        let id = hex::encode(rand::random::<[u8; 16]>());
        let mut offer = DeliveryHeader {
            header,
            delivery: Some(DeliveryTag {
                id,
                digest: String::new(),
                known: false,
                resume: true,
            }),
        };
        // Each digest adds exactly 64 hex bytes, regardless of the file data.
        ensure!(
            serde_json::to_vec(&offer)?.len() + 64 <= MAX_HEADER,
            "filenames too long"
        );
        check_dir(&self.root)?;
        self.check_quota(offer.header.size)?;
        check_space(&self.root, offer.header.size)?;
        let staging = tempfile::Builder::new()
            .prefix(STAGING)
            .tempdir_in(&self.root)
            .map_err(storage_io)?;
        private_dir(staging.path())?;
        let payload = staging.path().join(PAYLOAD);
        private_dir(&payload)?;
        let mut digests = Vec::with_capacity(paths.len());
        for (index, source) in paths.iter().enumerate() {
            check_cancel(&cancelled)?;
            let size = file_size(&offer.header, index);
            let dest = payload.join(index.to_string());
            digests.push(copy_snapshot(
                Path::new(source),
                &dest,
                size,
                is_text(kind),
                &cancelled,
            )?);
        }
        sync_dir(&payload)?;
        offer.delivery.as_mut().unwrap().digest = digest_tag(&digests);
        let record = Record {
            peer: peer.to_owned(),
            offer,
            created_ms: now_ms(),
            status: Status::Staged,
            attempts: 0,
            next_attempt_ms: 0,
            error: None,
            digests,
        };
        write_manifest(staging.path(), &record, record.created_ms).map_err(storage_error)?;
        check_space(&self.root, 0)?;
        let dir = self.root.join(record.id());
        ensure!(!dir.try_exists()?, "duplicate delivery ID");
        check_cancel(&cancelled)?;
        fs::rename(staging.path(), &dir).map_err(storage_io)?;
        if let Err(error) = sync_dir(&self.root) {
            fs::rename(&dir, staging.path()).map_err(storage_io)?;
            return Err(error);
        }
        let _ = staging.keep();
        Ok(record)
    }

    // Other records can finish while a snapshot is being made; no other
    // preparation can increase usage until this one is published.
    fn check_quota(&self, bytes: u64) -> Result<()> {
        let mut usage = Usage::default().including(bytes)?;
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(id) = name.to_str().filter(|id| valid_id(id, 16)) else {
                continue;
            };
            match read_manifest(&entry.path(), id) {
                Ok(manifest) if manifest.record.status.holds_payload() => {
                    usage = usage.including(manifest.record.offer.header.size)?;
                }
                Ok(_) => {}
                Err(error)
                    if error
                        .downcast_ref::<io::Error>()
                        .is_some_and(|e| e.kind() == io::ErrorKind::NotFound) => {}
                Err(error) => return Err(error),
            }
        }
        Ok(())
    }

    pub(crate) fn save(&self, record: &Record) -> Result<()> {
        let id = &record
            .offer
            .delivery
            .as_ref()
            .context("missing delivery tag")?
            .id;
        let dir = self.directory(id)?;
        check_dir(&dir)?;
        write_manifest(&dir, record, now_ms()).map_err(storage_error)
    }

    pub(crate) fn remove(&self, id: &str) -> Result<()> {
        let dir = self.directory(id)?;
        let retired = self.root.join(format!("{RETIRED}{id}"));
        match fs::rename(dir, &retired) {
            Ok(()) => {
                sync_dir(&self.root)?;
                delete_tree(&retired)
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(storage_io(e)),
        }
    }

    pub(crate) fn clear_payload(&self, id: &str) -> Result<()> {
        let dir = self.directory(id)?;
        check_dir(&dir)?;
        delete_tree(&dir.join(PAYLOAD))
    }

    fn directory(&self, id: &str) -> Result<PathBuf> {
        ensure!(valid_id(id, 16), "invalid delivery ID");
        check_dir(&self.root)?;
        Ok(self.root.join(id))
    }

    pub(crate) fn paths(&self, record: &Record) -> Vec<PathBuf> {
        let Some(tag) = record
            .offer
            .delivery
            .as_ref()
            .filter(|tag| valid_id(&tag.id, 16))
        else {
            return Vec::new();
        };
        let payload = self.root.join(&tag.id).join(PAYLOAD);
        (0..record.digests.len())
            .map(|index| payload.join(index.to_string()))
            .collect()
    }
}

fn source_header(
    paths: &[String],
    kind: ContentKind,
    cancelled: &impl Fn() -> bool,
) -> Result<RequestHeader> {
    let batch = kind == ContentKind::Batch;
    ensure!(
        if batch {
            (2..=100).contains(&paths.len())
        } else {
            paths.len() == 1
        },
        "invalid file count"
    );
    let mut files = Vec::with_capacity(paths.len());
    let mut size = 0u64;
    for path in paths {
        check_cancel(cancelled)?;
        let path = Path::new(path);
        let name = path
            .file_name()
            .and_then(|name| name.to_str())
            .filter(|name| valid_file_name(name))
            .context("invalid filename")?;
        let meta = path.symlink_metadata().map_err(source_io)?;
        ensure!(meta.is_file() && !is_link(&meta), "expected a regular file");
        size = size.checked_add(meta.len()).context("file size overflow")?;
        files.push(TransferFileHeader {
            name: name.into(),
            size: meta.len(),
        });
    }
    let header = RequestHeader {
        name: if batch {
            String::new()
        } else {
            files.pop().unwrap().name
        },
        kind: kind.wire_name().into(),
        size,
        files,
    };
    validate_header(&header)?;
    Ok(header)
}

fn file_size(header: &RequestHeader, index: usize) -> u64 {
    header
        .files
        .get(index)
        .map_or(header.size, |file| file.size)
}

fn is_text(kind: ContentKind) -> bool {
    matches!(kind, ContentKind::TypedText | ContentKind::Text)
}

fn verify_payload(dir: &Path, record: &Record) -> Result<bool> {
    let payload = dir.join(PAYLOAD);
    match payload.symlink_metadata() {
        Ok(meta) if meta.is_dir() && !is_link(&meta) => {}
        Ok(_) => return Ok(false),
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    }
    let header = &record.offer.header;
    // The sender checks each streaming digest before committing its footer.
    // Startup must not re-read up to 32 GiB of queued data.
    for index in 0..record.digests.len() {
        match payload.join(index.to_string()).symlink_metadata() {
            Ok(meta)
                if meta.is_file() && !is_link(&meta) && meta.len() == file_size(header, index) => {}
            Ok(_) => return Ok(false),
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
            Err(e) => return Err(e.into()),
        }
    }
    Ok(true)
}

fn copy_snapshot(
    source: &Path,
    dest: &Path,
    size: u64,
    text: bool,
    cancelled: &impl Fn() -> bool,
) -> Result<[u8; 32]> {
    let mut open = File::options();
    #[cfg(unix)]
    open.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    #[cfg(windows)]
    open.custom_flags(0x0020_0000); // FILE_FLAG_OPEN_REPARSE_POINT
    let mut input = open.read(true).open(source).map_err(source_io)?;
    let before = input.metadata().map_err(source_io)?;
    if !before.is_file() || is_link(&before) || before.len() != size {
        return Err(FailureCode::SourceChanged.error("source is not the expected regular file"));
    }
    let mut create = File::options();
    #[cfg(unix)]
    create.mode(0o600);
    let mut output = create
        .write(true)
        .create_new(true)
        .open(dest)
        .map_err(storage_io)?;
    let mut hash = Sha256::new();
    let mut bytes = 0u64;
    let mut next_space_check = 16 * 1024 * 1024;
    let mut buffer = [0u8; 64 * 1024];
    let mut prefix = 0;
    loop {
        check_cancel(cancelled)?;
        let read = input.read(&mut buffer[prefix..]).map_err(source_io)?;
        if read == 0 {
            break;
        }
        bytes += read as u64;
        if bytes > size {
            return Err(FailureCode::SourceChanged.error("source grew during snapshot"));
        }
        let end = prefix + read;
        let chunk = &buffer[prefix..end];
        hash.update(chunk);
        if bytes >= next_space_check {
            check_space(dest.parent().unwrap(), size - bytes + read as u64)?;
            next_space_check = bytes + 16 * 1024 * 1024;
        }
        output.write_all(chunk).map_err(storage_io)?;
        if text {
            // Retain only a split UTF-8 scalar, never the rest of the text.
            prefix = match std::str::from_utf8(&buffer[..end]) {
                Ok(_) => 0,
                Err(e) if e.error_len().is_none() => {
                    buffer.copy_within(e.valid_up_to()..end, 0);
                    end - e.valid_up_to()
                }
                Err(_) => return Err(FailureCode::SourceChanged.error("invalid UTF-8 text")),
            };
        }
    }
    let after = input.metadata().map_err(source_io)?;
    if prefix != 0
        || bytes != size
        || after.len() != size
        || after.modified().ok() != before.modified().ok()
    {
        return Err(FailureCode::SourceChanged.error("source changed during snapshot"));
    }
    output.sync_all().map_err(storage_io)?;
    Ok(hash.finalize().into())
}

fn check_cancel(cancelled: &impl Fn() -> bool) -> Result<()> {
    if cancelled() {
        return Err(FailureCode::Cancelled.error("transfer cancelled"));
    }
    Ok(())
}

fn source_io(error: io::Error) -> anyhow::Error {
    FailureCode::SourceChanged.io(error, "cannot read snapshot source")
}

fn storage_io(error: io::Error) -> anyhow::Error {
    FailureCode::SaveFailed.io(error, "cannot store local delivery")
}

fn storage_error(error: anyhow::Error) -> anyhow::Error {
    if let Some(kind) = error
        .downcast_ref::<serde_json::Error>()
        .and_then(serde_json::Error::io_error_kind)
    {
        return storage_io(kind.into());
    }
    match error.downcast::<io::Error>() {
        Ok(error) => storage_io(error),
        Err(error) => error,
    }
}

fn is_link(meta: &Metadata) -> bool {
    #[cfg(windows)]
    if meta.file_attributes() & 0x400 != 0 {
        // FILE_ATTRIBUTE_REPARSE_POINT
        return true;
    }
    meta.is_symlink()
}

fn check_dir(dir: &Path) -> Result<()> {
    let meta = dir.symlink_metadata()?;
    ensure!(meta.is_dir() && !is_link(&meta), "invalid outbox directory");
    Ok(())
}

fn private_dir(path: &Path) -> Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    builder.mode(0o700);
    builder.recursive(true).create(path).map_err(storage_io)?;
    check_dir(path)?;
    #[cfg(unix)]
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).map_err(storage_io)?;
    Ok(())
}

fn sync_dir(dir: &Path) -> Result<()> {
    #[cfg(unix)]
    File::open(dir)
        .and_then(|file| file.sync_all())
        .map_err(storage_io)?;
    #[cfg(not(unix))]
    let _ = dir;
    Ok(())
}

fn delete_tree(path: &Path) -> Result<()> {
    match path.symlink_metadata() {
        #[cfg(windows)]
        Ok(meta) if is_link(&meta) && meta.file_attributes() & 0x10 != 0 => {
            fs::remove_dir(path).map_err(storage_io)
        }
        Ok(meta) if meta.is_dir() => fs::remove_dir_all(path).map_err(storage_io),
        Ok(_) => fs::remove_file(path).map_err(storage_io),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(storage_io(e)),
    }
}

#[cfg(test)]
#[path = "outbox_store_tests.rs"]
mod tests;
