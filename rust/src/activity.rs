use crate::proof_clock::ProofInstant as Instant;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::Mutex;
use std::time::Duration;

/// One node lifetime. No paths, peer identifiers, payloads or periodic sampling.
pub(crate) struct Activity {
    started: Instant,
    background: Mutex<(Duration, Option<Instant>)>,
    pub(crate) probes_sent: AtomicU64,
    pub(crate) probes_received: AtomicU64,
    pub(crate) responses_sent: AtomicU64,
    pub(crate) relay_reconnects: AtomicU64,
    pub(crate) rebinds: AtomicU64,
    pub(crate) received: AtomicU64,
    pub(crate) receive_failures: AtomicU64,
    pub(crate) sent_bytes: AtomicU64,
    pub(crate) received_bytes: AtomicU64,
}

impl Default for Activity {
    fn default() -> Self {
        Self {
            started: Instant::now(),
            background: Mutex::default(),
            probes_sent: AtomicU64::default(),
            probes_received: AtomicU64::default(),
            responses_sent: AtomicU64::default(),
            relay_reconnects: AtomicU64::default(),
            rebinds: AtomicU64::default(),
            received: AtomicU64::default(),
            receive_failures: AtomicU64::default(),
            sent_bytes: AtomicU64::default(),
            received_bytes: AtomicU64::default(),
        }
    }
}

impl Activity {
    pub(crate) fn set_background(&self, background: bool) {
        let mut state = self.background.lock().unwrap();
        if background {
            state.1.get_or_insert_with(Instant::now);
        } else if let Some(started) = state.1.take() {
            state.0 = state.0.saturating_add(started.elapsed());
        }
    }

    pub(crate) fn receiving(&self) -> ReceiveResult<'_> {
        ReceiveResult {
            activity: self,
            saved: false,
        }
    }

    pub(crate) fn snapshot(&self) -> HashMap<String, u64> {
        let (elapsed, since) = *self.background.lock().unwrap();
        let background =
            elapsed.saturating_add(since.map_or(Duration::ZERO, |start| start.elapsed()));
        HashMap::from([
            ("uptimeMs".into(), self.started.elapsed().as_millis() as u64),
            ("backgroundMs".into(), background.as_millis() as u64),
            ("probesSent".into(), self.probes_sent.load(Relaxed)),
            ("probesReceived".into(), self.probes_received.load(Relaxed)),
            ("responsesSent".into(), self.responses_sent.load(Relaxed)),
            (
                "relayReconnects".into(),
                self.relay_reconnects.load(Relaxed),
            ),
            ("rebinds".into(), self.rebinds.load(Relaxed)),
            ("received".into(), self.received.load(Relaxed)),
            (
                "receiveFailures".into(),
                self.receive_failures.load(Relaxed),
            ),
            ("sentBytes".into(), self.sent_bytes.load(Relaxed)),
            ("receivedBytes".into(), self.received_bytes.load(Relaxed)),
        ])
    }
}

// Count all approved receives, including failures opening the destination.
// A lost acknowledgement must not turn a completed local save into a failure.
pub(crate) struct ReceiveResult<'a> {
    activity: &'a Activity,
    pub(crate) saved: bool,
}

impl Drop for ReceiveResult<'_> {
    fn drop(&mut self) {
        let counter = if self.saved {
            &self.activity.received
        } else {
            &self.activity.receive_failures
        };
        counter.fetch_add(1, Relaxed);
    }
}
