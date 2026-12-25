use super::request_io::check_response_end;
use super::{TransferJob, TransferProgress, TransferState, VelaNode};
use crate::failure_code::FailureCode;
use anyhow::{bail, Result};
use flutter_rust_bridge::frb;
use std::future::Future;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Mutex as StdMutex,
};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::watch;

pub(super) const TRANSFER_STALL_TIMEOUT: Duration = Duration::from_secs(120);
pub(super) const TRANSFER_OFFER_TIMEOUT: Duration = Duration::from_secs(300);
pub(super) const TRANSFER_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

pub(super) fn selected_path(conn: &iroh::endpoint::Connection) -> &'static str {
    for path in conn.paths().iter() {
        if path.is_selected() {
            return if path.is_relay() {
                "relay"
            } else if path.is_ip() {
                "direct"
            } else {
                ""
            };
        }
    }
    ""
}

pub(super) async fn publish_transfer_path(conn: &iroh::endpoint::Connection) {
    let Ok(mut stream) = conn.open_uni().await else {
        return;
    };
    let mut previous = None;
    loop {
        let value = match selected_path(conn) {
            "direct" => 1,
            "relay" => 2,
            _ => 0,
        };
        if previous != Some(value) {
            if stream.write_u8(value).await.is_err() {
                return;
            }
            previous = Some(value);
        }
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    }
}

pub(super) async fn receive_transfer_path(
    conn: &iroh::endpoint::Connection,
    transfer: &StdMutex<TransferState>,
) {
    let Ok(mut stream) = conn.accept_uni().await else {
        return;
    };
    while let Ok(value) = stream.read_u8().await {
        let path = match value {
            0 => "",
            1 => "direct",
            2 => "relay",
            _ => break,
        };
        transfer.lock().unwrap().remote_path = path.to_owned();
    }
    transfer.lock().unwrap().remote_path.clear();
}

pub(super) async fn with_path_monitor<F: Future, M: Future<Output = ()>>(
    work: F,
    monitor: M,
) -> F::Output {
    tokio::pin!(work);
    tokio::select! { result = &mut work => result, _ = monitor => work.await }
}

pub(super) async fn wait_for_cancellation(mut receiver: watch::Receiver<bool>) {
    if !*receiver.borrow() {
        let _ = receiver.changed().await;
    }
}

pub(super) async fn read_receipt_progress(
    recv: &mut iroh::endpoint::RecvStream,
    progress: &StdMutex<(u64, u64)>,
    total: u64,
    revision: Option<&watch::Sender<u64>>,
) -> Result<()> {
    read_receipt_progress_with_timeout(recv, progress, total, TRANSFER_STALL_TIMEOUT, revision)
        .await
}

pub(super) async fn read_receipt_progress_with_timeout(
    recv: &mut iroh::endpoint::RecvStream,
    progress: &StdMutex<(u64, u64)>,
    total: u64,
    timeout: Duration,
    revision: Option<&watch::Sender<u64>>,
) -> Result<()> {
    let mut published = tokio::time::Instant::now();
    let mut previous = 0;
    let mut deadline = tokio::time::Instant::now() + timeout;
    loop {
        match tokio::time::timeout_at(deadline, recv.read_u8())
            .await
            .map_err(|_| FailureCode::Timeout.error("receipt progress timed out"))?
            .map_err(|error| FailureCode::Network.error(error))?
        {
            1 => return check_response_end(recv).await,
            2 => {
                let done = tokio::time::timeout_at(deadline, recv.read_u64())
                    .await
                    .map_err(|_| FailureCode::Timeout.error("receipt progress frame timed out"))?
                    .map_err(|error| FailureCode::Network.error(error))?;
                if done < previous || done > total {
                    bail!("invalid receive progress")
                }
                if done > previous {
                    deadline = tokio::time::Instant::now() + timeout;
                }
                previous = done;
                *progress.lock().unwrap() = (done.min(total.saturating_sub(1)), total);
                if let Some(revision) = revision {
                    if published.elapsed() >= Duration::from_millis(250) {
                        revision.send_modify(|n| *n = n.wrapping_add(1));
                        published = tokio::time::Instant::now();
                    }
                }
            }
            0 => {
                check_response_end(recv).await?;
                return Err(FailureCode::SaveFailed.error("receiver could not save file"));
            }
            _ => bail!("invalid receive response"),
        }
    }
}

pub(super) async fn report_receipt_progress(
    send: &mut iroh::endpoint::SendStream,
    done: u64,
    last: &mut (u64, tokio::time::Instant),
) -> Result<()> {
    if done.saturating_sub(last.0) >= 512 * 1024
        || last.1.elapsed() >= std::time::Duration::from_millis(300)
    {
        tokio::time::timeout(TRANSFER_STALL_TIMEOUT, async {
            send.write_u8(2).await?;
            send.write_u64(done).await
        })
        .await
        .map_err(|_| FailureCode::Timeout.error("receipt progress send timed out"))?
        .map_err(|error| FailureCode::Network.error(error))?;
        *last = (done, tokio::time::Instant::now());
    }
    Ok(())
}

pub(super) fn set_transfer_connection(
    transfer: &StdMutex<TransferState>,
    conn: &iroh::endpoint::Connection,
    sending: bool,
) -> Result<()> {
    let mut state = transfer.lock().unwrap();
    if *state.cancel.borrow() {
        conn.close(
            crate::protocol::delivery::CANCELLED.into(),
            b"transfer cancelled",
        );
        return Err(FailureCode::Cancelled.error("transfer cancelled"));
    }
    state.connection = Some(conn.clone());
    state.sending = sending;
    state.remote_path.clear();
    Ok(())
}

impl VelaNode {
    #[frb(sync)]
    pub fn new_transfer_job(&self) -> Result<TransferJob> {
        let permit =
            self.transfer_slots
                .clone()
                .try_acquire_owned()
                .map_err(|error| match error {
                    tokio::sync::TryAcquireError::Closed => {
                        FailureCode::NodeClosed.error("endpoint closed")
                    }
                    tokio::sync::TryAcquireError::NoPermits => {
                        anyhow::anyhow!("transfer already active")
                    }
                })?;
        Ok(TransferJob::new(
            self.presence.activity.clone(),
            self.endpoint.clone(),
            self.trust.clone(),
            self.delivery.get().cloned(),
            permit,
        ))
    }
}

impl TransferJob {
    pub(super) fn new(
        activity: std::sync::Arc<crate::activity::Activity>,
        endpoint: iroh::Endpoint,
        trust: crate::trust::SharedTrust,
        delivery: Option<std::sync::Arc<super::delivery::Queue>>,
        permit: tokio::sync::OwnedSemaphorePermit,
    ) -> Self {
        Self {
            delivery,
            activity,
            endpoint,
            trust,
            progress: std::sync::Arc::new(StdMutex::new((0, 0))),
            transfer: StdMutex::new(TransferState {
                cancel: watch::channel(false).0,
                connection: None,
                sending: false,
                remote_path: String::new(),
                final_udp_bytes_sent: 0,
            }),
            started: AtomicBool::new(false),
            receipt_possible: AtomicBool::new(false),
            permit: StdMutex::new(Some(permit)),
        }
    }
}

pub(super) struct TransferRun<'a>(&'a TransferJob);

impl Drop for TransferRun<'_> {
    fn drop(&mut self) {
        {
            let mut state = self.0.transfer.lock().unwrap();
            if let Some(connection) = state.connection.take() {
                state.final_udp_bytes_sent = connection.stats().udp_tx.bytes;
                if state.sending {
                    state.remote_path = selected_path(&connection).to_owned();
                    // The sender has consumed the final response (or failed).
                    // The receiver must not close before the sender reads it.
                    connection.close(0u32.into(), b"transfer finished");
                }
            }
        }
        self.0.permit.lock().unwrap().take();
    }
}

impl TransferJob {
    pub(super) fn start(&self) -> Result<TransferRun<'_>> {
        if self.started.swap(true, Ordering::AcqRel) {
            bail!("transfer job already started")
        }
        let run = TransferRun(self);
        if *self.transfer.lock().unwrap().cancel.borrow() {
            return Err(FailureCode::Cancelled.error("transfer cancelled"));
        }
        if self.node_is_closing() {
            return Err(FailureCode::NodeClosed.error("endpoint closed"));
        }
        Ok(run)
    }

    pub(super) fn node_is_closing(&self) -> bool {
        self.permit
            .lock()
            .unwrap()
            .as_ref()
            .is_some_and(|permit| permit.semaphore().is_closed())
    }

    #[frb(sync)]
    pub fn progress(&self) -> TransferProgress {
        let (done, total) = *self.progress.lock().unwrap();
        let state = self.transfer.lock().unwrap();
        let Some(conn) = state.connection.clone() else {
            return TransferProgress {
                done,
                total,
                path: state.remote_path.clone(),
                udp_bytes_sent: state.final_udp_bytes_sent,
            };
        };
        let path = if state.sending {
            selected_path(&conn)
        } else {
            &state.remote_path
        }
        .to_owned();
        TransferProgress {
            done,
            total,
            path,
            udp_bytes_sent: conn.stats().udp_tx.bytes,
        }
    }

    #[frb(sync)]
    pub fn cancel(&self) {
        let state = self.transfer.lock().unwrap();
        state.cancel.send_replace(true);
        if let Some(conn) = &state.connection {
            conn.close(
                crate::protocol::delivery::CANCELLED.into(),
                b"transfer cancelled",
            );
        }
        if !self.started.load(Ordering::Acquire) {
            self.permit.lock().unwrap().take();
        }
    }
}
