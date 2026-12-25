use super::transfer::report_receipt_progress;
use super::transfer::TRANSFER_STALL_TIMEOUT;
use crate::failure_code::FailureCode;
use anyhow::{bail, Result};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

pub(super) async fn send_file_contents_and_checksum(
    send: &mut iroh::endpoint::SendStream,
    file: &mut tokio::fs::File,
    size: u64,
    buf: &mut [u8],
    receipt_possible: Option<&AtomicBool>,
    sent_bytes: &std::sync::atomic::AtomicU64,
    expected: Option<&[u8; 32]>,
) -> Result<()> {
    let mut remaining = size;
    let mut hash = Sha256::new();
    while remaining > 0 {
        let cap = remaining.min(buf.len() as u64) as usize;
        let n = file
            .read(&mut buf[..cap])
            .await
            .map_err(|error| FailureCode::SourceChanged.io(error, "cannot read source"))?;
        if n == 0 {
            return Err(FailureCode::SourceChanged.error("file changed while sending"));
        }
        tokio::time::timeout(TRANSFER_STALL_TIMEOUT, send.write_all(&buf[..n]))
            .await
            .map_err(|_| FailureCode::Timeout.error("file send stalled"))?
            .map_err(|error| FailureCode::Network.error(error))?;
        sent_bytes.fetch_add(n as u64, Ordering::Relaxed);
        hash.update(&buf[..n]);
        remaining -= n as u64;
    }
    if file
        .metadata()
        .await
        .map_err(|error| FailureCode::SourceChanged.io(error, "cannot read source metadata"))?
        .len()
        != size
    {
        return Err(FailureCode::SourceChanged.error("file changed while sending"));
    }
    let digest: [u8; 32] = hash.finalize().into();
    if expected.is_some_and(|value| *value != digest) {
        return Err(FailureCode::SourceChanged.error("local snapshot changed"));
    }
    // The receiver may commit as soon as it obtains the last checksum, even
    // if the write or connection closes before the sender learns the result.
    if let Some(receipt_possible) = receipt_possible {
        receipt_possible.store(true, Ordering::Release);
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
    size: u64,
    buf: &mut [u8],
    job: &super::TransferJob,
    last_report: &mut (u64, tokio::time::Instant),
) -> Result<[u8; 32]> {
    let mut remaining = size;
    let mut hash = Sha256::new();
    while remaining > 0 {
        let cap = remaining.min(buf.len() as u64) as usize;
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
        hash.update(&buf[..n]);
        remaining -= n as u64;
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
    let original = Path::new(name);
    let stem = original
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(name);
    let extension = original.extension().and_then(|s| s.to_str());
    for index in 0..10_000 {
        let candidate = if index == 0 {
            name.to_owned()
        } else {
            match extension {
                Some(ext) => format!("{stem} ({index}).{ext}"),
                None => format!("{stem} ({index})"),
            }
        };
        let path = directory.join(candidate);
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
