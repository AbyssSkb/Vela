use super::VelaNode;
use anyhow::Context;
use anyhow::{bail, Result};
use iroh::{RelayConfig, RelayUrl};
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tokio::sync::Mutex;

// The endpoint and its custom address lookup share their relay map. Keep a
// separate copy of the configured entries, including credentials, for resume.
pub(super) struct RelayPower {
    custom: bool,
    sleeping: AtomicBool,
    configured: Mutex<std::collections::HashMap<RelayUrl, Arc<RelayConfig>>>,
}

impl RelayPower {
    pub(super) fn new(map: &iroh::RelayMap) -> Self {
        let configured = map
            .urls::<Vec<_>>()
            .into_iter()
            .filter_map(|url| map.get(&url).map(|config| (url, config)))
            .collect();
        Self {
            custom: false,
            sleeping: AtomicBool::new(false),
            configured: Mutex::new(configured),
        }
    }

    pub(super) fn custom(map: &iroh::RelayMap) -> Self {
        Self {
            custom: true,
            ..Self::new(map)
        }
    }

    #[cfg(any(target_os = "android", test))]
    pub(super) async fn matches(&self, requested: &Self) -> bool {
        if self.custom != requested.custom {
            return false;
        }
        let current = self.configured.lock().await;
        let desired = requested.configured.lock().await;
        *current == *desired
    }

    pub(super) fn sleeping(&self) -> bool {
        self.sleeping.load(Ordering::Acquire)
    }

    /// True if the caller must refresh paths after a real wake transition.
    pub(super) async fn set_sleeping(&self, endpoint: &iroh::Endpoint, sleeping: bool) -> bool {
        let configured = self.configured.lock().await;
        if sleeping == self.sleeping() {
            return false;
        }
        if sleeping {
            self.sleeping.store(true, Ordering::Release);
            for url in configured.keys() {
                endpoint.remove_relay(url).await;
            }
        } else {
            for (url, config) in configured.iter() {
                endpoint.insert_relay(url.clone(), config.clone()).await;
            }
            self.sleeping.store(false, Ordering::Release);
        }
        !sleeping
    }
}

pub(super) fn relay_origin(url: &str) -> Result<RelayUrl> {
    let relay = RelayUrl::from_str(url.trim()).context("invalid relay URL")?;
    if relay.scheme() != "https"
        || relay.host_str().is_none()
        || !relay.username().is_empty()
        || relay.password().is_some()
        || relay.query().is_some()
        || relay.fragment().is_some()
        || relay.path() != "/"
    {
        bail!("relay must be an HTTPS origin")
    }
    Ok(relay)
}

impl VelaNode {
    pub async fn add_relay(&self, url: String, token: Option<String>) -> Result<String> {
        let relay = relay_origin(&url)?;
        if iroh::defaults::prod::default_relay_map().contains(&relay) {
            bail!("default relay already exists")
        }
        let mut config = RelayConfig::from(relay.clone());
        if let Some(token) = token.filter(|s| !s.is_empty()) {
            crate::diagnostics::register_secret(&token);
            config = config.with_auth_token(token);
        }
        let mut configured = self.power.configured.lock().await;
        let config = Arc::new(config);
        configured.insert(relay.clone(), config.clone());
        if !self.power.sleeping() {
            self.endpoint.insert_relay(relay.clone(), config).await;
        }
        Ok(relay.to_string())
    }

    pub async fn remove_relay(&self, url: String) -> Result<()> {
        let relay = RelayUrl::from_str(&url).context("invalid relay URL")?;
        if iroh::defaults::prod::default_relay_map().contains(&relay) {
            bail!("cannot remove default relay")
        }
        let mut configured = self.power.configured.lock().await;
        configured.remove(&relay);
        if !self.power.sleeping() {
            self.endpoint.remove_relay(&relay).await;
        }
        Ok(())
    }
}
