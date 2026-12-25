//! Local, identity-scoped delivery. Only this module publishes staged data or
//! schedules retries. Never hold a queue lock while waiting on the network.
use super::{IncomingRequest, OutboxItem, OutboxSnapshot, TransferJob, VelaNode};
use crate::delivery_store::{self, now_ms, LIFETIME_MS};
use crate::failure_code::FailureCode;
use crate::inbox::{Admission, Inbox};
use crate::outbox_store::{OutboxStore, Record, Status, MAX_TERMINAL};
use crate::protocol::{delivery, DeliveryTag, RequestHeader};
use crate::trust::{SharedTrust, TrustState, TrustStatus};
use anyhow::{ensure, Context, Result};
use flutter_rust_bridge::frb;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{atomic::Ordering, Arc, Mutex as StdMutex, OnceLock};
use std::time::Duration;
use tokio::sync::{watch, Mutex, Notify, Semaphore};
use tokio::task::spawn_blocking;

pub(super) type Slot = Arc<OnceLock<Arc<Queue>>>;

pub(super) struct Queue {
    root: PathBuf,
    lan: Arc<super::lan::Discovery>,
    pub(super) store: Arc<OutboxStore>,
    pub(super) revision: watch::Sender<u64>,
    inbox: Arc<Inbox>,
    lock: StdMutex<Option<std::fs::File>>,
    state: Arc<Mutex<State>>,
    staging: Mutex<()>,
    // A delayed send must not reserve the only interactive receive permit.
    outgoing: Arc<Semaphore>,
    endpoint: iroh::Endpoint,
    trust: SharedTrust,
    activity: Arc<crate::activity::Activity>,
    power: Arc<super::relay::RelayPower>,
    stop: watch::Sender<bool>,
    wake: Notify,
    worker: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

struct State {
    ready: bool,
    entries: HashMap<String, Entry>,
}

struct Entry {
    record: Record,
    active: Option<Active>,
    last_wake_ms: u64,
}

struct Active {
    cancel: watch::Sender<bool>,
    progress: Arc<StdMutex<(u64, u64)>>,
}

impl Entry {
    fn idle(record: Record) -> Self {
        Self {
            record,
            active: None,
            last_wake_ms: 0,
        }
    }

    fn start(&mut self, job: &TransferJob) {
        self.active = Some(Active {
            cancel: job.transfer.lock().unwrap().cancel.clone(),
            progress: job.progress.clone(),
        });
        self.record.status = Status::Sending;
        self.record.attempts = self.record.attempts.saturating_add(1);
        self.record.error = None;
    }

    fn item(&self) -> OutboxItem {
        let record = &self.record;
        let header = &record.offer.header;
        let status = match record.status {
            Status::Staged => unreachable!("staging is not published"),
            Status::Waiting => "waiting",
            Status::Sending | Status::LegacyInFlight => "sending",
            Status::Delivered => "delivered",
            Status::Failed => "failed",
            Status::Expired => "expired",
            Status::Declined => "declined",
            Status::Unknown => "unknown",
        };
        OutboxItem {
            id: record.id().to_owned(),
            peer_id: record.peer.clone(),
            name: match header.kind.as_str() {
                "file" | "clipboard_file" => header.name.clone(),
                "batch" => header
                    .files
                    .first()
                    .map(|f| f.name.clone())
                    .unwrap_or_default(),
                _ => String::new(),
            },
            kind: header.kind.clone(),
            count: header.files.len().max(1) as u32,
            size: header.size,
            done: if record.status == Status::Delivered {
                header.size
            } else {
                self.active
                    .as_ref()
                    .map_or(0, |a| a.progress.lock().unwrap().0)
            },
            created_ms: record.created_ms,
            status: status.to_owned(),
            next_attempt_ms: (record.status == Status::Waiting).then_some(record.next_attempt_ms),
            error_code: record.error.clone(),
        }
    }
}

impl VelaNode {
    pub async fn configure_delivery(&self, directory: String) -> Result<()> {
        let root = PathBuf::from(directory).join(self.id());
        ensure!(root.is_absolute(), "delivery directory must be absolute");
        if self.client.restored {
            ensure!(
                self.queue()?.root == root,
                "delivery identity directory changed"
            );
            return Ok(());
        }
        let trust = self.trust.write().await;
        ensure!(
            !trust.initialized && self.delivery.get().is_none(),
            "configure delivery before loading trust"
        );
        let receipts = root.join("inbox");
        let configured_root = root.clone();
        let (lock, store, records) = spawn_blocking(move || -> Result<_> {
            let lock = delivery_store::lock(&root)?;
            let store = OutboxStore::open(root.join("outbox"))?;
            let records = store.load()?;
            Ok((lock, store, records))
        })
        .await??;
        // Resolve commit intents before the Dart receive journal can be replayed.
        let inbox = Inbox::open(receipts).await?;
        let entries = records
            .into_iter()
            .map(|record| (record.id().to_owned(), Entry::idle(record)))
            .collect();
        let queue = Arc::new(Queue {
            root: configured_root,
            lan: self.lan.clone(),
            store: Arc::new(store),
            inbox,
            lock: StdMutex::new(Some(lock)),
            state: Arc::new(Mutex::new(State {
                ready: false,
                entries,
            })),
            staging: Mutex::new(()),
            outgoing: Arc::new(Semaphore::new(1)),
            endpoint: self.endpoint.clone(),
            trust: self.trust.clone(),
            power: self.power.clone(),
            activity: self.presence.activity.clone(),
            revision: watch::channel(1).0,
            stop: watch::channel(false).0,
            wake: Notify::new(),
            worker: Mutex::new(None),
        });
        ensure!(!self.transfer_slots.is_closed(), "node closed");
        ensure!(
            self.delivery.set(queue.clone()).is_ok(),
            "delivery already configured"
        );
        *queue.worker.lock().await = Some(tokio::spawn(queue.clone().run()));
        Ok(())
    }

    fn queue(&self) -> Result<&Arc<Queue>> {
        self.delivery.get().context("delivery is not configured")
    }

    pub async fn wait_outbox(&self, after_revision: u64) -> Result<OutboxSnapshot> {
        self.client
            .observe(self.outbox_change(after_revision))
            .await
    }

    async fn outbox_change(&self, after_revision: u64) -> Result<OutboxSnapshot> {
        let queue = self.queue()?;
        let mut changes = queue.revision.subscribe();
        loop {
            let revision = *changes.borrow_and_update();
            queue.check_open()?;
            if revision != after_revision {
                let state = queue.state.lock().await;
                let mut entries: Vec<_> = state.entries.values().map(Entry::item).collect();
                entries.sort_unstable_by(|a, b| {
                    b.created_ms
                        .cmp(&a.created_ms)
                        .then_with(|| a.id.cmp(&b.id))
                });
                return Ok(OutboxSnapshot { revision, entries });
            }
            changes.changed().await?;
        }
    }

    pub async fn cancel_delivery(&self, id: String) -> Result<()> {
        let queue = self.queue()?;
        let mut state = queue.state.lock().await;
        queue.check_open()?;
        let entry = state
            .entries
            .get(&id)
            .context("delivery no longer exists")?;
        ensure!(entry.record.status.pending(), "delivery already completed");
        if let Some(active) = &entry.active {
            active.cancel.send_replace(true);
            drop(state);
            // Don't acknowledge cancellation until the worker has retired the
            // payload or recorded a possible late commit as unknown.
            let mut changes = queue.revision.subscribe();
            loop {
                queue.check_open()?;
                if !queue
                    .state
                    .lock()
                    .await
                    .entries
                    .get(&id)
                    .is_some_and(|e| e.active.is_some())
                {
                    return Ok(());
                }
                changes.changed().await?;
            }
        }
        queue.remove(&mut state, id).await
    }

    pub async fn retry_delivery(&self, id: String) -> Result<()> {
        let queue = self.queue()?;
        let mut state = queue.state.lock().await;
        queue.check_open()?;
        let entry = state
            .entries
            .get_mut(&id)
            .context("delivery no longer exists")?;
        ensure!(
            entry.record.status == Status::Waiting,
            "delivery is not waiting"
        );
        entry.record.next_attempt_ms = now_ms();
        queue.changed();
        Ok(())
    }

    pub async fn dismiss_delivery(&self, id: String) -> Result<()> {
        let queue = self.queue()?;
        let mut state = queue.state.lock().await;
        queue.check_open()?;
        let entry = state
            .entries
            .get(&id)
            .context("delivery no longer exists")?;
        ensure!(!entry.record.status.pending(), "delivery still pending");
        queue.remove(&mut state, id).await
    }
}

impl IncomingRequest {
    #[frb(sync)]
    pub fn previously_accepted(&self) -> bool {
        self.delivery.as_ref().is_some_and(|claim| claim.accepted())
    }
}

impl TransferJob {
    /// Returns true only after a receipt. False means a private copy is queued.
    pub async fn submit(&self, peer_id: String, paths: Vec<String>, kind: String) -> Result<bool> {
        let _run = self.start()?;
        let queue = self
            .delivery
            .as_ref()
            .context("delivery is not configured")?;
        let session = {
            let state = self.trust.read().await;
            ensure!(
                state.status(&peer_id) == TrustStatus::Paired,
                "untrusted device"
            );
            state
                .sessions
                .get(&peer_id)
                .context("untrusted device")?
                .clone()
        };
        let _staging = queue.staging.lock().await;
        queue.check_open()?;
        queue.lan.request();
        let store = queue.store.clone();
        let stop = queue.stop.subscribe();
        let cancel = self.transfer.lock().unwrap().cancel.subscribe();
        let original = session.clone();
        let mut record = spawn_blocking(move || {
            store.prepare(&peer_id, &paths, &kind, || {
                *cancel.borrow() || *stop.borrow() || original.is_revoked()
            })
        })
        .await??;
        let permit = queue.outgoing.clone().try_acquire_owned().ok();
        {
            let trust = self.trust.read().await;
            let mut state = queue.state.lock().await;
            if !trust.is_current(&record.peer, &session) || *queue.stop.borrow() || self.cancelled()
            {
                queue.delete_files(record.id().to_owned()).await?;
                return Err(FailureCode::Cancelled.error("submission cancelled"));
            }
            ensure!(state.ready, "delivery store unavailable");
            record.status = Status::Waiting;
            let mut entry = Entry::idle(record);
            let start = permit.is_some()
                && !queue.power.sleeping()
                && !state
                    .entries
                    .values()
                    .any(|e| e.record.peer == entry.record.peer && e.record.status.pending());
            if start {
                entry.start(self);
            }
            if let Err(error) = queue.persist(&entry.record).await {
                queue.delete_files(entry.record.id().to_owned()).await?;
                return Err(error);
            }
            record = entry.record.clone();
            state.entries.insert(record.id().to_owned(), entry);
            queue.changed();
            if !start {
                return Ok(false);
            }
        }
        queue.execute(self, &record).await
    }

    fn cancelled(&self) -> bool {
        *self.transfer.lock().unwrap().cancel.borrow()
    }
}

impl Queue {
    fn changed(&self) {
        self.revision.send_modify(|n| *n = n.wrapping_add(1));
        self.wake.notify_one();
    }

    fn check_open(&self) -> Result<()> {
        if *self.stop.borrow() {
            return Err(FailureCode::NodeClosed.error("endpoint closed"));
        }
        Ok(())
    }

    pub(super) fn stop(&self) {
        self.stop.send_replace(true);
        self.outgoing.close();
        self.changed();
    }

    pub(super) async fn close(&self) {
        if let Some(worker) = self.worker.lock().await.take() {
            let _ = worker.await;
        }
        let _submissions = self.staging.lock().await;
        let _updates = self.state.lock().await;
        self.inbox.close().await;
        self.lock.lock().unwrap().take();
    }

    pub(super) async fn admit(
        &self,
        peer: &str,
        header: &RequestHeader,
        tag: &DeliveryTag,
    ) -> Admission {
        if *self.stop.borrow() || self.power.sleeping() {
            return Admission::Reply(delivery::BUSY);
        }
        // Two interactive sends reserve their local receive slots. Break a
        // collision in just one direction and retry the other after the ACK.
        if self.endpoint.id().to_string().as_str() < peer
            && self
                .state
                .lock()
                .await
                .entries
                .values()
                .any(|entry| entry.record.peer == peer && entry.active.is_some())
        {
            return Admission::Reply(delivery::BUSY);
        }
        self.reachable(Some(peer)).await;
        match self.inbox.admit(peer, header, tag).await {
            Ok(admission) => admission,
            Err(_) => Admission::Reply(delivery::BUSY),
        }
    }

    pub(super) async fn reconcile(&self, trust: &TrustState) -> Result<()> {
        let trusted: HashSet<_> = trust.sessions.keys().cloned().collect();
        let mut state = self.state.lock().await;
        self.check_open()?;
        let first = !state.ready;
        state.ready = false;
        self.inbox.retain_peers(&trusted).await?;
        let obsolete = state
            .entries
            .iter()
            .filter(|(_, e)| !trusted.contains(&e.record.peer))
            .map(|(id, _)| id.clone())
            .collect::<Vec<_>>();
        for id in obsolete {
            self.remove(&mut state, id).await?;
        }
        if first {
            for entry in state
                .entries
                .values_mut()
                .filter(|e| e.record.status == Status::Waiting)
            {
                entry.record.next_attempt_ms = now_ms();
            }
        }
        state.ready = true;
        self.changed();
        Ok(())
    }

    pub(super) async fn forget(&self, peer: &str) -> Result<()> {
        let mut state = self.state.lock().await;
        self.check_open()?;
        self.inbox.forget(peer).await?;
        let invalid = state
            .entries
            .iter()
            .filter(|(_, e)| e.record.peer == peer)
            .map(|(id, _)| id.clone())
            .collect::<Vec<_>>();
        for id in invalid {
            self.remove(&mut state, id).await?;
        }
        Ok(())
    }

    pub(super) async fn reachable(&self, peer: Option<&str>) {
        if *self.stop.borrow() || self.power.sleeping() {
            return;
        }
        let now = now_ms();
        let mut state = self.state.lock().await;
        let mut changed = false;
        for entry in state.entries.values_mut() {
            if entry.record.status == Status::Waiting
                && peer.is_none_or(|id| id == entry.record.peer)
                && now.saturating_sub(entry.last_wake_ms) >= 3000
            {
                entry.last_wake_ms = now;
                entry.record.next_attempt_ms = now;
                changed = true;
            }
        }
        if changed {
            self.changed();
        } else if peer.is_none() {
            self.wake.notify_one();
        }
    }

    async fn delete_files(&self, id: String) -> Result<()> {
        let store = self.store.clone();
        spawn_blocking(move || store.remove(&id)).await?
    }

    async fn remove(&self, state: &mut State, id: String) -> Result<()> {
        if let Some(active) = state
            .entries
            .get(&id)
            .and_then(|entry| entry.active.as_ref())
        {
            active.cancel.send_replace(true);
        }
        self.delete_files(id.clone()).await?;
        state.entries.remove(&id);
        self.changed();
        Ok(())
    }

    async fn persist(&self, record: &Record) -> Result<()> {
        let store = self.store.clone();
        let record = record.clone();
        spawn_blocking(move || {
            store.save(&record)?;
            if !record.status.pending() {
                store.clear_payload(record.id())?;
            }
            Ok(())
        })
        .await?
    }

    // The send future can be dropped on cancellation. Move the guard into the
    // writer: a late write must never overwrite cancellation or the final ACK.
    pub(super) async fn before_payload(&self, record: &Record, legacy: bool) -> Result<()> {
        let mut state = self.state.clone().lock_owned().await;
        self.check_open()?;
        let store = self.store.clone();
        let id = record.id().to_owned();
        spawn_blocking(move || {
            let entry = state.entries.get_mut(&id).context("delivery revoked")?;
            ensure!(entry.active.is_some(), "delivery no longer sending");
            if legacy {
                entry.record.status = Status::LegacyInFlight;
            } else {
                let tag = entry
                    .record
                    .offer
                    .delivery
                    .as_mut()
                    .context("missing local delivery ID")?;
                if tag.known {
                    return Ok(());
                }
                tag.known = true;
            }
            store
                .save(&entry.record)
                .map_err(|_| FailureCode::SaveFailed.error("cannot persist delivery decision"))
        })
        .await?
    }

    async fn execute(&self, job: &TransferJob, record: &Record) -> Result<bool> {
        let mut stop = self.stop.subscribe();
        let result = tokio::select! {
            biased;
            _ = stop.wait_for(|closed| *closed) => Err(FailureCode::NodeClosed.error("node closed")),
            result = job.send_record(self, record) => result,
        };
        let mut state = self.state.lock().await;
        let Some(entry) = state.entries.get_mut(record.id()) else {
            return Err(FailureCode::Cancelled.error("delivery revoked"));
        };
        let legacy = entry.record.status == Status::LegacyInFlight;
        let possible = job.receipt_possible.load(Ordering::Acquire);
        let cancelled = job.cancelled();
        let code = result.as_ref().err().and_then(FailureCode::of);
        let status = if result.is_ok() {
            Status::Delivered
        } else if code == Some(FailureCode::Declined) {
            Status::Declined
        } else if code == Some(FailureCode::SaveFailed) {
            Status::Failed
        } else if (possible && (cancelled || legacy))
            || (code == Some(FailureCode::ResultUnknown) && !possible)
        {
            Status::Unknown
        } else if cancelled || code == Some(FailureCode::Cancelled) {
            // A failed unlink must not strand the command waiting on an
            // active entry, or put the cancelled payload back on the wire.
            if self.delete_files(record.id().to_owned()).await.is_ok() {
                state.entries.remove(record.id());
                self.changed();
                return Err(FailureCode::Cancelled.error("delivery cancelled"));
            }
            entry.active = None;
            entry.record.status = Status::Failed;
            entry.record.error = Some(FailureCode::SaveFailed.as_str().to_owned());
            let cleanup = self.persist(&entry.record).await;
            self.changed();
            cleanup?;
            return Err(FailureCode::SaveFailed.error("cannot remove cancelled delivery"));
        } else if matches!(
            code,
            Some(
                FailureCode::Network
                    | FailureCode::Timeout
                    | FailureCode::NodeClosed
                    | FailureCode::ResultUnknown
            )
        ) {
            Status::Waiting
        } else {
            Status::Failed
        };
        entry.active = None;
        entry.record.status = status;
        entry.record.error = code.map(|code| code.as_str().to_owned());
        if status == Status::Waiting {
            let backoff = (3000u64 << entry.record.attempts.saturating_sub(1).min(6)).min(120_000);
            entry.record.next_attempt_ms = now_ms().saturating_add(backoff);
        }
        let saved = self.persist(&entry.record).await;
        self.changed();
        // A prior durable decision always exists. Never create a second ID on
        // a cleanup error after the peer has already saved this one.
        if saved.is_err() {
            log::warn!("delivery cleanup pending until restart");
        }
        match status {
            Status::Delivered => Ok(true),
            Status::Waiting => Ok(false),
            Status::Unknown => {
                Err(FailureCode::ResultUnknown.error("receiver may have saved the transfer"))
            }
            _ => result.map(|_| false),
        }
    }

    async fn run(self: Arc<Self>) {
        tokio::select! {
            _ = self.inbox.maintain() => (),
            _ = self.process_outbox() => (),
        }
    }

    async fn process_outbox(&self) {
        while !*self.stop.borrow() {
            let changed = self.wake.notified();
            match self.next().await {
                Ok(Next::Idle) => changed.await,
                Ok(Next::Wait(delay)) => tokio::select! {
                    _ = changed => (),
                    _ = tokio::time::sleep(delay) => (),
                },
                Ok(Next::Send(id)) => {
                    let Ok(permit) = self.outgoing.clone().acquire_owned().await else {
                        break;
                    };
                    let job = TransferJob::new(
                        self.activity.clone(),
                        self.endpoint.clone(),
                        self.trust.clone(),
                        None,
                        permit,
                    );
                    let Ok(_run) = job.start() else { break };
                    let record = {
                        let mut state = self.state.lock().await;
                        if !state.ready || self.power.sleeping() {
                            continue;
                        }
                        let Some(entry) = state.entries.get_mut(&id) else {
                            continue;
                        };
                        if entry.record.status != Status::Waiting
                            || entry.record.created_ms.saturating_add(LIFETIME_MS) <= now_ms()
                        {
                            continue;
                        }
                        entry.start(&job);
                        self.changed();
                        entry.record.clone()
                    };
                    let _ = self.execute(&job, &record).await;
                }
                Err(_) => {
                    log::warn!("delivery maintenance unavailable");
                    tokio::select! {
                        _ = changed => (),
                        _ = tokio::time::sleep(Duration::from_secs(60)) => (),
                    }
                }
            }
        }
    }

    async fn next(&self) -> Result<Next> {
        let mut state = self.state.lock().await;
        if !state.ready || state.entries.is_empty() {
            return Ok(Next::Idle);
        }
        let now = now_ms();
        let mut deadline = u64::MAX;
        let mut terminal = Vec::new();
        let mut candidate: Option<&Record> = None;
        for entry in state.entries.values_mut() {
            let record = &mut entry.record;
            if record.status == Status::Waiting {
                let expiry = record.created_ms.saturating_add(LIFETIME_MS);
                if now >= expiry {
                    record.status = Status::Expired;
                    record.error = None;
                    self.persist(record).await?;
                    self.changed();
                } else {
                    deadline = deadline.min(expiry);
                    if !self.power.sleeping() {
                        deadline = deadline.min(record.next_attempt_ms);
                        if record.next_attempt_ms <= now
                            && candidate.is_none_or(|other| {
                                (record.next_attempt_ms, record.created_ms)
                                    < (other.next_attempt_ms, other.created_ms)
                            })
                        {
                            candidate = Some(record);
                        }
                    }
                    continue;
                }
            }
            if !record.status.pending() {
                terminal.push((record.created_ms, record.id().to_owned()));
            }
        }
        let candidate = candidate.map(|record| record.id().to_owned());
        if terminal.len() > MAX_TERMINAL {
            terminal.sort_unstable();
            let surplus = terminal.len() - MAX_TERMINAL;
            for (_, id) in terminal.into_iter().take(surplus) {
                self.remove(&mut state, id).await?;
            }
        }
        Ok(if let Some(id) = candidate {
            Next::Send(id)
        } else if deadline == u64::MAX {
            Next::Idle
        } else {
            Next::Wait(Duration::from_millis(deadline.saturating_sub(now)))
        })
    }
}

enum Next {
    Idle,
    Wait(Duration),
    Send(String),
}
