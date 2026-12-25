use super::transfer::report_receipt_progress;
use super::transfer::TRANSFER_STALL_TIMEOUT;
use crate::failure_code::FailureCode;
use anyhow::{bail, Result};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};

pub(super) async fn send_file_contents_and_checksum(
    send: &mut iroh::endpoint::SendStream,
    file: &mut tokio::fs::File,
    range: std::ops::Range<u64>,
    buf: &mut [u8],
    job: &super::TransferJob,
    last: bool,
    expected: Option<&[u8; 32]>,
) -> Result<()> {
    let mut remaining = range.end - range.start;
    let mut hash = (range.start == 0).then(Sha256::new);
    if range.start > 0 && remaining > 0 {
        file.seek(std::io::SeekFrom::Start(range.start))
            .await
            .map_err(|error| FailureCode::SourceChanged.io(error, "cannot seek in snapshot"))?;
    }
    while remaining > 0 {
        let cap = remaining.min(buf.len() as u64) as usize;
        let n = file
            .read(&mut buf[..cap])
            .await
            .map_err(|error| FailureCode::SourceChanged.io(error, "cannot read source"))?;
        if n == 0 {
            return Err(FailureCode::SourceChanged.error("file changed while sending"));
        }
        // Rechecking a large local prefix can outlast the transport timeout.
        // Preserve the in-flight write as long as the peer is making progress.
        let write = send.write_all(&buf[..n]);
        tokio::pin!(write);
        let mut previous = job.progress.lock().unwrap().0;
        loop {
            match tokio::time::timeout(TRANSFER_STALL_TIMEOUT, &mut write).await {
                Ok(result) => break result.map_err(|error| FailureCode::Network.error(error))?,
                Err(_) => {
                    let done = job.progress.lock().unwrap().0;
                    if done <= previous {
                        return Err(FailureCode::Timeout.error("file send stalled"));
                    }
                    previous = done;
                }
            }
        }
        job.activity
            .sent_bytes
            .fetch_add(n as u64, Ordering::Relaxed);
        if let Some(hash) = &mut hash {
            hash.update(&buf[..n]);
        }
        remaining -= n as u64;
    }
    if file
        .metadata()
        .await
        .map_err(|error| FailureCode::SourceChanged.io(error, "cannot read source metadata"))?
        .len()
        != range.end
    {
        return Err(FailureCode::SourceChanged.error("file changed while sending"));
    }
    let digest: [u8; 32] = if let Some(hash) = hash {
        let digest = hash.finalize().into();
        if expected.is_some_and(|value| *value != digest) {
            return Err(FailureCode::SourceChanged.error("local snapshot changed"));
        }
        digest
    } else {
        // Only durable snapshots can be resumed. The receiver verifies the
        // persisted prefix and new tail against this original full digest.
        *expected.ok_or_else(|| FailureCode::SourceChanged.error("missing snapshot checksum"))?
    };
    // The receiver may commit as soon as it obtains the last checksum, even
    // if the write or connection closes before the sender learns the result.
    if last {
        job.receipt_possible.store(true, Ordering::Release);
    }
    tokio::time::timeout(TRANSFER_STALL_TIMEOUT, send.write_all(&digest))
        .await
        .map_err(|_| FailureCode::Timeout.error("checksum send stalled"))?
        .map_err(|error| FailureCode::Network.error(error))?;
    Ok(())
}

pub(super) async fn receive_file_contents_and_checksum(
    recv: &mut iroh::endpoint::RecvStream,
    send: &mut iroh::endpoint::SendStream,
    file: &mut tokio::fs::File,
    range: std::ops::Range<u64>,
    buf: &mut [u8],
    job: &super::TransferJob,
    last_report: &mut (u64, tokio::time::Instant),
) -> Result<[u8; 32]> {
    let mut position = 0;
    let mut hash = Sha256::new();
    while position < range.end {
        let n = if position < range.start {
            let cap = (range.start - position).min(buf.len() as u64) as usize;
            let n = file
                .read(&mut buf[..cap])
                .await
                .map_err(|error| FailureCode::SaveFailed.io(error, "cannot read partial file"))?;
            if n == 0 {
                return Err(FailureCode::SourceChanged.error("truncated partial file"));
            }
            n
        } else {
            let cap = (range.end - position).min(buf.len() as u64) as usize;
            let n = tokio::time::timeout(TRANSFER_STALL_TIMEOUT, recv.read(&mut buf[..cap]))
                .await
                .map_err(|_| FailureCode::Timeout.error("file receive stalled"))?
                .map_err(|error| FailureCode::Network.error(error))?
                .ok_or_else(|| FailureCode::Network.error("transfer interrupted"))?;
            job.activity
                .received_bytes
                .fetch_add(n as u64, Ordering::Relaxed);
            file.write_all(&buf[..n])
                .await
                .map_err(|error| FailureCode::SaveFailed.io(error, "cannot write destination"))?;
            n
        };
        hash.update(&buf[..n]);
        position += n as u64;
        let done = {
            let mut progress = job.progress.lock().unwrap();
            progress.0 += n as u64;
            progress.0
        };
        report_receipt_progress(send, done, last_report).await?;
    }
    let mut expected = [0u8; 32];
    tokio::time::timeout(TRANSFER_STALL_TIMEOUT, recv.read_exact(&mut expected))
        .await
        .map_err(|_| FailureCode::Timeout.error("checksum receive stalled"))?
        .map_err(|error| FailureCode::Network.error(error))?;
    if hash.finalize().as_slice() != expected {
        if range.start != 0 {
            return Err(FailureCode::SourceChanged.error("invalid partial file"));
        }
        bail!("file checksum mismatch")
    }
    file.flush()
        .await
        .map_err(|error| FailureCode::SaveFailed.io(error, "cannot flush destination"))?;
    Ok(expected)
}

pub(super) async fn create_unique_destination(
    directory: &Path,
    name: &str,
) -> Result<(PathBuf, tokio::fs::File)> {
    for index in 0..10_000 {
        let path = directory.join(crate::partial::candidate(name, index));
        match tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .await
        {
            Ok(file) => return Ok((path, file)),
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => {
                return Err(FailureCode::SaveFailed.io(error, "cannot create destination"));
            }
        }
    }
    Err(FailureCode::SaveFailed
        .error("cannot create destination: too many files with the same name"))
}
