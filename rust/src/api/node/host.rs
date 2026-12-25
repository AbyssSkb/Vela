//! The UI owns a subscription, not the listener or delivery worker. Closing a
//! subscription interrupts blocking bridge calls without closing either lane.
use super::VelaNode;
use crate::failure_code::FailureCode;
use anyhow::Result;
use flutter_rust_bridge::frb;
use std::future::Future;
use tokio::sync::watch;

#[derive(Clone, Copy, PartialEq)]
enum State {
    Attached,
    Paused,
    Retired,
}

#[derive(Clone)]
pub(super) struct Client {
    state: watch::Sender<State>,
    pub(super) restored: bool,
}

impl Client {
    pub(super) fn new(restored: bool) -> Self {
        Self {
            state: watch::channel(State::Attached).0,
            restored,
        }
    }

    pub(super) fn retired(&self) -> bool {
        *self.state.borrow() == State::Retired
    }

    pub(super) async fn observe<T>(&self, job: impl Future<Output = Result<T>>) -> Result<T> {
        let mut state = self.state.subscribe();
        let interrupted = || FailureCode::NodeClosed.error("UI detached");
        if *state.borrow() != State::Attached {
            return Err(interrupted());
        }
        tokio::select! {
            biased;
            _ = state.changed() => Err(interrupted()),
            result = job => result,
        }
    }
}

impl VelaNode {
    /// First stop new bridge waits. Dart drains any offer already returned by a
    /// concurrent next_request before deciding whether it is safe to hand off.
    #[frb(sync)]
    pub fn pause_observers(&self, paused: bool) {
        let value = if paused {
            State::Paused
        } else {
            State::Attached
        };
        self.client.state.send_if_modified(|state| {
            if *state == value || *state == State::Retired {
                return false;
            }
            *state = value;
            true
        });
    }

    pub async fn park_receiver(&self) -> Result<()> {
        #[cfg(target_os = "android")]
        {
            crate::android::RECEIVER.park(self).await
        }
        #[cfg(not(target_os = "android"))]
        {
            anyhow::bail!("no native receiving service on this platform")
        }
    }
}

#[cfg(any(target_os = "android", test))]
pub(crate) mod service {
    use super::super::relay::RelayPower;
    use super::{Client, State, VelaNode};
    use anyhow::{ensure, Result};
    use iroh::EndpointId;
    use std::sync::{Arc, Mutex};
    use tokio::{runtime::Handle, sync::watch, task::JoinHandle};

    #[derive(Clone, Copy)]
    struct Policy {
        sleeping: bool,
        network: u64,
    }

    struct Parked {
        runtime: Handle,
        node: VelaNode,
        policy: watch::Sender<Policy>,
        worker: JoinHandle<()>,
    }

    impl Parked {
        async fn reclaim(self) -> VelaNode {
            drop(self.policy);
            // Join any relay transition before a new owner applies its policy.
            let _ = self.worker.await;
            self.node
        }
    }

    struct Slot {
        parked: Option<Parked>,
        closing: Option<JoinHandle<()>>,
    }

    pub(crate) struct Receiver {
        slot: Mutex<Slot>,
        wake: Arc<dyn Fn() + Send + Sync>,
    }

    impl Receiver {
        pub(crate) fn new(wake: impl Fn() + Send + Sync + 'static) -> Self {
            Self {
                slot: Mutex::new(Slot {
                    parked: None,
                    closing: None,
                }),
                wake: Arc::new(wake),
            }
        }

        pub(crate) async fn park(&self, source: &VelaNode) -> Result<()> {
            ensure!(
                source.delivery.get().is_some() && source.trust.read().await.initialized,
                "receiver is not initialized"
            );
            ensure!(
                *source.client.state.borrow() == State::Paused,
                "observers still attached"
            );
            source.presence.set_monitoring(false).await?;
            let mut slot = self.slot.lock().unwrap();
            ensure!(
                slot.parked.is_none() && !source.endpoint.is_closed(),
                "receiver unavailable"
            );
            ensure!(
                source.client.state.send_if_modified(|state| {
                    if *state != State::Paused {
                        return false;
                    }
                    *state = State::Retired;
                    true
                }),
                "detach observers before parking"
            );
            let node = VelaNode {
                client: Client::new(true),
                ..source.clone()
            };
            let (policy, updates) = watch::channel(Policy {
                sleeping: node.power.sleeping(),
                network: 0,
            });
            let worker = tokio::spawn(run(node.clone(), updates, self.wake.clone()));
            slot.parked = Some(Parked {
                runtime: Handle::current(),
                node,
                policy,
                worker,
            });
            Ok(())
        }

        /// JNI callbacks run on Android's main thread. Never block it on I/O.
        pub(crate) fn update(&self, sleeping: bool, network_changed: bool) {
            if let Some(parked) = &self.slot.lock().unwrap().parked {
                parked.policy.send_if_modified(|state| {
                    let changed = state.sleeping != sleeping;
                    state.sleeping = sleeping;
                    if network_changed {
                        state.network = state.network.wrapping_add(1);
                    }
                    changed || network_changed
                });
            }
        }

        pub(crate) fn stop(&self) {
            let mut slot = self.slot.lock().unwrap();
            if let Some(parked) = slot.parked.take() {
                let runtime = parked.runtime.clone();
                slot.closing =
                    Some(runtime.spawn(async move { parked.reclaim().await.close().await }));
            }
        }

        pub(in crate::api::node) async fn take(
            &self,
            id: EndpointId,
            power: &RelayPower,
        ) -> Result<Option<VelaNode>> {
            let (closing, parked) = {
                let mut slot = self.slot.lock().unwrap();
                (slot.closing.take(), slot.parked.take())
            };
            if let Some(closing) = closing {
                closing.await?;
            }
            let Some(parked) = parked else {
                return Ok(None);
            };
            let node = parked.reclaim().await;
            if !node.endpoint.is_closed()
                && node.endpoint.id() == id
                && node.power.matches(power).await
            {
                return Ok(Some(node));
            }
            // Never attach a new identity or a different relay policy to a
            // previous client's trusted sessions or private snapshots.
            node.close().await;
            Ok(None)
        }
    }

    async fn wait_for_offer(node: &VelaNode) {
        loop {
            let changed = node.offer_arrived.notified();
            // Cover both offers queued before handoff and those arriving after.
            if !node.incoming_requests.lock().await.is_empty() {
                return;
            }
            changed.await;
        }
    }

    async fn run(
        node: VelaNode,
        mut updates: watch::Receiver<Policy>,
        wake: Arc<dyn Fn() + Send + Sync>,
    ) {
        let mut previous = Policy {
            sleeping: node.power.sleeping(),
            network: 0,
        };
        let mut requested = false;
        loop {
            tokio::select! {
                _ = node.endpoint.closed() => break,
                _ = wait_for_offer(&node), if !requested => {
                    requested = true;
                    wake();
                }
                change = updates.changed() => {
                    if change.is_err() { break; }
                    let next = *updates.borrow_and_update();
                    let resumed = previous.sleeping && !next.sleeping;
                    if next.sleeping != previous.sleeping { node.set_runtime_activity(true, next.sleeping).await; }
                    if next.network != previous.network && !resumed { node.network_change(false).await; }
                    previous = next;
                }
            }
        }
    }
}
