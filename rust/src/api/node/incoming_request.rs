use super::request_io::response_acknowledged;
use super::transfer::{
    receive_transfer_path, set_transfer_connection, wait_for_cancellation, with_path_monitor,
};
use super::transfer_io::{create_unique_destination, receive_file_contents_and_checksum};
use super::validation::{valid_device_name, valid_device_type};
use super::{
    DeviceInfo, IncomingRequest, IncomingRequestInfo, Request, TransferJob, TransferOffer,
};
use crate::content_kind::ContentKind;
use crate::failure_code::FailureCode;
use crate::inbox::{persist_marker, Attempt, Claim};
use crate::protocol::{delivery, PAIRING_COMPLETE};
use anyhow::Context;
use anyhow::{anyhow, bail, Result};
use flutter_rust_bridge::frb;
use iroh::endpoint::{RecvStream, SendStream};
use sha2::{Digest, Sha256};
use std::future::Future;
use std::path::Path;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

impl IncomingRequest {
    pub async fn wait_for_connection_close(&self) {
        self._connection.closed().await;
    }

    #[frb(sync)]
    pub fn info(&self) -> IncomingRequestInfo {
        match &self.request {
            Request::Pairing(info) => IncomingRequestInfo {
                name: String::new(),
                size: 0,
                sender: self.sender.clone(),
                kind: String::new(),
                files: Vec::new(),
                pairing: Some(info.clone()),
            },
            Request::Transfer(offer) => IncomingRequestInfo {
                name: offer.name.clone(),
                size: offer.size,
                sender: self.sender.clone(),
                kind: offer.kind.wire_name().into(),
                files: offer.files.iter().map(|file| file.name.clone()).collect(),
                pairing: None,
            },
        }
    }

    pub async fn decline(&self) -> Result<()> {
        self.reject(false).await
    }

    pub async fn defer(&self) -> Result<()> {
        self.reject(true).await
    }

    async fn reject(&self, temporary: bool) -> Result<()> {
        let mut send = self
            .send
            .lock()
            .await
            .take()
            .ok_or_else(|| anyhow!("offer already handled"))?;
        let mut response = delivery::DECLINED;
        if let Some(claim) = &self.delivery {
            let attempt = claim.take()?;
            if temporary {
                response = delivery::BUSY;
            } else {
                attempt.decline().await?;
            }
        }
        send.write_u8(response).await?;
        if matches!(self.request, Request::Pairing(_)) {
            return self.finish_pairing_response(&mut send).await;
        }
        send.finish()?;
        let result = tokio::time::timeout(std::time::Duration::from_secs(2), send.stopped())
            .await
            .context("decline acknowledgement timed out")?;
        response_acknowledged(result)
    }

    pub async fn decline_pair_conflict(&self) -> Result<()> {
        if !matches!(self.request, Request::Pairing(_)) {
            bail!("not a pairing request")
        }
        let mut send = self
            .send
            .lock()
            .await
            .take()
            .ok_or_else(|| anyhow!("offer already handled"))?;
        send.write_u8(2).await?;
        self.finish_pairing_response(&mut send).await
    }

    pub async fn accept_pair(&self, name: String, device_type: String) -> Result<()> {
        if !matches!(self.request, Request::Pairing(_))
            || !valid_device_name(&name)
            || !valid_device_type(&device_type)
        {
            bail!("invalid pairing information")
        }
        let mut send = self
            .send
            .lock()
            .await
            .take()
            .ok_or_else(|| anyhow!("offer already handled"))?;
        let data = serde_json::to_vec(&DeviceInfo { name, device_type })?;
        send.write_u8(1).await?;
        send.write_u32(data.len() as u32).await?;
        send.write_all(&data).await?;
        self.finish_pairing_response(&mut send).await
    }

    async fn finish_pairing_response(&self, send: &mut iroh::endpoint::SendStream) -> Result<()> {
        send.finish()?;
        let mut recv = self
            .recv
            .lock()
            .await
            .take()
            .ok_or_else(|| anyhow!("pairing already handled"))?;
        let confirmation = tokio::time::timeout(std::time::Duration::from_secs(10), recv.read_u8())
            .await
            .context("pairing confirmation timed out")??;
        if confirmation != 1 {
            bail!("invalid pairing confirmation")
        }
        let mut extra = [0u8; 1];
        match tokio::time::timeout(std::time::Duration::from_secs(10), recv.read(&mut extra))
            .await
            .context("pairing confirmation timed out")??
        {
            None => {}
            Some(_) => bail!("unexpected pairing confirmation data"),
        }
        self._connection
            .close(PAIRING_COMPLETE.into(), b"pairing complete");
        Ok(())
    }

    async fn authorized(
        &self,
    ) -> Result<tokio::sync::RwLockReadGuard<'_, crate::trust::TrustState>> {
        let state = self.trust.read().await;
        let Some(session) = self.session.as_ref() else {
            bail!("sender is no longer paired")
        };
        if !state.is_current(&self.sender, session) {
            bail!("sender is no longer paired")
        }
        Ok(state)
    }

    async fn accept_transfer(
        &self,
        send: &mut SendStream,
        attempt: Option<&mut Attempt>,
    ) -> Result<Option<crate::partial::Parts>> {
        let _session = self.authorized().await?;
        let durable = attempt.is_some();
        let mut parts = None;
        if let Some(attempt) = attempt {
            parts = attempt.reserve().await?;
            attempt.accept().await?;
        }
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            if durable {
                send.write_u8(delivery::ACCEPT).await?;
                send.write_u64(parts.as_ref().map_or(0, |p| p.offset()))
                    .await
            } else {
                send.write_u8(delivery::LEGACY).await
            }
        })
        .await
        .map_err(|_| FailureCode::Timeout.error("acceptance timed out"))?
        .map_err(|error| FailureCode::Network.error(error))?;
        Ok(parts)
    }

    fn transfer_offer(&self, job: &TransferJob) -> Result<&TransferOffer> {
        if !Arc::ptr_eq(&self.trust, &job.trust) {
            bail!("transfer job belongs to another node")
        }
        match &self.request {
            Request::Transfer(offer) => Ok(offer),
            Request::Pairing(_) => bail!("not a transfer request"),
        }
    }

    async fn take_transfer_streams(&self) -> Result<(SendStream, RecvStream)> {
        let send = self
            .send
            .lock()
            .await
            .take()
            .ok_or_else(|| anyhow!("offer already handled"))?;
        let recv = self
            .recv
            .lock()
            .await
            .take()
            .ok_or_else(|| anyhow!("offer already handled"))?;
        Ok((send, recv))
    }

    pub async fn receive_files(
        &self,
        directory: String,
        job: &TransferJob,
        completion_path: Option<String>,
    ) -> Result<Vec<String>> {
        let metadata = self.transfer_offer(job)?;
        if metadata.kind != ContentKind::Batch {
            bail!("not a batch transfer")
        }
        self.receive(metadata, &directory, job, completion_path)
            .await
    }

    pub async fn receive_file(
        &self,
        directory: String,
        job: &TransferJob,
        completion_path: Option<String>,
    ) -> Result<String> {
        let metadata = self.transfer_offer(job)?;
        if metadata.kind == ContentKind::Batch {
            bail!("not a single-file transfer")
        }
        self.receive(metadata, &directory, job, completion_path)
            .await?
            .pop()
            .context("missing received file")
    }

    async fn receive(
        &self,
        metadata: &TransferOffer,
        directory: &str,
        job: &TransferJob,
        completion_path: Option<String>,
    ) -> Result<Vec<String>> {
        let _run = match job.start() {
            Ok(run) => run,
            Err(error) => {
                if let (Some(claim), Some(FailureCode::Cancelled)) =
                    (&self.delivery, FailureCode::of(&error))
                {
                    let _streams = self.take_transfer_streams().await?;
                    claim.take()?.fail().await?;
                }
                return Err(error);
            }
        };
        let (mut send, mut recv) = self.take_transfer_streams().await?;
        let mut attempt = self.delivery.as_ref().map(Claim::take).transpose()?;
        let mut outcome = job.activity.receiving();
        let cancel = job.transfer.lock().unwrap().cancel.subscribe();
        *job.progress.lock().unwrap() = (0, metadata.size);
        let batch = metadata.kind == ContentKind::Batch;
        let count = if batch { metadata.files.len() } else { 1 };
        let mut paths = Vec::new();
        let mut deferred = false;
        let receive = async {
            set_transfer_connection(&job.transfer, &self._connection, false)?;
            let parts = match self.accept_transfer(&mut send, attempt.as_mut()).await {
                Err(error) if FailureCode::of(&error) == Some(FailureCode::StorageFull) => {
                    deferred = true;
                    let _ = send.write_u8(delivery::BUSY).await;
                    let _ = send.finish();
                    return Err(error);
                }
                result => result?,
            };
            let mut verified = Vec::new();
            if parts.is_some() {
                verified.reserve(count);
            } else {
                paths.reserve(count);
            }
            let mut delivery = attempt.as_ref().map(|attempt| (attempt, Sha256::new()));
            let mut completed = Vec::new();
            let mut last_report = (0, tokio::time::Instant::now());
            let mut buf = vec![0u8; 64 * 1024];
            for index in 0..count {
                if *cancel.borrow() {
                    return Err(FailureCode::Cancelled.error("transfer cancelled"));
                }
                let (name, size) = if batch {
                    let entry = &metadata.files[index];
                    (&entry.name, entry.size)
                } else {
                    (&metadata.name, metadata.size)
                };
                // Opening a file cannot be cancelled. Track every creation and
                // drain any pending writes before cleanup (also on Windows).
                let (offset, mut file) = if let Some(parts) = &parts {
                    parts.file(index).await?
                } else {
                    let (path, file) =
                        create_unique_destination(Path::new(directory), name).await?;
                    paths.push(path);
                    (0, file)
                };
                let received = cancellable_receive(
                    &cancel,
                    receive_file_contents_and_checksum(
                        &mut recv,
                        &mut send,
                        &mut file,
                        offset..size,
                        &mut buf,
                        job,
                        &mut last_report,
                    ),
                )
                .await;
                if received.is_ok() && attempt.is_some() {
                    file.sync_all().await.map_err(|error| {
                        FailureCode::SaveFailed.io(error, "cannot sync destination")
                    })?;
                }
                drop(file.into_std().await);
                let digest = match received {
                    Err(error) if FailureCode::of(&error) == Some(FailureCode::SourceChanged) => {
                        // An old prefix failed verification. Clear it once;
                        // a fresh receive uses the normal terminal checksum path.
                        parts
                            .as_ref()
                            .context("missing checkpoint")?
                            .reset()
                            .await?;
                        return Err(
                            FailureCode::Network.error("retry without corrupted checkpoint")
                        );
                    }
                    result => result?,
                };
                if let Some((_, hash)) = &mut delivery {
                    hash.update(digest);
                }
                if parts.is_some() {
                    verified.push((name.clone(), size, digest));
                } else if completion_path.is_some() {
                    completed.push(completion_entry(&paths[index], size, digest));
                }
            }
            let publication = if let Some(parts) = parts {
                let publication = parts
                    .prepare(directory.into(), verified, cancel.clone())
                    .await?;
                if completion_path.is_some() {
                    completed.extend(
                        publication
                            .entries()
                            .map(|(path, size, digest)| completion_entry(path, size, digest)),
                    );
                }
                Some(publication)
            } else {
                None
            };
            // Commit is deliberately not raced against cancellation or stream
            // close. A committed marker is a save, even with a lost receipt.
            let _session = self.authorized().await?;
            if *cancel.borrow() {
                return Err(FailureCode::Cancelled.error("transfer cancelled"));
            }
            if let Some((attempt, hash)) = delivery {
                let saved = attempt
                    .save(
                        hash.finalize().into(),
                        completion_path,
                        completed,
                        publication,
                    )
                    .await?;
                if !saved.is_empty() {
                    paths = saved;
                }
            } else if let Some(path) = completion_path {
                tokio::task::spawn_blocking(move || {
                    persist_marker(Path::new(&path), &serde_json::to_vec(&completed)?)
                })
                .await??;
            }
            Ok(())
        };
        let result = with_path_monitor(
            receive,
            receive_transfer_path(&self._connection, &job.transfer),
        )
        .await;
        if let Err(error) = result {
            if FailureCode::of(&error) == Some(FailureCode::ResultUnknown) {
                // The receive journal still owns this save. Dart must retain
                // its marker until the ledger has been finalized on restart.
                outcome.saved = true;
                return Err(error);
            }
            for path in &paths {
                remove_incomplete_file(path).await;
            }
            let cancelled = *cancel.borrow()
                || matches!(self._connection.close_reason(),
                Some(iroh::endpoint::ConnectionError::ApplicationClosed(close))
                    if close.error_code.into_inner() == u64::from(delivery::CANCELLED));
            if let Some(attempt) = &attempt {
                if cancelled
                    || (!deferred
                        && !matches!(
                            FailureCode::of(&error),
                            Some(
                                FailureCode::Network
                                    | FailureCode::Timeout
                                    | FailureCode::NodeClosed
                            )
                        ))
                {
                    attempt.fail().await?;
                }
            }
            if cancelled {
                return Err(FailureCode::Cancelled.error("transfer cancelled"));
            }
            return Err(error);
        }
        outcome.saved = true;
        let _ = cancellable_receive(&cancel, acknowledge_saved_files(&mut send)).await;
        Ok(paths
            .into_iter()
            .map(|path| path.to_string_lossy().into_owned())
            .collect())
    }
}

fn completion_entry(path: &Path, size: u64, digest: [u8; 32]) -> serde_json::Value {
    serde_json::json!({
        "path": path.to_string_lossy(),
        "size": size,
        "sha256": hex::encode(digest),
    })
}

async fn cancellable_receive<T>(
    cancel: &tokio::sync::watch::Receiver<bool>,
    work: impl Future<Output = Result<T>>,
) -> Result<T> {
    tokio::select! {
        biased;
        _ = wait_for_cancellation(cancel.clone()) =>
            Err(FailureCode::Cancelled.error("transfer cancelled")),
        result = work => result,
    }
}

async fn remove_incomplete_file(path: &Path) {
    if let Err(error) = tokio::fs::remove_file(path).await {
        if error.kind() != std::io::ErrorKind::NotFound {
            log::warn!("could not clean up incomplete receive: {}", error.kind());
        }
    }
}

async fn acknowledge_saved_files(send: &mut SendStream) -> Result<()> {
    tokio::time::timeout(super::transfer::TRANSFER_STALL_TIMEOUT, async {
        send.write_u8(1).await?;
        send.finish()?;
        let _ = send.stopped().await?;
        Ok::<(), anyhow::Error>(())
    })
    .await
    .context("receipt acknowledgment timed out")?
}
