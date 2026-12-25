//! mDNS supplies short-lived dialing hints, never identities or proof of presence.
use super::{delivery, VelaNode};
use crate::trust::{SharedTrust, TrustState, TrustStatus};
use iroh::{
    address_lookup::{AddressLookup, EndpointData, EndpointInfo, Error, Item},
    Endpoint, EndpointId, TransportAddr, Watcher,
};
use iroh_mdns_address_lookup::{DiscoveryEvent, MdnsAddressLookup};
use n0_future::{boxed::BoxStream, stream, StreamExt};
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
    sync::{Arc, Mutex, OnceLock, Weak},
    time::Duration,
};
use tokio::{sync::watch, task::JoinHandle, time::Instant};

#[cfg(test)]
#[path = "lan_tests.rs"]
mod tests;

const WINDOW: Duration = Duration::from_secs(30);
const CACHE_TTL: Duration = Duration::from_secs(120);
const LOOKUP_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug)]
struct Table {
    generation: u64,
    until: Option<Instant>,
    entries: HashMap<EndpointId, (EndpointData, Instant)>,
}

impl Table {
    fn active(&self, now: Instant) -> bool {
        self.until.is_some_and(|end| now < end)
    }

    fn get(&self, id: EndpointId, now: Instant) -> Option<Item> {
        let (data, expiry) = self.entries.get(&id)?;
        (now < *expiry)
            .then(|| Item::new(EndpointInfo::from_parts(id, data.clone()), "vela-lan", None))
    }
}

// Register a passive lookup with iroh. Waiting briefly for an in-progress scan
// lets the very first dial succeed even if there is no DNS or relay route.
#[derive(Debug, Clone)]
struct Routes(watch::Sender<Table>);

impl AddressLookup for Routes {
    fn resolve(&self, id: EndpointId) -> Option<BoxStream<Result<Item, Error>>> {
        let mut changes = self.0.subscribe();
        let now = Instant::now();
        {
            let table = changes.borrow_and_update();
            if let Some(item) = table.get(id, now) {
                return Some(Box::pin(stream::once(Ok(item))));
            }
            if !table.active(now) {
                return None;
            }
        }
        let lookup = async move {
            let deadline = now + LOOKUP_TIMEOUT;
            loop {
                tokio::time::timeout_at(deadline, changes.changed())
                    .await
                    .ok()?
                    .ok()?;
                let table = changes.borrow_and_update();
                let now = Instant::now();
                if let Some(item) = table.get(id, now) {
                    return Some(Ok(item));
                }
                if !table.active(now) {
                    return None;
                }
            }
        };
        Some(Box::pin(
            stream::once_future(lookup).filter_map(|item| item),
        ))
    }
}

fn local_ips<'a>(addresses: impl Iterator<Item = &'a SocketAddr>) -> EndpointData {
    addresses
        .filter(|addr| {
            addr.port() != 0
                && match addr.ip() {
                    IpAddr::V4(ip) => ip.is_private() || ip.is_link_local(),
                    IpAddr::V6(ip) => ip.is_unique_local(),
                }
        })
        .take(8)
        .copied()
        .map(TransportAddr::Ip)
        .collect()
}

fn permitted(trust: &TrustState, id: &str) -> bool {
    trust.status(id) == TrustStatus::Paired || trust.pairing.contains(id)
}

struct Gate {
    enabled: bool,
    sleeping: bool,
    task: Option<JoinHandle<()>>,
}

pub(super) struct Discovery {
    endpoint: Endpoint,
    trust: SharedTrust,
    queue: Weak<OnceLock<Arc<delivery::Queue>>>,
    routes: Routes,
    gate: Mutex<Gate>,
}

impl Discovery {
    pub(super) fn new(
        endpoint: &Endpoint,
        trust: &SharedTrust,
        queue: &delivery::Slot,
    ) -> Arc<Self> {
        let routes = Routes(
            watch::channel(Table {
                generation: 0,
                until: None,
                entries: HashMap::new(),
            })
            .0,
        );
        if let Ok(services) = endpoint.address_lookup() {
            services.add(routes.clone());
        }
        Arc::new(Self {
            endpoint: endpoint.clone(),
            trust: trust.clone(),
            queue: Arc::downgrade(queue),
            routes,
            gate: Mutex::new(Gate {
                enabled: false,
                sleeping: false,
                task: None,
            }),
        })
    }

    fn invalidate(&self, gate: &mut Gate) {
        if let Some(task) = gate.task.take() {
            task.abort();
        }
        self.routes.0.send_modify(|table| {
            table.generation = table.generation.wrapping_add(1);
            table.until = None;
            table.entries.clear();
        });
    }

    pub(super) fn enable(self: &Arc<Self>, enabled: bool) {
        let mut gate = self.gate.lock().unwrap();
        if gate.enabled == enabled {
            return;
        }
        gate.enabled = enabled;
        if enabled {
            self.start(&mut gate, false);
        } else {
            self.invalidate(&mut gate);
        }
    }

    pub(super) fn sleep(&self, sleeping: bool) {
        let mut gate = self.gate.lock().unwrap();
        if sleeping && !gate.sleeping && gate.enabled {
            self.invalidate(&mut gate);
        }
        gate.sleeping = sleeping;
    }

    pub(super) fn network_changed(self: &Arc<Self>) {
        let mut gate = self.gate.lock().unwrap();
        if !gate.enabled {
            return;
        }
        self.invalidate(&mut gate);
        self.start(&mut gate, false);
    }

    pub(super) fn request(self: &Arc<Self>) {
        self.start(&mut self.gate.lock().unwrap(), false);
    }

    pub(super) fn pairing(self: &Arc<Self>) {
        // Newly scanned IDs were deliberately ignored by any earlier window.
        self.start(&mut self.gate.lock().unwrap(), true);
    }

    pub(super) fn retain(&self, trust: &TrustState) {
        self.routes.0.send_if_modified(|table| {
            let count = table.entries.len();
            table
                .entries
                .retain(|id, _| permitted(trust, &id.to_string()));
            count != table.entries.len()
        });
    }

    fn start(self: &Arc<Self>, gate: &mut Gate, restart: bool) {
        if !gate.enabled || gate.sleeping || self.endpoint.is_closed() {
            return;
        }
        let now = Instant::now();
        if !restart && self.routes.0.borrow().active(now + LOOKUP_TIMEOUT) {
            return;
        }
        if let Some(task) = gate.task.take() {
            task.abort();
        }
        let deadline = now + WINDOW;
        let mut generation = 0;
        self.routes.0.send_modify(|table| {
            table.generation = table.generation.wrapping_add(1);
            generation = table.generation;
            table.until = Some(deadline);
            table.entries.retain(|_, (_, expiry)| now < *expiry);
        });
        let owner = Arc::downgrade(self);
        let endpoint = self.endpoint.clone();
        let routes = self.routes.clone();
        gate.task = Some(tokio::spawn(async move {
            tokio::select! {
                _ = endpoint.closed() => (),
                _ = tokio::time::sleep_until(deadline) => (),
                _ = listen(&endpoint, generation, owner) => (),
            }
            routes.0.send_if_modified(|table| {
                if table.generation != generation {
                    return false;
                }
                table.until = None;
                true
            });
        }));
    }

    async fn observed(&self, generation: u64, info: EndpointInfo) {
        let id = info.endpoint_id;
        if id == self.endpoint.id() {
            return;
        }
        let peer = id.to_string();
        let trust = self.trust.read().await;
        if !permitted(&trust, &peer) {
            return;
        }
        let data = local_ips(info.ip_addrs());
        if data.ip_addrs().next().is_none() {
            return;
        }
        let changed = self.routes.0.send_if_modified(|table| {
            let now = Instant::now();
            if generation != table.generation || !table.active(now) {
                return false;
            }
            let previous = table.entries.insert(id, (data, now + CACHE_TTL));
            previous.is_none_or(|(old, expiry)| expiry <= now || old != table.entries[&id].0)
        });
        drop(trust);
        if changed {
            if let Some(slot) = self.queue.upgrade() {
                if let Some(queue) = slot.get() {
                    queue.reachable(Some(&peer)).await;
                }
            }
        }
    }
}

impl Drop for Discovery {
    fn drop(&mut self) {
        if let Some(task) = self.gate.get_mut().unwrap().task.take() {
            task.abort();
        }
    }
}

async fn listen(endpoint: &Endpoint, generation: u64, owner: Weak<Discovery>) {
    #[cfg(target_os = "android")]
    let _multicast = crate::android::multicast_lock();
    let Ok(mdns) = MdnsAddressLookup::builder()
        .service_name("vela")
        .discovery_cadence(Duration::from_secs(2))
        .build(endpoint.id())
    else {
        log::warn!("local discovery unavailable");
        return;
    };
    let mut stream = mdns.subscribe().await;
    let mut addresses = endpoint.watch_addr();
    mdns.publish(&local_ips(addresses.get().ip_addrs()));
    loop {
        tokio::select! {
            change = addresses.updated() => match change {
                Ok(addr) => mdns.publish(&local_ips(addr.ip_addrs())),
                Err(_) => break,
            },
            event = stream.next() => {
                let Some(active) = owner.upgrade() else { break };
                match event {
                    Some(DiscoveryEvent::Discovered { endpoint_info, .. }) => active.observed(generation, endpoint_info).await,
                    Some(DiscoveryEvent::Expired { endpoint_id }) => {
                        active.routes.0.send_if_modified(|table| table.generation == generation && table.entries.remove(&endpoint_id).is_some());
                    }
                    Some(_) => (),
                    None => break,
                }
            }
        }
    }
}

impl VelaNode {
    pub async fn set_lan_discovery(&self, enabled: bool) {
        self.lan.enable(enabled);
    }

    pub async fn discover_lan(&self) {
        self.lan.request();
    }
}
