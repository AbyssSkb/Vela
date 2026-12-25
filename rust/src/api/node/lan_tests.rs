use super::*;
use iroh::{endpoint::presets, EndpointAddr, RelayMode, SecretKey};
use std::net::Ipv4Addr;

async fn endpoint() -> Endpoint {
    Endpoint::builder(presets::Minimal)
        .clear_ip_transports()
        .bind_addr((Ipv4Addr::LOCALHOST, 0))
        .unwrap()
        .relay_mode(RelayMode::Disabled)
        .alpns(vec![b"test-lan".to_vec()])
        .bind()
        .await
        .unwrap()
}

fn peer() -> EndpointId {
    SecretKey::from_bytes(&[7; 32]).public()
}

fn untrusted_info() -> EndpointInfo {
    let info: EndpointInfo = EndpointAddr::new(peer())
        .with_relay_url("https://relay.example/".parse().unwrap())
        .with_ip_addr("192.168.1.9:1234".parse().unwrap())
        .with_ip_addr("10.0.0.2:0".parse().unwrap())
        .with_ip_addr("8.8.8.8:443".parse().unwrap())
        .with_ip_addr("127.0.0.1:666".parse().unwrap())
        .with_ip_addr("0.0.0.0:555".parse().unwrap())
        .with_ip_addr("[fd00::8]:888".parse().unwrap())
        .with_ip_addr("[ff02::1]:700".parse().unwrap())
        .into();
    info.with_user_data(Some("private name".parse().unwrap()))
}

#[tokio::test]
async fn unpaired_records_are_ignored_and_explicit_pairing_only_learns_local_addresses() {
    let local = endpoint().await;
    let trust = SharedTrust::default();
    let lan = Discovery::new(&local, &trust, &Arc::default());
    let now = Instant::now();
    // Inject discovery events without multicasting any test identity on the host network.
    lan.routes
        .0
        .send_modify(|table| table.until = Some(now + WINDOW));
    lan.observed(0, untrusted_info()).await;
    assert!(lan.routes.0.borrow().get(peer(), now).is_none());
    trust.write().await.begin_pairing(peer().to_string());
    let lookup = lan.routes.resolve(peer()).unwrap();
    tokio::pin!(lookup);
    lan.observed(0, untrusted_info()).await;
    let result = lookup.next().await.unwrap().unwrap();
    let info = result.endpoint_info();
    assert_eq!(
        info.ip_addrs().copied().collect::<Vec<_>>(),
        [
            "192.168.1.9:1234".parse().unwrap(),
            "[fd00::8]:888".parse().unwrap()
        ]
    );
    assert!(info.relay_urls().next().is_none());
    assert!(info.user_data().is_none());
    assert!(lan
        .routes
        .0
        .borrow()
        .get(peer(), Instant::now() + CACHE_TTL)
        .is_none());
    let mut locked = trust.write().await;
    locked.end_pairing(&peer().to_string());
    lan.retain(&locked);
    drop(locked);
    assert!(lan.routes.0.borrow().entries.is_empty());
    local.close().await;
}

#[tokio::test]
async fn only_demand_opens_a_bounded_window_and_stale_network_events_cannot_repopulate_it() {
    let local = endpoint().await;
    let trust = SharedTrust::default();
    trust
        .write()
        .await
        .replace_trusted_peers([peer().to_string()].into());
    let lan = Discovery::new(&local, &trust, &Arc::default());
    lan.request();
    lan.network_changed();
    assert!(lan.routes.resolve(peer()).is_none());
    // On this single-thread runtime all scheduled scans are aborted before
    // yielding to the socket actor. This test never opens a multicast socket.
    lan.enable(true);
    let generation = lan.routes.0.borrow().generation;
    let until = lan.routes.0.borrow().until.unwrap();
    assert!(!lan.routes.0.borrow().active(until));
    lan.request();
    assert_eq!(lan.routes.0.borrow().until, Some(until));
    lan.observed(generation, untrusted_info()).await;
    assert!(lan.routes.0.borrow().entries.contains_key(&peer()));
    lan.network_changed();
    lan.observed(generation, untrusted_info()).await;
    assert!(lan.routes.0.borrow().entries.is_empty());
    lan.sleep(true);
    lan.request();
    assert!(lan.routes.resolve(peer()).is_none());
    lan.sleep(false);
    lan.pairing();
    assert!(lan.routes.0.borrow().active(Instant::now()));
    lan.enable(false);
    assert!(lan.routes.resolve(peer()).is_none());
    local.close().await;
}

#[tokio::test]
async fn late_route_completes_an_authenticated_dial_without_any_internet_lookup() {
    let local = endpoint().await;
    let remote = endpoint().await;
    let id = remote.id();
    let lan = Discovery::new(&local, &SharedTrust::default(), &Arc::default());
    lan.routes
        .0
        .send_modify(|table| table.until = Some(Instant::now() + WINDOW));
    let address = remote.bound_sockets()[0];
    tokio::time::timeout(Duration::from_secs(5), async {
        let (sent, received, ()) = tokio::join!(
            async { local.connect(id, b"test-lan").await.unwrap() },
            async { remote.accept().await.unwrap().await.unwrap() },
            async {
                tokio::task::yield_now().await;
                // Bind the lookup directly to loopback; actual incoming mDNS packets
                // cannot redirect public network traffic to a loopback service.
                lan.routes.0.send_modify(|table| {
                    table.entries.insert(
                        id,
                        (
                            EndpointData::from_iter([TransportAddr::Ip(address)]),
                            Instant::now() + CACHE_TTL,
                        ),
                    );
                });
            }
        );
        assert_eq!(sent.remote_id(), remote.id());
        assert_eq!(received.remote_id(), local.id());
        assert_eq!(super::super::transfer::selected_path(&sent), "direct");
    })
    .await
    .unwrap();
    local.close().await;
    remote.close().await;
}
