use crate::delivery_store::{now_ms, read_json, valid_id, write_atomic, LIFETIME_MS};
use crate::failure_code::FailureCode;
use crate::partial::{self, Parts, Publication};
use crate::protocol::{delivery, DeliveryTag, RequestHeader};
use anyhow::{anyhow, ensure, Context, Result};
use iroh::endpoint::{Connection, WeakConnectionHandle};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, Weak};
use tokio::task::spawn_blocking;

// Keep terminal results beyond the sender's entire retry window. Capacity is
// backpressure, never permission to evict another sender's live receipt.
const RETENTION_MS: u64 = 2 * LIFETIME_MS;
const MAX_ENTRIES: usize = 4096;
const MAX_RECEIPT_BYTES: u64 = 256 * 1024;
const MAX_MARKER_BYTES: u64 = 8 * 1024 * 1024; // ReceiveJournal's limit

pub(crate) struct Inbox {
    ledger: Arc<tokio::sync::Mutex<Ledger>>,
    writer: Arc<tokio::sync::Mutex<()>>,
    schedule: tokio::sync::Notify,
}

pub(crate) enum Admission {
    Offer(Claim),
    Reply(u8),
}

#[derive(Eq, Hash, PartialEq)]
struct Key {
    sender: String,
    id: String,
}

impl Key {
    fn path(&self, root: &Path) -> PathBuf {
        root.join(format!("{}-{}.json", self.sender, self.id))
    }
}

struct Ledger {
    root: PathBuf,
    entries: HashMap<Arc<Key>, Entry>,
    swept_ms: u64,
    closed: bool,
}

struct Entry {
    receipt: Receipt,
    lease: Weak<Lease>,
}

// Bind the recorded decision to its sender/id filename as well as its body.
// A moved record or an accidental edit must not grant automatic acceptance.
#[derive(Serialize, Deserialize)]
struct Manifest<T> {
    receipt: T,
    checksum: String,
}

#[derive(Serialize, Deserialize)]
struct Receipt {
    fingerprint: String,
    updated_ms: u64,
    decision: Decision,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Decision {
    #[serde(skip)]
    Pending,
    Declined,
    Accepted,
    Saving {
        marker: PathBuf,
        sha256: String,
    },
    Publishing,
    Saved,
    Failed,
    Unknown,
}

// A disconnected prompt must not wait for Dart GC to release its slot. Once
// handling starts only the attempt's lifetime matters: a disconnected stream
// may already have delivered the last checksum and be committing its marker.
type Lease = Mutex<Option<WeakConnectionHandle>>;

pub(crate) struct Claim {
    accepted: bool,
    attempt: Mutex<Option<Attempt>>,
}

pub(crate) struct Attempt {
    inbox: Arc<Inbox>,
    key: Arc<Key>,
    digest: [u8; 32],
    lease: Arc<Lease>,
    sizes: Option<Vec<u64>>,
}

impl Claim {
    pub(crate) fn accepted(&self) -> bool {
        self.accepted
    }

    pub(crate) fn bind(&self, connection: &Connection) {
        if let Some(attempt) = self.attempt.lock().unwrap().as_ref() {
            *attempt.lease.lock().unwrap() = Some(connection.weak_handle());
        }
    }

    pub(crate) fn take(&self) -> Result<Attempt> {
        let attempt = self
            .attempt
            .lock()
            .unwrap()
            .take()
            .context("offer already handled")?;
        attempt.lease.lock().unwrap().take();
        Ok(attempt)
    }
}

impl Entry {
    fn busy(&self) -> bool {
        self.lease.upgrade().is_some_and(|lease| {
            let pending = lease.lock().unwrap();
            pending.as_ref().is_none_or(|connection| {
                connection
                    .upgrade()
                    .is_some_and(|c| c.close_reason().is_none())
            })
        })
    }

    fn expired(&self, now: u64) -> bool {
        (matches!(self.receipt.decision, Decision::Pending)
            || now.saturating_sub(self.receipt.updated_ms) >= RETENTION_MS)
            && !self.busy()
    }
}

impl Receipt {
    fn resumable(&self, now: u64) -> bool {
        matches!(self.decision, Decision::Accepted)
            && now
                .checked_sub(self.updated_ms)
                .is_some_and(|age| age < LIFETIME_MS)
    }

    fn checksum(&self, path: &Path) -> Result<String> {
        let mut hash = Sha256::new();
        hash.update(
            path.file_name()
                .context("missing receipt name")?
                .as_encoded_bytes(),
        );
        serde_json::to_writer(&mut hash, self)?;
        Ok(hex::encode(hash.finalize()))
    }

    fn write(&self, path: &Path) -> Result<()> {
        let manifest = Manifest {
            receipt: self,
            checksum: self.checksum(path)?,
        };
        write_atomic(path, &manifest)
    }

    fn record(&mut self, path: &Path, decision: Decision) -> Result<()> {
        let previous = std::mem::replace(&mut self.decision, decision);
        let updated = std::mem::replace(&mut self.updated_ms, now_ms());
        if let Err(error) = self.write(path) {
            self.decision = previous;
            self.updated_ms = updated;
            return Err(match error.downcast::<io::Error>() {
                Ok(error) => FailureCode::SaveFailed.io(error, "cannot store delivery receipt"),
                Err(error) => FailureCode::SaveFailed.error(error),
            });
        }
        Ok(())
    }

    fn invalidate(&mut self, path: &Path, decision: Decision) -> Result<()> {
        ensure!(
            matches!(
                self.decision,
                Decision::Pending
                    | Decision::Accepted
                    | Decision::Saving { .. }
                    | Decision::Publishing
            ),
            "delivery already handled"
        );
        // Never leave an automatic acceptance in force just because the disk
        // filled up during cancellation or unpairing. A missing known ID is
        // also non-retryable, but cannot replay the more specific result.
        let accepted = matches!(self.decision, Decision::Accepted);
        let cleanup = partial::clear(&path.with_extension("parts"));
        if let Err(error) = self.record(path, decision) {
            if accepted {
                self.decision = Decision::Unknown;
                fs::remove_file(path)?;
            }
            return Err(error);
        }
        cleanup
    }
}

impl Ledger {
    fn load(root: PathBuf) -> Result<Self> {
        fs::create_dir_all(&root)?;
        ensure!(
            fs::symlink_metadata(&root)?.is_dir(),
            "invalid inbox directory"
        );
        let now = now_ms();
        let mut partials = Vec::new();
        let mut entries = HashMap::new();
        for file in fs::read_dir(&root)? {
            let file = file?;
            let name = file.file_name();
            if let Some((sender, id)) = name.to_str().and_then(partial::key) {
                partials.push(Key {
                    sender: sender.into(),
                    id: id.into(),
                });
                continue;
            }
            let Some((sender, id)) = name
                .to_str()
                .and_then(|s| s.strip_suffix(".json"))
                .and_then(|s| s.split_once('-'))
                .filter(|(sender, id)| valid_id(sender, 32) && valid_id(id, 16))
            else {
                continue;
            };
            let path = file.path();
            // Fail closed on unreadable records, rather than treating a damaged
            // saved receipt as a fresh offer or an unverified acceptance.
            let Manifest {
                mut receipt,
                checksum,
            } = read_json::<Manifest<Receipt>>(&path, MAX_RECEIPT_BYTES)?;
            ensure!(
                valid_id(&receipt.fingerprint, 32) && receipt.checksum(&path)? == checksum,
                "invalid delivery receipt"
            );
            if now.saturating_sub(receipt.updated_ms) >= RETENTION_MS {
                fs::remove_file(path)?;
                continue;
            }
            ensure!(entries.len() < MAX_ENTRIES, "inbox capacity exceeded");
            if let Decision::Saving { marker, sha256 } = &receipt.decision {
                // Resolve before Dart recovers history and removes the journal.
                let decision = if marker_matches(marker, sha256)? {
                    Decision::Saved
                } else {
                    Decision::Unknown
                };
                receipt.record(&path, decision)?;
            } else if matches!(receipt.decision, Decision::Publishing) {
                receipt.record(&path, Decision::Unknown)?;
            }
            let key = Key {
                sender: sender.to_owned(),
                id: id.to_owned(),
            };
            entries.insert(
                Arc::new(key),
                Entry {
                    receipt,
                    lease: Weak::new(),
                },
            );
        }
        for key in partials {
            if !entries
                .get(&key)
                .is_some_and(|entry| entry.receipt.resumable(now))
            {
                partial::clear(&key.path(&root).with_extension("parts"))?;
            }
        }
        Ok(Self {
            root,
            entries,
            swept_ms: now,
            closed: false,
        })
    }

    fn expire_partial(&mut self, now: u64) -> Result<bool> {
        let mut idle = true;
        for (key, entry) in &mut self.entries {
            if matches!(entry.receipt.decision, Decision::Accepted) && !entry.receipt.resumable(now)
            {
                if entry.busy() {
                    idle = false;
                    continue;
                }
                entry
                    .receipt
                    .invalidate(&key.path(&self.root), Decision::Unknown)?;
            }
        }
        Ok(idle)
    }

    fn prune(&mut self, now: u64) -> Result<()> {
        for (key, entry) in self.entries.extract_if(|_, entry| entry.expired(now)) {
            if !matches!(entry.receipt.decision, Decision::Pending) {
                partial::clear(&key.path(&self.root).with_extension("parts"))?;
                fs::remove_file(key.path(&self.root))?;
            }
        }
        self.swept_ms = now;
        Ok(())
    }
}

impl Inbox {
    pub(crate) async fn open(root: PathBuf) -> Result<Arc<Self>> {
        let ledger = spawn_blocking(move || Ledger::load(root)).await??;
        Ok(Arc::new(Self {
            ledger: Arc::new(tokio::sync::Mutex::new(ledger)),
            writer: Arc::new(tokio::sync::Mutex::new(())),
            schedule: tokio::sync::Notify::new(),
        }))
    }

    // The identity lock may be handed to a new node even while Dart retains
    // requests from this one. Fence all outstanding attempts before handoff.
    pub(crate) async fn close(&self) {
        let mut ledger = self.ledger.lock().await;
        ledger.closed = true;
        ledger.entries.clear();
        drop(ledger);
        // Never let a new node reopen a partial still being flushed or published.
        drop(self.writer.lock().await);
    }

    // One alarm for all interrupted receives. No periodic work while idle.
    pub(crate) async fn maintain(&self) {
        loop {
            let changed = self.schedule.notified();
            let next = {
                let ledger = self.ledger.lock().await;
                ledger
                    .entries
                    .values()
                    .filter(|entry| matches!(entry.receipt.decision, Decision::Accepted))
                    .map(|entry| entry.receipt.updated_ms.saturating_add(LIFETIME_MS))
                    .min()
            };
            let Some(deadline) = next else {
                changed.await;
                continue;
            };
            tokio::select! {
                _ = changed => continue,
                _ = tokio::time::sleep(std::time::Duration::from_millis(deadline.saturating_sub(now_ms()))) => (),
            }
            let result = self.update(|ledger| ledger.expire_partial(now_ms())).await;
            if !matches!(result, Ok(true)) {
                // A transfer still owns its files or the volume is unavailable.
                tokio::time::sleep(std::time::Duration::from_secs(60)).await;
            }
        }
    }

    // Move the lock into the blocking task. Dropping the caller's future must
    // never permit another claim while the disk transition is still running.
    async fn update<T: Send + 'static>(
        &self,
        action: impl FnOnce(&mut Ledger) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let mut ledger = self.ledger.clone().lock_owned().await;
        if ledger.closed {
            return Err(FailureCode::NodeClosed.error("endpoint closed"));
        }
        spawn_blocking(move || action(&mut ledger)).await?
    }

    pub(crate) async fn admit(
        self: &Arc<Self>,
        sender: &str,
        offer: &RequestHeader,
        tag: &DeliveryTag,
    ) -> Result<Admission> {
        if !valid_id(sender, 32) || !valid_id(&tag.id, 16) || !valid_id(&tag.digest, 32) {
            return Ok(Admission::Reply(delivery::CONFLICT));
        }
        let mut digest = [0; 32];
        hex::decode_to_slice(&tag.digest, &mut digest)?;
        let mut hash = Sha256::new();
        serde_json::to_writer(&mut hash, offer)?;
        hash.update(digest);
        let fingerprint = hex::encode(hash.finalize());
        let key = Arc::new(Key {
            sender: sender.to_owned(),
            id: tag.id.clone(),
        });
        let mut ledger = self.ledger.clone().lock_owned().await;
        if ledger.closed {
            return Ok(Admission::Reply(delivery::BUSY));
        }
        let now = now_ms();
        if now.saturating_sub(ledger.swept_ms) >= 24 * 60 * 60 * 1000
            || ledger
                .entries
                .get(&key)
                .is_some_and(|entry| now.saturating_sub(entry.receipt.updated_ms) >= RETENTION_MS)
            || (ledger.entries.len() >= MAX_ENTRIES && !ledger.entries.contains_key(&key))
        {
            ledger = spawn_blocking(move || {
                ledger.prune(now)?;
                Ok::<_, anyhow::Error>(ledger)
            })
            .await??;
        }
        let existing = ledger
            .entries
            .get_mut(&key)
            .filter(|entry| !matches!(entry.receipt.decision, Decision::Pending) || entry.busy());
        let accepted = existing.is_some();
        let lease;
        if let Some(entry) = existing {
            let receipt = &entry.receipt;
            if receipt.fingerprint != fingerprint {
                return Ok(Admission::Reply(delivery::CONFLICT));
            }
            match receipt.decision {
                Decision::Saved => return Ok(Admission::Reply(delivery::SAVED)),
                Decision::Declined => return Ok(Admission::Reply(delivery::DECLINED)),
                Decision::Failed => return Ok(Admission::Reply(delivery::FAILED)),
                Decision::Pending => return Ok(Admission::Reply(delivery::BUSY)),
                Decision::Accepted | Decision::Saving { .. } | Decision::Publishing
                    if entry.busy() =>
                {
                    return Ok(Admission::Reply(delivery::BUSY));
                }
                Decision::Accepted if receipt.resumable(now) => {}
                _ => return Ok(Admission::Reply(delivery::UNKNOWN)),
            }
            lease = Arc::new(Mutex::new(None));
            entry.lease = Arc::downgrade(&lease);
        } else {
            if tag.known {
                return Ok(Admission::Reply(delivery::UNKNOWN));
            }
            if ledger.entries.len() >= MAX_ENTRIES && !ledger.entries.contains_key(&key) {
                return Ok(Admission::Reply(delivery::BUSY));
            }
            lease = Arc::new(Mutex::new(None));
            ledger.entries.insert(
                key.clone(),
                Entry {
                    receipt: Receipt {
                        fingerprint,
                        updated_ms: now,
                        decision: Decision::Pending,
                    },
                    lease: Arc::downgrade(&lease),
                },
            );
        }
        Ok(Admission::Offer(Claim {
            accepted,
            attempt: Mutex::new(Some(Attempt {
                inbox: self.clone(),
                key,
                digest,
                lease,
                sizes: (tag.resume && offer.size >= partial::MIN_SIZE).then(|| {
                    if offer.files.is_empty() {
                        vec![offer.size]
                    } else {
                        offer.files.iter().map(|file| file.size).collect()
                    }
                }),
            })),
        }))
    }

    pub(crate) async fn forget(&self, peer: &str) -> Result<()> {
        let peer = peer.to_owned();
        self.revoke(move |sender| sender == peer).await
    }

    pub(crate) async fn retain_peers(&self, trusted: &HashSet<String>) -> Result<()> {
        let trusted = trusted.clone();
        self.revoke(move |sender| !trusted.contains(sender)).await
    }

    async fn revoke(&self, matches: impl Fn(&str) -> bool + Send + 'static) -> Result<()> {
        self.update(move |ledger| {
            let mut result = Ok(());
            for (key, entry) in &mut ledger.entries {
                if matches(&key.sender) {
                    entry.lease = Weak::new();
                    if matches!(entry.receipt.decision, Decision::Accepted) {
                        // Revoke every affected lease even if a write fails.
                        result = result.and(
                            entry
                                .receipt
                                .invalidate(&key.path(&ledger.root), Decision::Unknown),
                        );
                    }
                }
            }
            result
        })
        .await
    }
}

impl Attempt {
    async fn update<T: Send + 'static>(
        &self,
        action: impl FnOnce(&mut Receipt, &Path) -> Result<T> + Send + 'static,
    ) -> Result<T> {
        let key = self.key.clone();
        let lease = self.lease.clone();
        self.inbox
            .update(move |ledger| {
                let entry = ledger
                    .entries
                    .get_mut(&key)
                    .filter(|e| e.lease.ptr_eq(&Arc::downgrade(&lease)))
                    .context("delivery authorization expired")?;
                action(&mut entry.receipt, &key.path(&ledger.root))
            })
            .await
    }

    pub(crate) async fn reserve(&mut self) -> Result<Option<Parts>> {
        let Some(sizes) = self.sizes.take() else {
            return Ok(None);
        };
        let writer = self
            .inbox
            .writer
            .clone()
            .try_lock_owned()
            .map_err(|_| FailureCode::Network.error("another large receive is in progress"))?;
        self.update(move |receipt, path| {
            ensure!(
                matches!(receipt.decision, Decision::Pending) || receipt.resumable(now_ms()),
                "stale delivery"
            );
            Parts::open(path.with_extension("parts"), sizes, writer).map(Some)
        })
        .await
    }

    pub(crate) async fn accept(&self) -> Result<()> {
        self.update(|receipt, path| match receipt.decision {
            Decision::Pending => receipt.record(path, Decision::Accepted),
            Decision::Accepted if receipt.resumable(now_ms()) => Ok(()),
            _ => Err(anyhow!("delivery already handled")),
        })
        .await?;
        self.inbox.schedule.notify_one();
        Ok(())
    }

    pub(crate) async fn decline(&self) -> Result<()> {
        self.update(|receipt, path| receipt.invalidate(path, Decision::Declined))
            .await
    }

    pub(crate) async fn fail(&self) -> Result<()> {
        self.update(|receipt, path| receipt.invalidate(path, Decision::Failed))
            .await
    }

    pub(crate) async fn save(
        &self,
        digest: [u8; 32],
        completion_path: Option<String>,
        files: Vec<serde_json::Value>,
        publication: Option<Publication>,
    ) -> Result<Vec<PathBuf>> {
        if digest != self.digest {
            return Err(FailureCode::SaveFailed.error("delivery checksum mismatch"));
        }
        self.update(move |receipt, path| {
            ensure!(
                matches!(receipt.decision, Decision::Accepted),
                "delivery not accepted"
            );
            let marker = if let Some(marker) = completion_path {
                let marker = PathBuf::from(marker);
                if !marker.is_absolute()
                    || marker.try_exists().map_err(|error| {
                        FailureCode::SaveFailed.io(error, "cannot inspect completion path")
                    })?
                {
                    return Err(FailureCode::SaveFailed.error("invalid completion path"));
                }
                let bytes = serde_json::to_vec(&files)?;
                if bytes.len() as u64 > MAX_MARKER_BYTES {
                    return Err(FailureCode::SaveFailed.error("receive marker too large"));
                }
                let sha256 = hex::encode(Sha256::digest(&bytes));
                receipt.record(
                    path,
                    Decision::Saving {
                        marker: marker.clone(),
                        sha256,
                    },
                )?;
                Some((marker, bytes))
            } else {
                if publication.is_some() {
                    receipt.record(path, Decision::Publishing)?;
                }
                None
            };
            let published = publication.map(Publication::publish).transpose()?;
            if let Some((marker, bytes)) = marker {
                persist_marker(&marker, &bytes)?;
            }
            let paths = published.map(|files| files.commit()).unwrap_or_default();
            if let Err(error) = partial::clear(&path.with_extension("parts")) {
                log::warn!(
                    "partial cleanup pending: {:?}",
                    error.downcast_ref::<io::Error>().map(io::Error::kind)
                );
            }
            // Once the marker lands, data belongs to the receiver. Even if the
            // ledger can't be finalized, never clean up or retry the payload.
            if let Err(error) = receipt.record(path, Decision::Saved) {
                receipt.decision = Decision::Saved;
                return Err(FailureCode::ResultUnknown.error(error));
            }
            Ok(paths)
        })
        .await
    }
}

fn marker_matches(path: &Path, expected: &str) -> Result<bool> {
    if !path.is_absolute() || !valid_id(expected, 32) {
        return Ok(false);
    }
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error.into()),
    };
    if !metadata.is_file() || metadata.len() > MAX_MARKER_BYTES {
        return Ok(false);
    }
    let mut hash = Sha256::new();
    let mut input = fs::File::options();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        input.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let mut file = io::Read::take(input.read(true).open(path)?, MAX_MARKER_BYTES + 1);
    let length = io::copy(&mut file, &mut hash)?;
    Ok(length <= MAX_MARKER_BYTES && hex::encode(hash.finalize()) == expected)
}

pub(crate) fn persist_marker(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path.parent().context("missing receipt directory")?;
    let mut temporary = tempfile::NamedTempFile::new_in(parent)
        .map_err(|error| FailureCode::SaveFailed.io(error, "cannot create receive marker"))?;
    temporary
        .write_all(bytes)
        .map_err(|error| FailureCode::SaveFailed.io(error, "cannot write receive marker"))?;
    temporary
        .as_file()
        .sync_all()
        .map_err(|error| FailureCode::SaveFailed.io(error, "cannot sync receive marker"))?;
    temporary
        .persist_noclobber(path)
        .map_err(|error| FailureCode::SaveFailed.io(error.error, "cannot commit receive marker"))?;
    #[cfg(unix)]
    fs::File::open(parent)
        .and_then(|dir| dir.sync_all())
        .map_err(|error| FailureCode::ResultUnknown.error(error))?;
    Ok(())
}

#[cfg(test)]
#[path = "inbox_tests.rs"]
mod tests;
