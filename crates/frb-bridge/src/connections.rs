//! One authoritative saved-host routing snapshot for login and handshake tests.
use anyhow::{Context, Result};
use hspterm_ssh_core::{
    Authentication, ConnectConfig, HostKeyPolicy, HostKeyRequest, JumpHost, ProxyConfig,
    ProxyCredentials, ProxyKind,
};
use hspterm_storage_sync::{HostRecord, Repository, ssh_proxy};
use sha2::{Digest, Sha256};
use std::time::Duration;
use zeroize::Zeroizing;
pub(crate) mod temporary;
mod verification;
pub(crate) use verification::{Scope, Verification};

pub(crate) struct Route {
    config: ConnectConfig,
    jump: Option<(HostRecord, Authentication)>,
    tmux_enabled: bool,
}
pub(crate) struct Prepared {
    pub config: ConnectConfig,
    pub policy: HostKeyPolicy,
    pub vault_scope: String,
    pub tmux_enabled: bool,
}

fn target_identity(config: &ConnectConfig, jump: Option<&HostRecord>) -> String {
    let Some(jump) = jump else {
        return crate::api::trust_id(&config.address, config.port);
    };
    // Unambiguous versioned tuple, never concatenate endpoints with ambiguous
    // separators. Distinct private networks must not share the direct pin.
    let mut hash = Sha256::new();
    for value in [
        b"hspterm-jump-target-v1".as_slice(),
        jump.address.to_ascii_lowercase().as_bytes(),
        &jump.port.to_be_bytes(),
        jump.username.as_bytes(),
        config.address.to_ascii_lowercase().as_bytes(),
        &config.port.to_be_bytes(),
    ] {
        hash.update((value.len() as u64).to_be_bytes());
        hash.update(value);
    }
    format!(
        "trust-jump-{}",
        hash.finalize()
            .iter()
            .map(|v| format!("{v:02x}"))
            .collect::<String>()
    )
}

impl Route {
    pub fn direct(config: ConnectConfig) -> Self {
        Self {
            config,
            jump: None,
            tmux_enabled: false,
        }
    }
    pub fn prepare(
        mut self,
        v: &mut hspterm_storage_sync::Vault,
        scope: &verification::Scope,
        requests: tokio::sync::mpsc::Sender<HostKeyRequest>,
    ) -> Result<Prepared> {
        let target_trust = target_identity(&self.config, self.jump.as_ref().map(|j| &j.0));
        let policy = scope.policy(
            v,
            &self.config.address,
            self.config.port,
            target_trust.clone(),
            false,
            requests.clone(),
        )?;
        if let Some((jump, authentication)) = self.jump {
            let host_key = scope.policy(
                v,
                &jump.address,
                jump.port,
                crate::api::trust_id(&jump.address, jump.port),
                true,
                requests,
            )?;
            self.config.jump = Some(JumpHost {
                address: jump.address,
                port: jump.port,
                username: jump.username,
                authentication,
                host_key,
            });
        }
        Ok(Prepared {
            tmux_enabled: self.tmux_enabled,
            config: self.config,
            policy,
            vault_scope: v.instance_id().to_owned(),
        })
    }
}

pub(crate) fn authentication(
    mut c: hspterm_storage_sync::Credential,
    private: bool,
) -> Authentication {
    if private {
        Authentication::PrivateKey {
            openssh: Zeroizing::new(std::mem::take(&mut c.secret)),
            passphrase: c.passphrase.take().map(Zeroizing::new),
        }
    } else {
        Authentication::Password(Zeroizing::new(std::mem::take(&mut c.secret)))
    }
}

pub(crate) fn configuration(repo: &Repository<'_>, host: &HostRecord) -> Result<Route> {
    let jump = repo.jump_host(host)?;
    let mut config = ConnectConfig::new(host.address.clone(), host.port, host.username.clone());
    let inherited = host
        .use_network_defaults
        .then(|| repo.network_defaults())
        .transpose()?;
    let timeout = inherited.map_or(host.timeout_seconds, |s| s.timeout_seconds);
    let interval = inherited.map_or(host.keepalive_seconds, |s| s.keepalive_seconds);
    let failures = inherited.map_or(host.keepalive_failures, |s| s.keepalive_failures);
    let response = inherited
        .map(|s| s.response_timeout_seconds)
        .or(host.keepalive_response_seconds);
    config.agent_forwarding = host.agent_forwarding;
    config.integration = host
        .shell_integration
        .then(hspterm_ssh_core::integration::Launch::fresh);
    config.timeout = Duration::from_secs(timeout as u64);
    config.keepalive_interval = (interval != 0).then(|| Duration::from_secs(interval as u64));
    config.keepalive_failures = failures as usize;
    config.keepalive_response_timeout = response.map(|s| Duration::from_secs(s as u64));
    let proxy_owner = if host.active_proxy().is_some() {
        host
    } else {
        jump.as_ref().unwrap_or(host)
    };
    config.proxy = proxy_owner
        .active_proxy()
        .map(|p| {
            let authentication = if p.authenticate {
                let mut c = repo
                    .proxy_credential(&proxy_owner.id)?
                    .context("代理凭据缺失")?;
                Some(ProxyCredentials::new(
                    std::mem::take(&mut c.username),
                    std::mem::take(&mut c.password),
                ))
            } else {
                None
            };
            Ok::<_, anyhow::Error>(ProxyConfig {
                kind: match p.kind {
                    ssh_proxy::ProxyKind::HttpConnect => ProxyKind::HttpConnect,
                    ssh_proxy::ProxyKind::Socks5 => ProxyKind::Socks5,
                },
                address: p.address.clone(),
                port: p.port,
                authentication,
            })
        })
        .transpose()?;
    let jump = jump
        .map(|j| {
            let c = repo.credential(&j.id)?.context("跳板机凭据缺失")?;
            let auth = authentication(c, j.auth == hspterm_storage_sync::AuthMethod::PrivateKey);
            Ok::<_, anyhow::Error>((j, auth))
        })
        .transpose()?;
    Ok(Route {
        config,
        jump,
        tmux_enabled: host.tmux_enabled,
    })
}

/// Trust records about one saved host: `direct` is its own pin, `routes`
/// counts the pins of routes that reach it through saved jump hosts.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TrustRecords {
    pub direct: bool,
    pub routes: u32,
}
/// Route pins are hashes of the jump/target endpoint tuple (see
/// `target_identity`), so they are located by recomputing that tuple for every
/// other saved host. Records whose jump host was deleted cannot be located.
fn route_identities(v: &mut hspterm_storage_sync::Vault, host: &HostRecord) -> Result<Vec<String>> {
    let target = ConnectConfig::new(host.address.clone(), host.port, host.username.clone());
    Ok(Repository::new(v)
        .list()?
        .into_iter()
        .filter(|jump| jump.id != host.id)
        .map(|jump| target_identity(&target, Some(&jump)))
        .collect())
}
pub(crate) fn trust_records(
    v: &mut hspterm_storage_sync::Vault,
    host: &HostRecord,
) -> Result<TrustRecords> {
    let mut records = TrustRecords {
        direct: v
            .get(&crate::api::trust_id(&host.address, host.port))?
            .is_some(),
        routes: 0,
    };
    for identity in route_identities(v, host)? {
        if v.get(&identity)?.is_some() {
            records.routes += 1;
        }
    }
    Ok(records)
}
/// Remove every trust record about one saved host. The next connection through
/// any of these routes goes through the first-trust confirmation again; no
/// running transport is touched.
pub(crate) fn forget_trust(
    v: &mut hspterm_storage_sync::Vault,
    host: &HostRecord,
) -> Result<TrustRecords> {
    let mut records = TrustRecords::default();
    if v.delete(&crate::api::trust_id(&host.address, host.port))? {
        records.direct = true;
    }
    for identity in route_identities(v, host)? {
        if v.delete(&identity)? {
            records.routes += 1;
        }
    }
    Ok(records)
}

#[cfg(test)]
mod tests {
    #[test]
    fn inherited_defaults_are_captured_for_one_attempt_and_legacy_hosts_do_not_read_unrelated_defaults()
     {
        use super::*;
        use hspterm_storage_sync::{
            AuthMethod, Credential, Vault, network_defaults::NetworkDefaults,
        };
        let tmp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&tmp.path().join("defaults.vault"), b"synthetic-master").unwrap();
        let chosen = NetworkDefaults {
            version: 1,
            timeout_seconds: 19,
            keepalive_seconds: 7,
            keepalive_failures: 2,
            response_timeout_seconds: 5,
            auto_reconnect: false,
            tmux_local_selection: true,
            tmux_shift_enter_lf: false,
        };
        chosen.save(&mut vault).unwrap();
        let mut host = HostRecord::new(
            "fixture".into(),
            "target.invalid".into(),
            "fixture".into(),
            AuthMethod::Password,
        );
        host.use_network_defaults = true;
        let host = Repository::new(&mut vault)
            .save(
                host,
                Some(Credential {
                    secret: "synthetic-only".into(),
                    passphrase: None,
                }),
            )
            .unwrap();
        let captured = configuration(&Repository::new(&mut vault), &host).unwrap();
        NetworkDefaults {
            timeout_seconds: 25,
            ..chosen
        }
        .save(&mut vault)
        .unwrap();
        assert_eq!(captured.config.timeout, Duration::from_secs(19));
        assert_eq!(
            captured.config.keepalive_response_timeout,
            Some(Duration::from_secs(5))
        );
        assert_eq!(
            configuration(&Repository::new(&mut vault), &host)
                .unwrap()
                .config
                .timeout,
            Duration::from_secs(25)
        );
        vault
            .put("config-ssh-network-defaults-v1", br#"{"version":99}"#)
            .unwrap();
        assert!(configuration(&Repository::new(&mut vault), &host).is_err());
        let mut legacy = host;
        legacy.use_network_defaults = false;
        let explicit = configuration(&Repository::new(&mut vault), &legacy).unwrap();
        assert_eq!(explicit.config.timeout, Duration::from_secs(30));
        assert_eq!(explicit.config.keepalive_response_timeout, None);
    }
    use super::*;
    #[test]
    fn target_pins_are_scoped_to_jump_route_without_changing_direct_trust() {
        let config = ConnectConfig::new("10.0.0.1".into(), 22, "target-user".into());
        let mut j = HostRecord::new(
            "jump".into(),
            "bastion.invalid".into(),
            "jump-user".into(),
            hspterm_storage_sync::AuthMethod::Password,
        );
        let direct = target_identity(&config, None);
        assert_eq!(direct, crate::api::trust_id("10.0.0.1", 22));
        let first = target_identity(&config, Some(&j));
        assert_ne!(first, direct);
        j.username.push('2');
        assert_ne!(target_identity(&config, Some(&j)), first);
        j.username.pop();
        j.port += 1;
        assert_ne!(target_identity(&config, Some(&j)), first);
        j.port -= 1;
        j.address = "other.invalid".into();
        assert_ne!(target_identity(&config, Some(&j)), first);
        j.address = "BASTION.invalid".into();
        assert_eq!(target_identity(&config, Some(&j)), first);
        // The tuple names the jump by endpoint, not by record: deleting and
        // recreating the jump entry does not escape an existing route pin.
        let recreated = HostRecord::new(
            "renamed".into(),
            "bastion.invalid".into(),
            "jump-user".into(),
            hspterm_storage_sync::AuthMethod::PrivateKey,
        );
        assert_ne!(recreated.id, j.id);
        assert_eq!(target_identity(&config, Some(&recreated)), first);
    }
    #[tokio::test]
    async fn forgetting_a_host_removes_its_direct_and_route_pins_only_and_restores_first_trust() {
        use hspterm_storage_sync::{AuthMethod, Credential, Vault};
        let tmp = tempfile::tempdir().unwrap();
        let mut vault =
            Vault::create(&tmp.path().join("trust.vault"), b"synthetic-master").unwrap();
        let save = |vault: &mut Vault, name: &str, address: &str, jump: Option<&HostRecord>| {
            let mut record = HostRecord::new(
                name.into(),
                address.into(),
                "fixture".into(),
                AuthMethod::Password,
            );
            record.jump_host_id = jump.map(|j| j.id.clone());
            Repository::new(vault)
                .save(
                    record,
                    Some(Credential {
                        secret: "synthetic-only".into(),
                        passphrase: None,
                    }),
                )
                .unwrap()
        };
        let jump = save(&mut vault, "jump", "bastion.invalid", None);
        let other_jump = save(&mut vault, "other jump", "other-bastion.invalid", None);
        let target = save(&mut vault, "target", "target.invalid", Some(&jump));
        let _unrelated = save(&mut vault, "unrelated", "unrelated.invalid", None);
        let direct = crate::api::trust_id("target.invalid", 22);
        let via_jump = target_identity(
            &ConnectConfig::new("target.invalid".into(), 22, "t".into()),
            Some(&jump),
        );
        let via_other = target_identity(
            &ConnectConfig::new("target.invalid".into(), 22, "t".into()),
            Some(&other_jump),
        );
        let unrelated_via_jump = target_identity(
            &ConnectConfig::new("unrelated.invalid".into(), 22, "u".into()),
            Some(&jump),
        );
        let jump_pin = crate::api::trust_id("bastion.invalid", 22);
        for identity in [
            direct.as_str(),
            via_jump.as_str(),
            via_other.as_str(),
            unrelated_via_jump.as_str(),
            jump_pin.as_str(),
            "trust-untouched",
        ] {
            vault.put(identity, b"SHA256:synthetic").unwrap();
        }
        assert_eq!(
            trust_records(&mut vault, &target).unwrap(),
            TrustRecords {
                direct: true,
                routes: 2
            }
        );
        // Pins about other hosts, including the jump's own pin and routes that
        // merely use the same jump, are not this host's trust.
        assert_eq!(
            forget_trust(&mut vault, &target).unwrap(),
            TrustRecords {
                direct: true,
                routes: 2
            }
        );
        for gone in [&direct, &via_jump, &via_other] {
            assert!(vault.get(gone).unwrap().is_none(), "{gone}");
        }
        for kept in [
            &unrelated_via_jump,
            &jump_pin,
            &"trust-untouched".to_owned(),
        ] {
            assert!(vault.get(kept).unwrap().is_some(), "{kept}");
        }
        assert_eq!(
            trust_records(&mut vault, &target).unwrap(),
            TrustRecords::default()
        );
        // Forgetting again is a no-op, and the next route through the same
        // jump is a first trust again for the target while the jump keeps its
        // own pin.
        assert_eq!(
            forget_trust(&mut vault, &target).unwrap(),
            TrustRecords::default()
        );
        let (session, _) =
            hspterm_ssh_core::ManagedSession::new(hspterm_term_core::Size::new(80, 24).unwrap(), 0)
                .unwrap();
        let session = std::sync::Arc::new(session);
        let state = std::sync::Arc::new(Verification::default());
        let attempt = state.begin(session.clone()).unwrap();
        let route = configuration(&Repository::new(&mut vault), &target).unwrap();
        let (requests, _) = tokio::sync::mpsc::channel(2);
        let prepared = route
            .prepare(&mut vault, &attempt.scope(), requests)
            .unwrap();
        assert!(
            matches!(prepared.policy, HostKeyPolicy::ConfirmTagged { .. }),
            "the forgotten route is a first trust again"
        );
        assert!(
            matches!(
                prepared.config.jump.unwrap().host_key,
                HostKeyPolicy::PinnedConfirm { .. }
            ),
            "the jump keeps its own pin; only the route pin was forgotten"
        );
        drop(attempt);
        session.shutdown();
        session.wait_closed().await;
    }
}
