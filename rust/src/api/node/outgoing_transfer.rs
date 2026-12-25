use super::delivery::Queue;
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
use crate::outbox_store::Record;
use crate::protocol::{
    alpn, delivery, DeliveryHeader, RequestHeader, TransferFileHeader, MAX_HEADER,
};
use crate::trust::TrustStatus;
use anyhow::{anyhow, bail, ensure, Context, Result};
use iroh::{EndpointAddr, EndpointId};
use std::future::Future;
use std::path::Path;
use std::str::FromStr;
use std::sync::atomic::Ordering;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

impl TransferJob {
    async fn connect_transfer(
        &self,
        target: EndpointAddr,
        queued: bool,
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
                .context("untrusted device")?
        };
        let deadline = if queued {
            std::time::Duration::from_secs(8)
        } else {
            TRANSFER_CONNECT_TIMEOUT
        };
        let connection =
            tokio::time::timeout(deadline, self.endpoint.connect(target, alpn::TRANSFER))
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
        self.send_file_cancellable_to(EndpointAddr::new(target), path, kind)
            .await
    }

    pub async fn send_files(&self, peer_id: String, paths: Vec<String>) -> Result<()> {
        let _run = self.start()?;
        let target = EndpointId::from_str(&peer_id).context("invalid device ID")?;
        self.send_files_cancellable_to(EndpointAddr::new(target), paths)
            .await
    }

    pub(super) async fn send_file_cancellable_to(
        &self,
        target: EndpointAddr,
        path: String,
        kind: String,
    ) -> Result<()> {
        self.cancellable(self.send_file_to(target, path, kind))
            .await
    }

    pub(super) async fn send_files_cancellable_to(
        &self,
        target: EndpointAddr,
        paths: Vec<String>,
    ) -> Result<()> {
        self.cancellable(self.send_files_to(target, paths)).await
    }

    async fn cancellable(&self, work: impl Future<Output = Result<()>>) -> Result<()> {
        let cancel = self.transfer.lock().unwrap().cancel.subscribe();
        let result = tokio::select! {
            biased;
            result = work => result,
            _ = wait_for_cancellation(cancel) => Err(FailureCode::Cancelled.error("transfer cancelled")),
        };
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
        target: EndpointAddr,
        path: String,
        kind: String,
    ) -> Result<()> {
        let kind = ContentKind::parse(&kind)
            .filter(|kind| *kind != ContentKind::Batch)
            .context("invalid content type")?;
        let name = source_name(Path::new(&path))?;
        let file = open_source(Path::new(&path)).await?;
        let size = file
            .metadata()
            .await
            .map_err(|error| FailureCode::SourceChanged.io(error, "cannot read source metadata"))?
            .len();
        ensure!(
            kind != ContentKind::TypedText || size <= 1024 * 1024,
            "text is too large"
        );
        let offer = DeliveryHeader {
            header: RequestHeader {
                name,
                size,
                kind: kind.wire_name().into(),
                files: vec![],
            },
            delivery: None,
        };
        self.transmit(target, &offer, &[path], Some(file), None)
            .await
    }

    pub(super) async fn send_files_to(
        &self,
        target: EndpointAddr,
        paths: Vec<String>,
    ) -> Result<()> {
        ensure!((2..=100).contains(&paths.len()), "invalid file count");
        let mut files = Vec::with_capacity(paths.len());
        let mut total = 0u64;
        for path in &paths {
            let name = source_name(Path::new(path))?;
            let size = tokio::fs::metadata(path)
                .await
                .map_err(|error| {
                    FailureCode::SourceChanged.io(error, "cannot read source metadata")
                })?
                .len();
            total = total.checked_add(size).context("file size overflow")?;
            files.push(TransferFileHeader { name, size });
        }
        let offer = DeliveryHeader {
            header: RequestHeader {
                name: String::new(),
                size: total,
                kind: ContentKind::Batch.wire_name().into(),
                files,
            },
            delivery: None,
        };
        self.transmit(target, &offer, &paths, None, None).await
    }

    pub(super) async fn send_record(&self, queue: &Queue, record: &Record) -> Result<()> {
        let target = EndpointAddr::new(record.peer.parse()?);
        let paths = queue.store.paths(record);
        self.cancellable(self.transmit(target, &record.offer, &paths, None, Some((queue, record))))
            .await
    }

    async fn transmit(
        &self,
        target: EndpointAddr,
        offer: &DeliveryHeader,
        paths: &[impl AsRef<Path> + Sync],
        mut open: Option<tokio::fs::File>,
        durable: Option<(&Queue, &Record)>,
    ) -> Result<()> {
        let total = offer.header.size;
        *self.progress.lock().unwrap() = (0, total);
        let header = serde_json::to_vec(offer)?;
        ensure!(header.len() <= MAX_HEADER, "filenames too long");
        let conn = self.connect_transfer(target, durable.is_some()).await?;
        set_transfer_connection(&self.transfer, &conn, true)?;
        let (mut send, mut recv) = tokio::time::timeout(TRANSFER_STALL_TIMEOUT, conn.open_bi())
            .await
            .map_err(|_| FailureCode::Timeout.error("transfer stream timed out"))?
            .map_err(|error| FailureCode::Network.error(error))?;
        tokio::time::timeout(TRANSFER_STALL_TIMEOUT, async {
            send.write_u32(header.len() as u32).await?;
            send.write_all(&header).await.map_err(anyhow::Error::from)
        })
        .await
        .map_err(|_| FailureCode::Timeout.error("transfer offer send timed out"))?
        .map_err(|error| FailureCode::Network.error(error))?;
        let response = tokio::time::timeout(TRANSFER_OFFER_TIMEOUT, recv.read_u8())
            .await
            .map_err(|_| FailureCode::Timeout.error("transfer offer timed out"))?
            .map_err(|error| FailureCode::Network.error(error))?;
        let mut offset = match (response, durable) {
            (delivery::LEGACY, None) => 0,
            (delivery::LEGACY, Some((queue, record))) => {
                if offer.delivery.as_ref().is_some_and(|tag| tag.known) {
                    return Err(
                        FailureCode::ResultUnknown.error("receiver no longer supports receipts")
                    );
                }
                queue.before_payload(record, true).await?;
                0
            }
            (delivery::ACCEPT, Some((queue, record))) => {
                let offset = tokio::time::timeout(TRANSFER_STALL_TIMEOUT, recv.read_u64())
                    .await
                    .map_err(|_| FailureCode::Timeout.error("receive offset timed out"))?
                    .map_err(|error| FailureCode::Network.error(error))?;
                ensure!(
                    offset == 0
                        || (offset <= total
                            && offer
                                .delivery
                                .as_ref()
                                .is_some_and(|tag| tag.resume && tag.known)),
                    "invalid receive offset"
                );
                queue.before_payload(record, false).await?;
                offset
            }
            (reply, _) => {
                check_response_end(&mut recv).await?;
                return match reply {
                    delivery::SAVED if durable.is_some() => {
                        *self.progress.lock().unwrap() = (total, total);
                        Ok(())
                    }
                    delivery::DECLINED => Err(FailureCode::Declined.error("transfer declined")),
                    delivery::BUSY if durable.is_some() => {
                        Err(FailureCode::Network.error("receiver busy"))
                    }
                    delivery::UNKNOWN if durable.is_some() => {
                        Err(FailureCode::ResultUnknown.error("no durable receipt"))
                    }
                    delivery::FAILED | delivery::CONFLICT if durable.is_some() => {
                        Err(FailureCode::SaveFailed.error("receiver rejected this delivery"))
                    }
                    _ => Err(anyhow!("invalid offer response")),
                };
            }
        };
        let write = async {
            let mut buf = vec![0u8; 64 * 1024];
            for (index, path) in paths.iter().enumerate() {
                let mut file = match open.take() {
                    Some(file) => file,
                    None => open_source(path.as_ref()).await?,
                };
                let size = offer
                    .header
                    .files
                    .get(index)
                    .map_or(total, |file| file.size);
                let skip = offset.min(size);
                offset -= skip;
                send_file_contents_and_checksum(
                    &mut send,
                    &mut file,
                    skip..size,
                    &mut buf,
                    self,
                    index + 1 == paths.len(),
                    durable.map(|(_, record)| &record.digests[index]),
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
                    read_receipt_progress(
                        &mut recv,
                        &self.progress,
                        total,
                        durable.map(|(queue, _)| &queue.revision)
                    )
                )
            },
            publish_transfer_path(&conn),
        )
        .await?;
        *self.progress.lock().unwrap() = (total, total);
        Ok(())
    }
}

fn source_name(path: &Path) -> Result<String> {
    path.file_name()
        .and_then(|n| n.to_str())
        .filter(|n| valid_file_name(n))
        .map(str::to_owned)
        .context("invalid filename")
}

async fn open_source(path: &Path) -> Result<tokio::fs::File> {
    tokio::fs::File::open(path)
        .await
        .map_err(|error| FailureCode::SourceChanged.io(error, "cannot open source"))
}
