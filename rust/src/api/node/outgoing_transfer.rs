use super::request_io::check_response_end;
use super::transfer::{
    publish_transfer_path, read_receipt_progress, set_transfer_connection, wait_for_cancellation,
    with_path_monitor, TRANSFER_CONNECT_TIMEOUT, TRANSFER_OFFER_TIMEOUT, TRANSFER_STALL_TIMEOUT,
};
use super::transfer_io::send_file_contents_and_checksum;
use super::validation::valid_file_name;
use super::TransferJob;
use crate::content_kind::ContentKind;
use crate::failure_code::FailureCode;
use crate::protocol::{alpn, RequestHeader, TransferFileHeader, MAX_HEADER};
use crate::trust::TrustStatus;
use anyhow::Context;
use anyhow::{anyhow, bail, Result};
use iroh::EndpointId;
use std::path::Path;
use std::str::FromStr;
use std::sync::atomic::Ordering;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

impl TransferJob {
    async fn connect_transfer(
        &self,
        target: iroh::EndpointAddr,
    ) -> Result<iroh::endpoint::Connection> {
        let peer_id = target.id.to_string();
        let session = {
            let state = self.trust.read().await;
            if state.status(&peer_id) != TrustStatus::Paired {
                bail!("untrusted device")
            }
            state
                .sessions
                .get(&peer_id)
                .cloned()
                .ok_or_else(|| anyhow!("untrusted device"))?
        };
        let connection = tokio::time::timeout(
            TRANSFER_CONNECT_TIMEOUT,
            self.endpoint.connect(target, alpn::TRANSFER),
        )
        .await
        .map_err(|_| FailureCode::Timeout.error("transfer connection timed out"))?
        .map_err(|error| FailureCode::Network.error(error))?;
        {
            let state = self.trust.read().await;
            if !state.is_current(&peer_id, &session) || !session.register(&connection) {
                connection.close(0u32.into(), b"pairing changed");
                bail!("pairing changed")
            }
        }
        Ok(connection)
    }

    pub async fn send_file(&self, peer_id: String, path: String, kind: String) -> Result<()> {
        let _run = self.start()?;
        let target = EndpointId::from_str(&peer_id).context("invalid device ID")?;
        self.send_file_cancellable_to(iroh::EndpointAddr::new(target), path, kind)
            .await
    }

    pub(super) async fn send_file_cancellable_to(
        &self,
        target: iroh::EndpointAddr,
        path: String,
        kind: String,
    ) -> Result<()> {
        let cancel = self.transfer.lock().unwrap().cancel.subscribe();
        let result = tokio::select! {
            biased;
            result = self.send_file_to(target, path, kind) => result,
            _ = wait_for_cancellation(cancel) => Err(FailureCode::Cancelled.error("transfer cancelled")),
        };
        self.classify_outgoing_result(result)
    }

    fn classify_outgoing_result(&self, result: Result<()>) -> Result<()> {
        let Err(error) = result else { return Ok(()) };
        let code = FailureCode::of(&error);
        if matches!(code, Some(FailureCode::SaveFailed | FailureCode::Declined)) {
            return Err(error);
        }
        if self.receipt_possible.load(Ordering::Acquire) {
            return Err(FailureCode::ResultUnknown.error("receiver may have saved the transfer"));
        }
        if *self.transfer.lock().unwrap().cancel.borrow() {
            return Err(FailureCode::Cancelled.error("transfer cancelled"));
        }
        if self.node_is_closing()
            && matches!(
                code,
                None | Some(FailureCode::Network | FailureCode::Timeout)
            )
        {
            return Err(FailureCode::NodeClosed.error("endpoint closed"));
        }
        Err(error)
    }

    pub(super) async fn send_file_to(
        &self,
        target: iroh::EndpointAddr,
        path: String,
        kind: String,
    ) -> Result<()> {
        let kind = ContentKind::parse(&kind)
            .filter(|kind| *kind != ContentKind::Batch)
            .ok_or_else(|| anyhow!("invalid content type"))?;
        let path = Path::new(&path);
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or_else(|| anyhow!("invalid filename"))?
            .to_owned();
        if !valid_file_name(&name) {
            bail!("invalid filename")
        }
        let mut file = tokio::fs::File::open(path)
            .await
            .map_err(|error| FailureCode::SourceChanged.io(error, "cannot open source"))?;
        let size = file
            .metadata()
            .await
            .map_err(|error| FailureCode::SourceChanged.io(error, "cannot read source metadata"))?
            .len();
        if kind == ContentKind::TypedText && size > 1024 * 1024 {
            bail!("text is too large")
        }
        *self.progress.lock().unwrap() = (0, size);
        let conn = self.connect_transfer(target).await?;
        set_transfer_connection(&self.transfer, &conn, true)?;
        let (mut send, mut recv) = tokio::time::timeout(TRANSFER_STALL_TIMEOUT, conn.open_bi())
            .await
            .map_err(|_| FailureCode::Timeout.error("transfer stream timed out"))?
            .map_err(|error| FailureCode::Network.error(error))?;
        let header = serde_json::to_vec(&RequestHeader {
            name,
            size,
            kind: kind.wire_name().into(),
            files: vec![],
        })?;
        if header.len() > MAX_HEADER {
            bail!("filename too long")
        }
        tokio::time::timeout(TRANSFER_STALL_TIMEOUT, async {
            send.write_u32(header.len() as u32).await?;
            send.write_all(&header).await.map_err(anyhow::Error::from)
        })
        .await
        .map_err(|_| FailureCode::Timeout.error("transfer offer send timed out"))?
        .map_err(|error| FailureCode::Network.error(error))?;
        if tokio::time::timeout(TRANSFER_OFFER_TIMEOUT, recv.read_u8())
            .await
            .map_err(|_| FailureCode::Timeout.error("transfer offer timed out"))?
            .map_err(|error| FailureCode::Network.error(error))?
            != 1
        {
            check_response_end(&mut recv).await?;
            return Err(FailureCode::Declined.error("transfer declined"));
        }
        let write = async {
            let mut buf = vec![0u8; 64 * 1024];
            send_file_contents_and_checksum(
                &mut send,
                &mut file,
                size,
                &mut buf,
                Some(&self.receipt_possible),
                &self.activity.sent_bytes,
            )
            .await?;
            send.finish()
                .map_err(|error| FailureCode::Network.error(error))?;
            Ok::<(), anyhow::Error>(())
        };
        with_path_monitor(
            async {
                tokio::try_join!(
                    write,
                    read_receipt_progress(&mut recv, &self.progress, size)
                )
            },
            publish_transfer_path(&conn),
        )
        .await?;
        *self.progress.lock().unwrap() = (size, size);
        Ok(())
    }

    pub async fn send_files(&self, peer_id: String, paths: Vec<String>) -> Result<()> {
        let _run = self.start()?;
        let target = EndpointId::from_str(&peer_id).context("invalid device ID")?;
        self.send_files_cancellable_to(iroh::EndpointAddr::new(target), paths)
            .await
    }

    pub(super) async fn send_files_cancellable_to(
        &self,
        target: iroh::EndpointAddr,
        paths: Vec<String>,
    ) -> Result<()> {
        let cancel = self.transfer.lock().unwrap().cancel.subscribe();
        let result = tokio::select! {
            biased;
            result = self.send_files_to(target, paths) => result,
            _ = wait_for_cancellation(cancel) => Err(FailureCode::Cancelled.error("transfer cancelled")),
        };
        self.classify_outgoing_result(result)
    }

    pub(super) async fn send_files_to(
        &self,
        target: iroh::EndpointAddr,
        paths: Vec<String>,
    ) -> Result<()> {
        if paths.len() < 2 || paths.len() > 100 {
            bail!("invalid file count")
        }
        let mut files = Vec::new();
        let mut total = 0u64;
        for path in &paths {
            let path = Path::new(path);
            let name = path
                .file_name()
                .and_then(|name| name.to_str())
                .ok_or_else(|| anyhow!("invalid filename"))?
                .to_owned();
            if !valid_file_name(&name) {
                bail!("invalid filename")
            }
            let size = tokio::fs::metadata(path)
                .await
                .map_err(|error| {
                    FailureCode::SourceChanged.io(error, "cannot read source metadata")
                })?
                .len();
            total = total
                .checked_add(size)
                .ok_or_else(|| anyhow!("file size overflow"))?;
            files.push(TransferFileHeader { name, size });
        }
        *self.progress.lock().unwrap() = (0, total);
        let conn = self.connect_transfer(target).await?;
        set_transfer_connection(&self.transfer, &conn, true)?;
        let (mut send, mut recv) = tokio::time::timeout(TRANSFER_STALL_TIMEOUT, conn.open_bi())
            .await
            .map_err(|_| FailureCode::Timeout.error("transfer stream timed out"))?
            .map_err(|error| FailureCode::Network.error(error))?;
        let header = serde_json::to_vec(&RequestHeader {
            name: String::new(),
            size: total,
            kind: ContentKind::Batch.wire_name().into(),
            files: files.clone(),
        })?;
        if header.len() > MAX_HEADER {
            bail!("filenames too long")
        }
        tokio::time::timeout(TRANSFER_STALL_TIMEOUT, async {
            send.write_u32(header.len() as u32).await?;
            send.write_all(&header).await.map_err(anyhow::Error::from)
        })
        .await
        .map_err(|_| FailureCode::Timeout.error("transfer offer send timed out"))?
        .map_err(|error| FailureCode::Network.error(error))?;
        if tokio::time::timeout(TRANSFER_OFFER_TIMEOUT, recv.read_u8())
            .await
            .map_err(|_| FailureCode::Timeout.error("transfer offer timed out"))?
            .map_err(|error| FailureCode::Network.error(error))?
            != 1
        {
            check_response_end(&mut recv).await?;
            return Err(FailureCode::Declined.error("transfer declined"));
        }
        let write = async {
            let mut buf = vec![0u8; 64 * 1024];
            let count = files.len();
            for (index, (path, metadata)) in paths.iter().zip(files).enumerate() {
                let mut file = tokio::fs::File::open(path)
                    .await
                    .map_err(|error| FailureCode::SourceChanged.io(error, "cannot open source"))?;
                send_file_contents_and_checksum(
                    &mut send,
                    &mut file,
                    metadata.size,
                    &mut buf,
                    (index + 1 == count).then_some(&self.receipt_possible),
                    &self.activity.sent_bytes,
                )
                .await?;
            }
            send.finish()
                .map_err(|error| FailureCode::Network.error(error))?;
            Ok::<(), anyhow::Error>(())
        };
        with_path_monitor(
            async {
                tokio::try_join!(
                    write,
                    read_receipt_progress(&mut recv, &self.progress, total)
                )
            },
            publish_transfer_path(&conn),
        )
        .await?;
        *self.progress.lock().unwrap() = (total, total);
        Ok(())
    }
}
