//! End-to-end driver regression tests against a local WebDAV server: the real
//! `prepare`/`confirm` flow, two vaults as two devices, and a concurrently
//! publishing peer. No network beyond 127.0.0.1; no credentials.
use super::*;
use serde_json::json;
use std::io::Error;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// Minimal single-object WebDAV server: GET, conditional PUT, MKCOL. When
/// `hostile` is armed it rewrites the object (fresh ETag, same body) right
/// AFTER serving each GET — the other device published between this client's
/// verified read and its conditional PUT, so every PUT fails with 412.
struct Dav {
    store: std::sync::Mutex<Option<(String, Vec<u8>)>>,
    collection: std::sync::Mutex<bool>,
    hostile: std::sync::atomic::AtomicBool,
}

async fn read_request(
    stream: &mut TcpStream,
) -> Result<(String, Vec<(String, String)>, Vec<u8>), Error> {
    let mut buffer = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        if let Some(pos) = buffer.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos;
        }
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            return Err(Error::other("eof"));
        }
        buffer.extend_from_slice(&chunk[..n]);
    };
    let header_text = String::from_utf8_lossy(&buffer[..header_end]).to_string();
    let mut lines = header_text.lines();
    let request = lines.next().unwrap_or_default().to_string();
    let mut headers = Vec::new();
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            headers.push((name.trim().to_ascii_lowercase(), value.trim().to_string()));
        }
    }
    let content_length: usize = headers
        .iter()
        .find(|(name, _)| name == "content-length")
        .and_then(|(_, value)| value.parse().ok())
        .unwrap_or(0);
    let mut body = buffer[header_end + 4..].to_vec();
    while body.len() < content_length {
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&chunk[..n]);
    }
    body.truncate(content_length);
    let method = request.split(' ').next().unwrap_or_default().to_string();
    Ok((method, headers, body))
}

async fn serve(listener: TcpListener, state: std::sync::Arc<Dav>) {
    loop {
        let (mut stream, _) = match listener.accept().await {
            Ok(value) => value,
            Err(_) => break,
        };
        let state = state.clone();
        tokio::spawn(async move {
            let _ = handle(&mut stream, state).await;
        });
    }
}

async fn handle(stream: &mut TcpStream, state: std::sync::Arc<Dav>) -> Result<(), Error> {
    let (method, headers, body) = read_request(stream).await?;
    let header = |name: &str| {
        headers
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.clone())
    };
    let mut payload: Vec<u8> = Vec::new();
    let response: String;
    match method.as_str() {
        "MKCOL" => {
            let mut collection = state.collection.lock().unwrap();
            let created = !*collection;
            *collection = true;
            response = if created {
                "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n".into()
            } else {
                "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n".into()
            };
        }
        "GET" => {
            let mut store = state.store.lock().unwrap();
            let served = store.clone();
            if state.hostile.load(std::sync::atomic::Ordering::Acquire) && served.is_some() {
                // Serve the current body and ETag, then move the object the
                // way a second device's successful publication would.
                let next = format!("dav-hostile-{}", uuid());
                if let Some((_, bytes)) = &*store {
                    *store = Some((next, bytes.clone()));
                }
            }
            match served {
                Some((etag, bytes)) => {
                    payload = bytes;
                    response = format!(
                        "HTTP/1.1 200 OK\r\nETag: \"{etag}\"\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\n\r\n",
                        payload.len()
                    );
                }
                None => response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".into(),
            }
        }
        "PUT" => {
            let exists = state.store.lock().unwrap().is_some();
            let allowed = if let Some(value) = header("if-none-match") {
                !exists && value.trim() == "*"
            } else if let Some(value) = header("if-match") {
                let store = state.store.lock().unwrap();
                matches!(&*store, Some((etag, _)) if format!("\"{etag}\"") == value)
            } else {
                false
            };
            if allowed {
                let etag = format!("dav-{}", uuid());
                *state.store.lock().unwrap() = Some((etag.clone(), body));
                response = format!(
                    "HTTP/1.1 204 No Content\r\nETag: \"{etag}\"\r\nContent-Length: 0\r\n\r\n"
                );
            } else {
                response = "HTTP/1.1 412 Precondition Failed\r\nContent-Length: 0\r\n\r\n".into();
            }
        }
        _ => response = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n".into(),
    }
    stream.write_all(response.as_bytes()).await?;
    if !payload.is_empty() {
        stream.write_all(&payload).await?;
    }
    stream.flush().await?;
    Ok(())
}

fn uuid() -> String {
    format!("{:032x}", rand::random::<u128>())
}

fn status(owner: &str) -> serde_json::Value {
    serde_json::from_str(&crate::configuration_sync::status(owner).unwrap()).unwrap()
}

/// The driver, the unlocked Vault and the sync-owner registry are process
/// globals, so every test in this family (including the fixture-based tests)
/// must not overlap. An async-aware lock keeps the guard valid across the
/// awaits of a full driver round.
pub(super) static SERIAL: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

/// Test-only lock guard: serializes the registry/vault-global sync tests.
pub(super) async fn serial_guard() -> tokio::sync::MutexGuard<'static, ()> {
    SERIAL.lock().await
}

struct Device {
    owner: String,
    operation: Option<String>,
}

async fn open_device() -> Device {
    let owner = crate::configuration_sync::open().unwrap();
    Device {
        owner,
        operation: None,
    }
}

/// One full sync round through the REAL driver: reserve, prepare, and the
/// controller's auto-confirm loop for consent-free reviews.
async fn sync_round(device: &mut Device) -> Result<serde_json::Value, String> {
    let owner = device.owner.clone();
    if let Some(operation) = device.operation.take() {
        crate::configuration_sync::cancel(owner.clone(), operation)
            .await
            .map_err(|e| format!("cancel: {e}"))?;
    }
    let operation =
        crate::configuration_sync::reserve(&owner).map_err(|e| format!("reserve: {e}"))?;
    device.operation = Some(operation.clone());
    let state = crate::configuration_sync::prepare(owner.clone(), operation.clone())
        .await
        .map_err(|e| format!("prepare: {e}"))?;
    let mut state: serde_json::Value = serde_json::from_str(&state).unwrap();
    let mut guard = 0;
    loop {
        if state["phase"] != "review"
            || state["review"]["references"] == serde_json::Value::Bool(true)
        {
            break;
        }
        let token = state["review"]["token"].as_str().unwrap().to_string();
        // A both-modified unit needs the explicit whole-direction choice the
        // real UI asks for; consent-free reviews auto-confirm directly.
        let diverged = state["review"]["summary"]["diverged"]
            .as_array()
            .is_some_and(|diverged| !diverged.is_empty());
        let next = if diverged {
            crate::configuration_sync::resolve_direction(
                owner.clone(),
                operation.clone(),
                token,
                "local".into(),
            )
            .await
            .map_err(|e| format!("resolveDirection: {e}"))?
        } else {
            crate::configuration_sync::confirm(owner.clone(), operation.clone(), token)
                .await
                .map_err(|e| format!("confirm: {e}"))?
        };
        state = serde_json::from_str(&next).unwrap();
        guard += 1;
        if guard > 8 {
            break;
        }
    }
    // A round that ends without a terminal phase leaves its operation open,
    // exactly like the controller keeping the pending candidate; the next
    // round cancels it before reserving.
    if state["phase"] == "review" || state["phase"] == "references" {
        device.operation = Some(operation);
    } else {
        device.operation = None;
    }
    Ok(state)
}

fn save_settings(root: &str) {
    crate::api::with_vault(|v| {
        let view = hspterm_storage_sync::cloud_sync::settings::load(v)?;
        let view: serde_json::Value = serde_json::to_value(&view)?;
        let endpoint = format!("{}hspterm/config.hspterm", root);
        let proposal = json!({
            "vault_scope": view["vault_scope"],
            "revision": view["revision"],
            "target": {
                "enabled": true,
                "endpoint": endpoint,
                "collection": "0123456789abcdef0123456789abcdef",
                "authenticate": false,
                "timeout_seconds": 30,
                "proxy": null
            },
            "derive_collection": root,
            "secrets": {
                "sync_password": "probe-sync-password",
                "webdav": {"action": "remove"},
                "proxy": {"action": "remove"}
            },
            "confirm_target_change": false
        });
        let proposal: hspterm_storage_sync::cloud_sync::settings::Proposal =
            serde_json::from_str(&proposal.to_string())
                .map_err(|_| anyhow::anyhow!("bad proposal"))?;
        hspterm_storage_sync::cloud_sync::settings::save(v, proposal)?;
        Ok(())
    })
    .unwrap();
}

fn add_host(name: &str, address: &str) -> String {
    crate::api::with_vault(|v| {
        use hspterm_storage_sync::{AuthMethod, Credential, HostRecord, Repository};
        let record = Repository::new(v)
            .save(
                HostRecord::new(
                    name.into(),
                    address.into(),
                    "fixture".into(),
                    AuthMethod::Password,
                ),
                Some(Credential {
                    secret: "synthetic".into(),
                    passphrase: None,
                }),
            )
            .map_err(|e| anyhow::anyhow!("{e:?}"))?;
        Ok(record.id)
    })
    .unwrap()
}

/// A real, journaled local configuration edit: the host's note. This is what
/// forces a conditional PUT (and therefore exposes the If-Match race).
fn edit_host_note(host: &str, note: &str) {
    crate::api::with_vault(|v| {
        use hspterm_storage_sync::Repository;
        let mut record = Repository::new(v)
            .host(host)
            .map_err(|e| anyhow::anyhow!("{e:?}"))?
            .ok_or_else(|| anyhow::anyhow!("host {host} missing"))?;
        record.note = note.into();
        Repository::new(v)
            .save(record, None)
            .map_err(|e| anyhow::anyhow!("{e:?}"))?;
        Ok(())
    })
    .unwrap()
}

fn host_note(host: &str) -> String {
    crate::api::with_vault(|v| {
        use hspterm_storage_sync::Repository;
        Ok(Repository::new(v)
            .host(host)
            .map_err(|e| anyhow::anyhow!("{e:?}"))?
            .map(|record| record.note))
    })
    .unwrap()
    .unwrap_or_default()
}

async fn unlock(path: &std::path::Path) {
    crate::api::unlock_vault(
        path.to_string_lossy().into_owned(),
        "probe-master-password".into(),
    )
    .await
    .map_err(|e| format!("unlock: {e}"))
    .unwrap();
}

/// Two devices sharing one WebDAV dataset through the REAL driver. Plain
/// rounds must stay consistent — first contact, adoption, follow-ups and
/// interleaved local edits all converge without a failure phase.
#[tokio::test]
async fn two_devices_converge_through_the_real_driver() {
    let _guard = serial_guard().await;
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(Dav {
        store: std::sync::Mutex::new(None),
        collection: std::sync::Mutex::new(false),
        hostile: std::sync::atomic::AtomicBool::new(false),
    });
    tokio::spawn(serve(listener, state.clone()));
    let path_a = dir.path().join("device-a.vault");
    let path_b = dir.path().join("device-b.vault");
    unlock(&path_a).await;
    add_host("A host", "same-endpoint.invalid");
    save_settings(&root);
    let mut a = open_device().await;
    for round in 0..3 {
        let state = sync_round(&mut a)
            .await
            .unwrap_or_else(|e| panic!("A round {round}: {e}"));
        assert!(
            state["phase"] != "failed",
            "A failed in round {round}: {state}"
        );
    }
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
    unlock(&path_b).await;
    let host_b = add_host("B host", "same-endpoint.invalid");
    edit_host_note(&host_b, "local edit before sync");
    save_settings(&root);
    let mut b = open_device().await;
    for round in 0..3 {
        let state = sync_round(&mut b)
            .await
            .unwrap_or_else(|e| panic!("B round {round}: {e}"));
        assert!(
            state["phase"] != "failed",
            "B failed in round {round}: {state}"
        );
    }
    edit_host_note(&host_b, "command-from-b-later");
    for round in 3..6 {
        let state = sync_round(&mut b)
            .await
            .unwrap_or_else(|e| panic!("B round {round}: {e}"));
        assert!(
            state["phase"] != "failed",
            "B failed in round {round}: {state}"
        );
    }
    crate::configuration_sync::close(b.owner.clone())
        .await
        .unwrap();
    unlock(&path_a).await;
    let mut a2 = open_device().await;
    for round in 0..3 {
        let state = sync_round(&mut a2)
            .await
            .unwrap_or_else(|e| panic!("A2 round {round}: {e}"));
        assert!(
            state["phase"] != "failed",
            "A2 failed in round {round}: {state}"
        );
    }
    crate::configuration_sync::close(a2.owner.clone())
        .await
        .unwrap();
    unlock(&path_b).await;
    let mut b2 = open_device().await;
    for round in 0..3 {
        let state = sync_round(&mut b2)
            .await
            .unwrap_or_else(|e| panic!("B2 round {round}: {e}"));
        assert!(
            state["phase"] != "failed",
            "B2 failed in round {round}: {state}"
        );
    }
    assert_eq!(
        host_note(&host_b),
        "command-from-b-later",
        "the local edit must survive the whole exchange"
    );
    crate::configuration_sync::close(b2.owner.clone())
        .await
        .unwrap();
}

/// The residual self-perpetuating failure: a peer that keeps publishing
/// between this device's reads and conditional PUTs used to exhaust the
/// exchange's read bound and surface as `source_changed` — blaming the LOCAL
/// source, excluded from auto-retry, and re-popping the banner on every
/// manual retry. It must surface as the honest remote race instead, and once
/// the peer's burst ends a manual retry converges without losing the pending
/// local edit.
#[tokio::test]
async fn concurrent_publisher_reports_remote_changed_and_retry_converges() {
    let _guard = serial_guard().await;
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let dav = std::sync::Arc::new(Dav {
        store: std::sync::Mutex::new(None),
        collection: std::sync::Mutex::new(false),
        hostile: std::sync::atomic::AtomicBool::new(false),
    });
    tokio::spawn(serve(listener, dav.clone()));
    let path_a = dir.path().join("busy-peer.vault");
    let path_b = dir.path().join("racing-local.vault");
    unlock(&path_a).await;
    add_host("Peer host", "peer-endpoint.invalid");
    save_settings(&root);
    let mut a = open_device().await;
    let state = sync_round(&mut a)
        .await
        .unwrap_or_else(|e| panic!("peer publish: {e}"));
    assert!(
        state["phase"] != "failed",
        "peer first publish failed: {state}"
    );
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
    unlock(&path_b).await;
    let host_b = add_host("Local host", "local-endpoint.invalid");
    save_settings(&root);
    let mut b = open_device().await;
    let state = sync_round(&mut b)
        .await
        .unwrap_or_else(|e| panic!("B first sync: {e}"));
    assert!(state["phase"] != "failed", "B first sync failed: {state}");
    // A pending local edit forces a conditional PUT, exposing the race.
    edit_host_note(&host_b, "command-during-race");
    dav.hostile
        .store(true, std::sync::atomic::Ordering::Release);
    // The controller's view: a failing confirm throws at the RPC boundary and
    // the authoritative status then carries the typed code.
    let observed = loop {
        match sync_round(&mut b).await {
            Ok(state) => {
                if state["phase"] == "failed" {
                    break state;
                }
            }
            Err(_) => {
                // The RPC throws exactly where the Dart controller catches it;
                // the authoritative status then carries the typed code.
                let failure = status(&b.owner);
                if failure["phase"] == "failed" {
                    break failure;
                }
            }
        }
    };
    assert_eq!(
        observed["error"], "remote_changed",
        "a concurrently publishing peer must surface as the remote race, not the local source: {observed}"
    );
    let failure = status(&b.owner);
    assert_eq!(failure["error"], "remote_changed");
    // The peer's burst ends; the manual retry must converge and keep the edit.
    dav.hostile
        .store(false, std::sync::atomic::Ordering::Release);
    let recovered = sync_round(&mut b)
        .await
        .unwrap_or_else(|e| panic!("recovery round failed: {e}"));
    assert!(
        recovered["phase"] != "failed",
        "recovery failed: {recovered}"
    );
    assert_eq!(
        host_note(&host_b),
        "command-during-race",
        "the pending local edit must land after the race ends"
    );
    crate::configuration_sync::close(b.owner.clone())
        .await
        .unwrap();
}
