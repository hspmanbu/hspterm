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
    /// When armed, a PUT is stored but its response is never written: the
    /// cloud write happened, the client only knows the outcome is unknown.
    blackhole: std::sync::atomic::AtomicBool,
    /// Validator stripping, the way a reverse proxy or tunnel in front of a
    /// WebDAV server behaves: `1` = a successful PUT carries no ETag while
    /// GET keeps its own (conditions are still evaluated upstream); `2` =
    /// neither PUT nor GET carries an ETag or Last-Modified, and conditional
    /// headers are not evaluated at all (a server without validators has
    /// nothing to compare).
    strip: std::sync::atomic::AtomicU8,
    /// The precondition each PUT carried, in order: `create`, `match` or
    /// `none` (a publication no server ETag could guard).
    preconditions: std::sync::Mutex<Vec<&'static str>>,
    /// Test hook for a concurrent writer: when non-zero, the request that
    /// counts it down to zero (a GET) is parked before it is served and
    /// announced on `parked`; the test rewrites the object meanwhile and
    /// releases the request through `release`.
    park: std::sync::atomic::AtomicUsize,
    parked: tokio::sync::Notify,
    release: tokio::sync::Notify,
    /// Every request's method and target, to assert the exact object path.
    requests: std::sync::Mutex<Vec<(String, String)>>,
}
fn new_dav() -> Dav {
    Dav {
        store: std::sync::Mutex::new(None),
        collection: std::sync::Mutex::new(false),
        hostile: std::sync::atomic::AtomicBool::new(false),
        blackhole: std::sync::atomic::AtomicBool::new(false),
        strip: std::sync::atomic::AtomicU8::new(0),
        preconditions: std::sync::Mutex::new(Vec::new()),
        park: std::sync::atomic::AtomicUsize::new(0),
        parked: tokio::sync::Notify::new(),
        release: tokio::sync::Notify::new(),
        requests: std::sync::Mutex::new(Vec::new()),
    }
}

async fn read_request(
    stream: &mut TcpStream,
) -> Result<(String, String, Vec<(String, String)>, Vec<u8>), Error> {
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
    let target = request.split(' ').nth(1).unwrap_or_default().to_string();
    Ok((method, target, headers, body))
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
    let (method, target, headers, body) = read_request(stream).await?;
    state
        .requests
        .lock()
        .unwrap()
        .push((method.clone(), target));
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
            if state
                .park
                .try_update(
                    std::sync::atomic::Ordering::SeqCst,
                    std::sync::atomic::Ordering::SeqCst,
                    |left| left.checked_sub(1),
                )
                .is_ok_and(|left| left == 1)
            {
                state.parked.notify_one();
                let released = state.release.notified();
                tokio::pin!(released);
                let _ = tokio::time::timeout(Duration::from_secs(30), released).await;
            }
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
                    // Mode 2 strips every validator from GET as well.
                    response = if state.strip.load(std::sync::atomic::Ordering::Acquire) == 2 {
                        format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\n\r\n",
                            payload.len()
                        )
                    } else {
                        format!(
                            "HTTP/1.1 200 OK\r\nETag: \"{etag}\"\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\n\r\n",
                            payload.len()
                        )
                    };
                }
                None => response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".into(),
            }
        }
        "PUT" if state.blackhole.load(std::sync::atomic::Ordering::Acquire) => {
            // Store exactly like a successful conditional publication, then
            // drop the connection without any response.
            let allowed = if let Some(value) = header("if-none-match") {
                !state.store.lock().unwrap().is_some() && value.trim() == "*"
            } else {
                header("if-match").is_some_and(|value| {
                    state
                        .store
                        .lock()
                        .unwrap()
                        .as_ref()
                        .is_some_and(|(etag, _)| format!("\"{etag}\"") == value)
                })
            };
            if allowed {
                let etag = format!("dav-{}", uuid());
                *state.store.lock().unwrap() = Some((etag, body));
            }
            return Ok(());
        }
        "PUT" => {
            let strip = state.strip.load(std::sync::atomic::Ordering::Acquire);
            let exists = state.store.lock().unwrap().is_some();
            let create = header("if-none-match");
            let r#match = header("if-match");
            state
                .preconditions
                .lock()
                .unwrap()
                .push(if create.is_some() {
                    "create"
                } else if r#match.is_some() {
                    "match"
                } else {
                    "none"
                });
            // Mode 2: no validator exists, so no condition can be evaluated.
            let allowed = strip == 2
                || if let Some(value) = create {
                    !exists && value.trim() == "*"
                } else if let Some(value) = r#match {
                    let store = state.store.lock().unwrap();
                    matches!(&*store, Some((etag, _)) if format!("\"{etag}\"") == value)
                } else {
                    false
                };
            if allowed {
                let etag = format!("dav-{}", uuid());
                *state.store.lock().unwrap() = Some((etag.clone(), body));
                response = if strip == 0 {
                    format!(
                        "HTTP/1.1 204 No Content\r\nETag: \"{etag}\"\r\nContent-Length: 0\r\n\r\n"
                    )
                } else {
                    // Stored; the proxy stripped the ETag from this answer.
                    "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n".into()
                };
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
    sync_round_toward(device, "local").await
}

/// Same round with an explicit whole-direction choice for a diverged review.
async fn sync_round_toward(
    device: &mut Device,
    direction: &str,
) -> Result<serde_json::Value, String> {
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
                direction.into(),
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
    save_settings_with(root, "probe-sync-password");
}
fn save_settings_with(root: &str, password: &str) {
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
                "sync_password": password,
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
    let state = std::sync::Arc::new(new_dav());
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

/// A device that never synchronized this dataset (no ledger) and carries no
/// user content of its own — the Android fresh install: zero hosts — must
/// adopt the cloud configuration directly. Its factory-default group and
/// order units are not edits of a dataset it has never seen, so the first
/// read must NOT report them as "both sides modified", nothing needs to be
/// published, and the plain controller round applies the cloud hosts.
#[tokio::test]
async fn fresh_device_without_local_content_adopts_the_cloud_without_a_direction_dialog() {
    let _guard = serial_guard().await;
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    let path_a = dir.path().join("desktop.vault");
    let path_b = dir.path().join("phone.vault");
    unlock(&path_a).await;
    let host_a = add_host("Desktop host", "desktop-endpoint.invalid");
    save_settings(&root);
    let mut a = open_device().await;
    let published = sync_round(&mut a).await.unwrap();
    assert_eq!(published["phase"], "committed", "{published}");
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
    let cloud_before = state.store.lock().unwrap().clone().unwrap();
    unlock(&path_b).await;
    save_settings(&root);
    let mut b = open_device().await;
    let owner = b.owner.clone();
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    let first: serde_json::Value = serde_json::from_str(
        &crate::configuration_sync::prepare(owner.clone(), operation.clone())
            .await
            .unwrap(),
    )
    .unwrap();
    let diverged = first["review"]["summary"]["diverged"]
        .as_array()
        .cloned()
        .unwrap_or_default();
    assert!(
        diverged.is_empty(),
        "a fresh device must adopt the cloud without a direction dialog: {first}"
    );
    assert_eq!(first["review"]["uploads"], false, "{first}");
    b.operation = Some(operation);
    // The controller's auto-confirm of the consent-free candidate.
    let adopted = sync_round(&mut b).await.unwrap();
    assert_eq!(adopted["phase"], "committed", "{adopted}");
    assert_eq!(adopted["configuration_updates"], 1, "{adopted}");
    assert!(
        crate::api::with_vault(|v| {
            use hspterm_storage_sync::Repository;
            Ok(Repository::new(v).host(&host_a)?.is_some())
        })
        .unwrap(),
        "the cloud host must have been applied locally"
    );
    // Adoption publishes nothing: the cloud object is byte-identical.
    assert_eq!(state.store.lock().unwrap().clone().unwrap(), cloud_before);
    // The next plain round is already current, and the round after that too.
    for round in 0..2 {
        let again = sync_round(&mut b).await.unwrap();
        assert_eq!(again["phase"], "committed", "round {round}: {again}");
        assert_eq!(again["remote_published"], false, "round {round}: {again}");
    }
    crate::configuration_sync::close(b.owner.clone())
        .await
        .unwrap();
}

/// A first-contact device that DOES carry user content (a host created before
/// sync was set up) still gets the explicit question for the overlapping
/// units: adoption is reserved for devices with nothing of their own.
#[tokio::test]
async fn fresh_device_with_local_hosts_still_asks_for_a_direction() {
    let _guard = serial_guard().await;
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    let path_a = dir.path().join("desktop.vault");
    let path_b = dir.path().join("laptop.vault");
    unlock(&path_a).await;
    add_host("Desktop host", "desktop-endpoint.invalid");
    save_settings(&root);
    let mut a = open_device().await;
    assert_eq!(sync_round(&mut a).await.unwrap()["phase"], "committed");
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
    unlock(&path_b).await;
    let host_b = add_host("Laptop host", "laptop-endpoint.invalid");
    save_settings(&root);
    let mut b = open_device().await;
    let owner = b.owner.clone();
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    let first: serde_json::Value = serde_json::from_str(
        &crate::configuration_sync::prepare(owner.clone(), operation.clone())
            .await
            .unwrap(),
    )
    .unwrap();
    assert!(
        !first["review"]["summary"]["diverged"]
            .as_array()
            .unwrap()
            .is_empty(),
        "a device with its own host must still be asked: {first}"
    );
    b.operation = Some(operation);
    let chosen = sync_round_toward(&mut b, "local").await.unwrap();
    assert_eq!(chosen["phase"], "committed", "{chosen}");
    assert!(
        crate::api::with_vault(|v| {
            use hspterm_storage_sync::Repository;
            Ok(Repository::new(v).host(&host_b)?.is_some())
        })
        .unwrap(),
        "the explicit local choice must keep the local host"
    );
    crate::configuration_sync::close(b.owner.clone())
        .await
        .unwrap();
}

/// The self-perpetuating dialog: the user picked "cloud overwrites local",
/// the cloud write went through but its confirmation was lost. Every later
/// attempt used to start from scratch and report the same both-modified units
/// again, re-opening the dialog for a question already answered. The choice
/// is remembered for exactly this local source, so the retry converges on
/// its own; a real local edit in between asks again.
#[tokio::test]
async fn remembered_direction_replays_after_an_unconfirmed_publication() {
    let _guard = serial_guard().await;
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    let path_a = dir.path().join("desktop.vault");
    let path_b = dir.path().join("phone.vault");
    unlock(&path_a).await;
    add_host("Desktop host", "desktop-endpoint.invalid");
    save_settings(&root);
    let mut a = open_device().await;
    assert_eq!(sync_round(&mut a).await.unwrap()["phase"], "committed");
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
    unlock(&path_b).await;
    let host_b = add_host("Phone host", "phone-endpoint.invalid");
    save_settings(&root);
    let mut b = open_device().await;
    let owner = b.owner.clone();
    // Attempt 1: the dialog, the user's choice, then an UNCONFIRMED cloud
    // write (the server stored the object but the response was lost).
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    let first: serde_json::Value = serde_json::from_str(
        &crate::configuration_sync::prepare(owner.clone(), operation.clone())
            .await
            .unwrap(),
    )
    .unwrap();
    assert!(
        !first["review"]["summary"]["diverged"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    let token = first["review"]["token"].as_str().unwrap().to_string();
    let chosen: serde_json::Value = serde_json::from_str(
        &crate::configuration_sync::resolve_direction(
            owner.clone(),
            operation.clone(),
            token,
            "remote".into(),
        )
        .await
        .unwrap(),
    )
    .unwrap();
    assert!(
        chosen["review"]["summary"]["diverged"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    state
        .blackhole
        .store(true, std::sync::atomic::Ordering::Release);
    let token = chosen["review"]["token"].as_str().unwrap().to_string();
    let confirmed =
        crate::configuration_sync::confirm(owner.clone(), operation.clone(), token).await;
    state
        .blackhole
        .store(false, std::sync::atomic::Ordering::Release);
    assert!(confirmed.is_err(), "the lost response must fail the RPC");
    let failed = status(&owner);
    assert_eq!(failed["phase"], "failed", "{failed}");
    assert_eq!(failed["write_unknown"], true, "{failed}");
    assert_eq!(failed["remote_published"], false, "{failed}");
    // The controller's re-read after the short backoff: no dialog, converge.
    b.operation = None;
    let retried = sync_round(&mut b).await.unwrap();
    assert_eq!(retried["phase"], "committed", "{retried}");
    let diverged_free = retried["review"].is_null();
    assert!(diverged_free, "{retried}");
    assert!(
        crate::api::with_vault(|v| {
            use hspterm_storage_sync::Repository;
            Ok(Repository::new(v).host(&host_b)?.is_none())
        })
        .unwrap(),
        "the remembered remote choice must have removed the local-only host"
    );
    assert!(
        crate::api::with_vault(|v| {
            Ok(!hspterm_storage_sync::cloud_sync::journal::direction_present(v)?)
        })
        .unwrap(),
        "the commit must retire the remembered choice"
    );
    let stable = sync_round(&mut b).await.unwrap();
    assert_eq!(stable["phase"], "committed", "{stable}");
    crate::configuration_sync::close(b.owner.clone())
        .await
        .unwrap();
}

/// A remembered choice never outlives the local source it was made for:
/// after a real local edit the next diverged review asks again.
#[tokio::test]
async fn remembered_direction_does_not_outlive_a_changed_local_source() {
    let _guard = serial_guard().await;
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    let path_a = dir.path().join("desktop.vault");
    let path_b = dir.path().join("phone.vault");
    unlock(&path_a).await;
    add_host("Desktop host", "desktop-endpoint.invalid");
    save_settings(&root);
    let mut a = open_device().await;
    assert_eq!(sync_round(&mut a).await.unwrap()["phase"], "committed");
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
    unlock(&path_b).await;
    let host_b = add_host("Phone host", "phone-endpoint.invalid");
    save_settings(&root);
    let mut b = open_device().await;
    let owner = b.owner.clone();
    // The choice is made and remembered, then the publication is unconfirmed.
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    let first: serde_json::Value = serde_json::from_str(
        &crate::configuration_sync::prepare(owner.clone(), operation.clone())
            .await
            .unwrap(),
    )
    .unwrap();
    let token = first["review"]["token"].as_str().unwrap().to_string();
    let chosen: serde_json::Value = serde_json::from_str(
        &crate::configuration_sync::resolve_direction(
            owner.clone(),
            operation.clone(),
            token,
            "remote".into(),
        )
        .await
        .unwrap(),
    )
    .unwrap();
    assert!(
        crate::api::with_vault(|v| {
            Ok(hspterm_storage_sync::cloud_sync::journal::direction_present(v)?)
        })
        .unwrap()
    );
    state
        .blackhole
        .store(true, std::sync::atomic::Ordering::Release);
    let token = chosen["review"]["token"].as_str().unwrap().to_string();
    let confirmed =
        crate::configuration_sync::confirm(owner.clone(), operation.clone(), token).await;
    state
        .blackhole
        .store(false, std::sync::atomic::Ordering::Release);
    assert!(confirmed.is_err());
    // A REAL local edit before the retry: the remembered answer was for the
    // previous local source, so the question must be asked again.
    edit_host_note(&host_b, "edited after the choice");
    b.operation = None;
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    let second: serde_json::Value = serde_json::from_str(
        &crate::configuration_sync::prepare(owner.clone(), operation.clone())
            .await
            .unwrap(),
    )
    .unwrap();
    assert!(
        !second["review"]["summary"]["diverged"]
            .as_array()
            .unwrap()
            .is_empty(),
        "a changed local source must be asked again: {second}"
    );
    crate::configuration_sync::cancel(owner.clone(), operation)
        .await
        .unwrap();
    crate::configuration_sync::close(b.owner.clone())
        .await
        .unwrap();
}

/// Device-verification helper, never part of the ordinary test run: seeds an
/// EXTERNAL WebDAV server (`HSPTERM_SEED_ROOT`, e.g. a `adb reverse`d
/// `http://127.0.0.1:18080/dav/`, and `HSPTERM_SEED_PASSWORD`) through the
/// real driver with a desktop-like dataset: two hosts, one carrying a
/// credential, and a renamed default group. The emulator/phone then performs
/// its real first contact against that dataset from the other side.
#[tokio::test]
#[ignore = "seeds an external WebDAV server for device verification"]
async fn seed_external_webdav_dataset_for_device_verification() {
    let root = std::env::var("HSPTERM_SEED_ROOT").expect("HSPTERM_SEED_ROOT");
    let password = std::env::var("HSPTERM_SEED_PASSWORD").expect("HSPTERM_SEED_PASSWORD");
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("seeder.vault");
    unlock(&path).await;
    add_host("Desktop host", "desktop-endpoint.invalid");
    add_host("Lab jump", "lab-jump.invalid");
    crate::api::with_vault(|v| {
        use hspterm_storage_sync::Repository;
        Repository::new(v)
            .rename_group("group-default", "生产环境".into())
            .map_err(|e| anyhow::anyhow!("{e:?}"))?;
        Ok(())
    })
    .unwrap();
    save_settings_with(&root, &password);
    let mut a = open_device().await;
    let state = sync_round(&mut a).await.unwrap();
    assert_eq!(state["phase"], "committed", "{state}");
    crate::configuration_sync::close(a.owner.clone())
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
    let dav = std::sync::Arc::new(new_dav());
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

// ===== One dataset behind several spellings of the WebDAV root =====
const SYNC_PASSWORD: &str = "probe-sync-password";

/// Save the target exactly as the settings form does: the object URL derived
/// from the typed root (`deriveWebDavObject` keeps a typed trailing slash) and
/// the v2 collection derived from the root's path only. `legacy_collection`
/// stores a pre-v2 dataset id the way an older version saved it. Returns the
/// stored collection.
fn save_root(root: &str, legacy_collection: Option<&str>, confirm: bool) -> String {
    crate::api::with_vault(|v| {
        let view = hspterm_storage_sync::cloud_sync::settings::load(v)?;
        let view: serde_json::Value = serde_json::to_value(&view)?;
        let base = if root.ends_with('/') {
            root.to_string()
        } else {
            format!("{root}/")
        };
        let proposal = json!({
            "vault_scope": view["vault_scope"],
            "revision": view["revision"],
            "target": {
                "enabled": true,
                "endpoint": format!("{base}hspterm/config.hspterm"),
                "collection": legacy_collection.unwrap_or("0123456789abcdef0123456789abcdef"),
                "authenticate": false,
                "timeout_seconds": 30,
                "proxy": null
            },
            "derive_collection": if legacy_collection.is_some() { None } else { Some(root) },
            "secrets": {
                "sync_password": SYNC_PASSWORD,
                "webdav": {"action": "remove"},
                "proxy": {"action": "remove"}
            },
            "confirm_target_change": confirm
        });
        let proposal: hspterm_storage_sync::cloud_sync::settings::Proposal =
            serde_json::from_str(&proposal.to_string())
                .map_err(|_| anyhow::anyhow!("bad proposal"))?;
        let saved = hspterm_storage_sync::cloud_sync::settings::save(v, proposal)?;
        Ok(saved
            .target
            .map(|target| target.collection)
            .unwrap_or_default())
    })
    .unwrap()
}
/// The pre-v2 dataset id: label + the FULL normalized root + password, so two
/// spellings of one root (domain vs intranet address) selected two datasets.
fn legacy_collection(root: &str) -> String {
    use sha2::{Digest, Sha256};
    let normalized = if root.ends_with('/') {
        root.to_string()
    } else {
        format!("{root}/")
    };
    let mut hash = Sha256::new();
    hash.update(b"HSPTerm collection v1\0");
    hash.update(normalized.as_bytes());
    hash.update([0]);
    hash.update(SYNC_PASSWORD.as_bytes());
    hash.finalize()
        .iter()
        .take(16)
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn fixture<T>(result: Result<T, impl std::fmt::Debug>) -> T {
    result.unwrap_or_else(|error| panic!("fixture failed: {error:?}"))
}
fn with_vault<T>(f: impl FnOnce(&mut hspterm_storage_sync::Vault) -> T) -> T {
    crate::api::with_vault(|vault| Ok(f(vault))).unwrap()
}
fn new_host(
    name: &str,
    address: &str,
    user: &str,
    auth: hspterm_storage_sync::AuthMethod,
) -> hspterm_storage_sync::HostRecord {
    let mut host =
        hspterm_storage_sync::HostRecord::new(name.into(), address.into(), user.into(), auth);
    host.note = format!("note {name}");
    host
}
fn save_host(
    host: hspterm_storage_sync::HostRecord,
    secret: &str,
) -> hspterm_storage_sync::HostRecord {
    with_vault(|vault| {
        use hspterm_storage_sync::{Credential, Repository};
        fixture(Repository::new(vault).save(
            host,
            Some(Credential {
                secret: secret.into(),
                passphrase: None,
            }),
        ))
    })
}
fn remember(host: &str, texts: &[&str]) {
    with_vault(|vault| {
        fixture(
            hspterm_storage_sync::command_history::HistoryRepository::new(vault)
                .record_qualified_batch(host, texts),
        )
    });
}
fn host_names() -> std::collections::BTreeMap<String, String> {
    with_vault(|vault| {
        use hspterm_storage_sync::Repository;
        fixture(Repository::new(vault).list())
            .into_iter()
            .map(|host| (host.name, host.address))
            .collect()
    })
}
fn raw_history() -> String {
    with_vault(|vault| {
        String::from_utf8_lossy(&vault.get("config-command-history-v1").unwrap().unwrap())
            .into_owned()
    })
}
fn identity_aliases() -> String {
    with_vault(|vault| {
        String::from_utf8_lossy(
            &vault
                .get("local-cloud-sync-host-identities-v1")
                .unwrap()
                .unwrap(),
        )
        .into_owned()
    })
}

/// One full round through the real driver must end committed without an error.
async fn expect_committed(label: &str, device: &mut Device, rounds: usize, direction: &str) {
    for round in 1..=rounds {
        let state = sync_round_toward(device, direction)
            .await
            .unwrap_or_else(|error| {
                panic!(
                    "{label} round {round} failed: {error} | status={}",
                    status(&device.owner)
                )
            });
        assert_eq!(
            state["phase"], "committed",
            "{label} round {round} did not commit: {state}"
        );
        assert!(
            state["error"].is_null(),
            "{label} round {round} reported an error: {state}"
        );
    }
}
async fn close(device: &mut Device) {
    crate::configuration_sync::close(device.owner.clone())
        .await
        .unwrap();
    device.operation = None;
}
async fn open_at(path: &std::path::Path) -> Device {
    unlock(path).await;
    open_device().await
}

/// Desktop A created the dataset (root spelled without a trailing slash) and
/// holds TWO entries for one server, both with command history. Desktop B is
/// the second desktop: its root is another spelling of the same collection and
/// its target was first saved by a pre-v2 version. The third vault is a fresh
/// device joining the dataset.
///
/// Root spellings are equivalent everywhere: the derived object URL never
/// grows a double slash, one MKCOL per device confirms the collection, the
/// same dataset is selected, and no device ever ends in `source_changed`.
async fn three_devices_one_dataset(
    root_a: &str,
    root_b: &str,
    root_c: &str,
    b_direction: &str,
    dav: Option<std::sync::Arc<Dav>>,
) {
    let dir = tempfile::tempdir().unwrap();
    let path_a = dir.path().join("device-a.vault");
    let path_b = dir.path().join("device-b.vault");
    let path_c = dir.path().join("device-c.vault");
    let commands = [
        "ls -la",
        "df -h",
        "uptime",
        "free -m",
        "systemctl status nginx",
        "cat /etc/hosts",
    ];

    // Desktop A: two entries for one server, both used, plus a second server.
    unlock(&path_a).await;
    let first = save_host(
        new_host(
            "prod-direct",
            "10.0.0.11",
            "root",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-1a",
    );
    let second = save_host(
        new_host(
            "prod-alias",
            "10.0.0.11",
            "root",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-1b",
    );
    let other = save_host(
        new_host(
            "db-2",
            "10.0.0.12",
            "dba",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-2",
    );
    remember(&first.id, &commands[..2]);
    remember(&second.id, &commands[2..4]);
    remember(&other.id, &commands[4..5]);
    let collection_a = save_root(root_a, None, false);
    let mut a = open_device().await;
    expect_committed("A", &mut a, 2, "local").await;
    // A's second round read its own publication and folded the duplicate entry.
    // The fold is remembered, so the next capture reproduces the acknowledged
    // history unit (it used to diverge and fail every later round).
    let first_exists = with_vault(|vault| {
        fixture(hspterm_storage_sync::Repository::new(vault).host(&first.id)).is_some()
    });
    let (folded, survivor) = if first_exists {
        (&second, &first)
    } else {
        (&first, &second)
    };
    assert!(
        identity_aliases().contains(&format!("\"{}\":\"{}\"", folded.id, survivor.id)),
        "the fold must be remembered as a host identity alias"
    );
    let survivor_name = host_names()
        .into_iter()
        .find(|(_, address)| address == "10.0.0.11")
        .map(|(name, _)| name)
        .unwrap();
    close(&mut a).await;

    // Desktop B: own content, and a target first saved with a pre-v2 dataset id.
    unlock(&path_b).await;
    let extra = save_host(
        new_host(
            "only-b",
            "10.0.9.9",
            "b",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-b",
    );
    remember(&extra.id, &commands[5..]);
    save_root(root_b, Some(&legacy_collection(root_b)), false);
    let collection_b = save_root(root_b, None, true);
    assert_eq!(
        collection_b, collection_a,
        "the root's spelling (host, trailing slash) never selects another dataset"
    );
    let mut b = open_at(&path_b).await;
    expect_committed("B", &mut b, 2, b_direction).await;
    close(&mut b).await;

    // A fresh device joins: adoption, no direction dialog, no failure.
    unlock(&path_c).await;
    assert_eq!(save_root(root_c, None, false), collection_a);
    let mut c = open_at(&path_c).await;
    expect_committed("C", &mut c, 3, b_direction).await;
    close(&mut c).await;

    // Every device syncs again after the others published. Before the fix,
    // A's next round failed in `prepare` with `source_changed` on every attempt.
    let mut a = open_at(&path_a).await;
    expect_committed("A again", &mut a, 3, "local").await;
    close(&mut a).await;
    let mut b = open_at(&path_b).await;
    expect_committed("B again", &mut b, 3, b_direction).await;
    close(&mut b).await;
    let mut c = open_at(&path_c).await;
    expect_committed("C again", &mut c, 2, b_direction).await;
    close(&mut c).await;

    // All three converged on one entry for the duplicated server, and no
    // command recorded on any device was lost.
    unlock(&path_a).await;
    let hosts_a = host_names();
    let history_a = raw_history();
    unlock(&path_b).await;
    let hosts_b = host_names();
    let history_b = raw_history();
    unlock(&path_c).await;
    let hosts_c = host_names();
    let history_c = raw_history();
    // A whole-direction choice is honored for the complete configuration:
    // "cloud overwrites local" replaces B's own entry, "local overwrites
    // cloud" replaces the cloud's (its previous version stays in the history
    // snapshots the dialog announces).
    let expected: std::collections::BTreeMap<String, String> = if b_direction == "remote" {
        [
            (survivor_name.clone(), "10.0.0.11".to_owned()),
            ("db-2".to_owned(), "10.0.0.12".to_owned()),
        ]
        .into_iter()
        .collect()
    } else {
        [("only-b".to_owned(), "10.0.9.9".to_owned())]
            .into_iter()
            .collect()
    };
    assert_eq!(hosts_a, expected, "desktop A");
    assert_eq!(hosts_b, expected, "desktop B");
    assert_eq!(hosts_c, expected, "the new device");
    for history in [&history_a, &history_b, &history_c] {
        for command in commands {
            assert!(history.contains(command), "history keeps {command}");
        }
    }

    // The object path is the same for every spelling of the root.
    if let Some(dav) = dav {
        let requests = dav.requests.lock().unwrap().clone();
        assert!(!requests.is_empty());
        for (method, target) in &requests {
            assert!(!target.contains("//"), "{method} {target}: doubled slash");
            match method.as_str() {
                "GET" | "PUT" => assert_eq!(target, "/dav/jia/hspterm/config.hspterm"),
                "MKCOL" => assert_eq!(target, "/dav/jia/hspterm"),
                other => panic!("unexpected {other} {target}"),
            }
        }
        assert_eq!(
            requests
                .iter()
                .filter(|(method, _)| method == "MKCOL")
                .count(),
            3,
            "one MKCOL per device, not one per round"
        );
    }
}
/// A = `http://localhost:PORT/dav/jia` (no trailing slash), B = the SAME host
/// and path WITH a trailing slash, the new device joins through B's spelling.
#[tokio::test]
async fn trailing_slash_of_the_root_never_splits_the_dataset_or_breaks_a_device() {
    let _guard = serial_guard().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    three_devices_one_dataset(
        &format!("http://localhost:{port}/dav/jia"),
        &format!("http://localhost:{port}/dav/jia/"),
        &format!("http://localhost:{port}/dav/jia/"),
        "remote",
        Some(state),
    )
    .await;
}

/// A = domain-style root without a trailing slash; B = the same collection
/// through the intranet address WITH a trailing slash (the user's second
/// desktop); the new device uses the intranet spelling too.
#[tokio::test]
async fn intranet_root_with_trailing_slash_converges_with_the_domain_root() {
    let _guard = serial_guard().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    three_devices_one_dataset(
        &format!("http://localhost:{port}/dav/jia"),
        &format!("http://127.0.0.1:{port}/dav/jia/"),
        &format!("http://127.0.0.1:{port}/dav/jia/"),
        "local",
        Some(state),
    )
    .await;
}

/// Real-server reproduction, opt-in:
/// `HSPTERM_REPRO_ROOTS="http://127.0.0.1:18080/dav/jia|http://127.0.0.1:18080/dav/jia/|http://127.0.0.1:18080/dav/jia/"`.
/// `validation/android-sync-2026-12-11/webdav_server.py --port 18080` serves it
/// and logs every request line for inspection.
#[tokio::test]
#[ignore = "needs a WebDAV server; set HSPTERM_REPRO_ROOTS to run"]
async fn external_webdav_three_devices_one_dataset() {
    let _guard = serial_guard().await;
    let roots: Vec<String> = std::env::var("HSPTERM_REPRO_ROOTS")
        .expect("HSPTERM_REPRO_ROOTS")
        .split('|')
        .map(str::to_owned)
        .collect();
    assert_eq!(roots.len(), 3, "three roots: A|B|C");
    three_devices_one_dataset(&roots[0], &roots[1], &roots[2], "remote", None).await;
}

// ===== A realistic dataset, a second desktop, a journal backlog, a stuck device and a fresh phone =====

fn save_bookmark(host: Option<&str>, path: &str) {
    with_vault(|vault| {
        use hspterm_storage_sync::bookmarks::{Bookmark, BookmarkRepository};
        fixture(BookmarkRepository::new(vault).save(Bookmark {
            id: String::new(),
            name: path.into(),
            path: path.into(),
            host_id: host.map(str::to_owned),
        }));
    });
}
fn bookmark_count() -> usize {
    with_vault(|vault| {
        vault
            .get("sftp-bookmarks-v1")
            .unwrap()
            .map(|raw| {
                let value: serde_json::Value = serde_json::from_slice(&raw).unwrap();
                value["items"].as_array().map(Vec::len).unwrap_or(0)
            })
            .unwrap_or(0)
    })
}
/// Formal host ids grouped by server address.
fn hosts_by_address() -> std::collections::BTreeMap<String, Vec<String>> {
    with_vault(|vault| {
        use hspterm_storage_sync::Repository;
        let mut map: std::collections::BTreeMap<String, Vec<String>> = Default::default();
        for host in fixture(Repository::new(vault).list()) {
            map.entry(host.address).or_default().push(host.id);
        }
        map
    })
}
fn one_host(address: &str) -> String {
    let hosts = hosts_by_address();
    assert_eq!(
        hosts[address].len(),
        1,
        "one entry for {address}: {hosts:?}"
    );
    hosts[address][0].clone()
}
/// Ids of the UNSAVED drafts the catalog lists (device-only data).
fn draft_ids() -> Vec<String> {
    with_vault(|vault| {
        let catalog: serde_json::Value =
            serde_json::from_slice(&vault.get("host-catalog-v1").unwrap().unwrap()).unwrap();
        catalog["drafts"]
            .as_array()
            .map(|drafts| {
                drafts
                    .iter()
                    .map(|id| id.as_str().unwrap().to_owned())
                    .collect()
            })
            .unwrap_or_default()
    })
}
/// An UNSAVED draft left in a group that was deleted afterwards
/// (`delete_group` moves formal hosts away but leaves drafts alone).
fn orphaned_draft() {
    with_vault(|vault| {
        use hspterm_storage_sync::{AuthMethod, HostDraft, HostRecord, Repository};
        let group = fixture(Repository::new(vault).create_group("已删除的分组".into()));
        let mut draft = HostRecord::new(
            "unsaved".into(),
            "10.0.0.99".into(),
            "draft".into(),
            AuthMethod::Password,
        );
        draft.group_id = group.id.clone();
        fixture(Repository::new(vault).save_draft(&HostDraft {
            host: draft,
            credential: None,
            proxy_credential: None,
        }));
        fixture(Repository::new(vault).delete_group(&group.id));
    });
}
/// A richer dataset than the fixtures: credentials, a jump route, an
/// authenticated proxy, bookmarks, renamed/extra groups, per-host and global
/// decorations, and every sync-eligible preference record.
fn realistic_creator_configuration(prod: &hspterm_storage_sync::HostRecord) {
    with_vault(|vault| {
        use hspterm_storage_sync::ssh_proxy::{ProxyCredential, ProxyKind};
        use hspterm_storage_sync::{
            AuthMethod, Credential, HostRecord, Repository, appearance, display_settings,
            file_open_settings, sftp_view_settings, ssh_proxy::ProxySettings, terminal_preferences,
            transfer_settings,
        };
        let jump = fixture(Repository::new(vault).save(
            HostRecord::new(
                "jump".into(),
                "10.0.0.12".into(),
                "ops".into(),
                AuthMethod::Password,
            ),
            Some(Credential {
                secret: "synthetic-pw-jump".into(),
                passphrase: None,
            }),
        ));
        let mut via_jump = HostRecord::new(
            "via-jump".into(),
            "10.0.0.13".into(),
            "deploy".into(),
            AuthMethod::Password,
        );
        via_jump.jump_host_id = Some(jump.id.clone());
        fixture(Repository::new(vault).save(
            via_jump,
            Some(Credential {
                secret: "synthetic-pw-via".into(),
                passphrase: None,
            }),
        ));
        let mut proxied = HostRecord::new(
            "proxied".into(),
            "10.0.0.14".into(),
            "dev".into(),
            AuthMethod::Password,
        );
        proxied.proxy = Some(ProxySettings {
            kind: ProxyKind::HttpConnect,
            address: "10.0.0.1".into(),
            port: 3128,
            authenticate: true,
            enabled: true,
        });
        fixture(Repository::new(vault).save_with_proxy(
            proxied,
            Some(Credential {
                secret: "synthetic-pw-proxied".into(),
                passphrase: None,
            }),
            Some(ProxyCredential {
                username: "proxyuser".into(),
                password: "synthetic-proxy-secret".into(),
            }),
        ));
        let lab = fixture(Repository::new(vault).create_group("实验".into()));
        let mut lab_host = fixture(Repository::new(vault).save(
            HostRecord::new(
                "lab".into(),
                "10.0.0.15".into(),
                "lab".into(),
                AuthMethod::Password,
            ),
            Some(Credential {
                secret: "synthetic-pw-lab".into(),
                passphrase: None,
            }),
        ));
        lab_host.group_id = lab.id.clone();
        fixture(Repository::new(vault).save(lab_host, None));
        fixture(Repository::new(vault).rename_group("group-default", "生产环境".into()));
        fixture(display_settings::DisplaySettings::save(
            vault,
            Some(&prod.id),
            0,
            Some(Default::default()),
        ));
        fixture(display_settings::DisplaySettings::save(
            vault,
            None,
            0,
            Some(Default::default()),
        ));
        fixture(
            transfer_settings::TransferSettings {
                concurrency: 6,
                ..Default::default()
            }
            .save(vault),
        );
        let view = fixture(sftp_view_settings::load(vault));
        fixture(sftp_view_settings::save(
            vault,
            sftp_view_settings::Proposal {
                vault_scope: view.vault_scope,
                revision: view.revision,
                settings: sftp_view_settings::Settings {
                    folders_first: true,
                    show_hidden: true,
                    compact: false,
                    restore_last_directory: false,
                },
            },
        ));
        let appearance = fixture(appearance::load(vault));
        fixture(appearance::save(
            vault,
            &appearance.vault_scope,
            &appearance.revision,
            appearance::Theme::Dark,
        ));
        let preferences = fixture(terminal_preferences::load(vault));
        fixture(terminal_preferences::save(
            vault,
            &preferences.vault_scope,
            &preferences.revision,
            terminal_preferences::Settings {
                history_lines: 50_000,
                cursor_blink: true,
                ..Default::default()
            },
        ));
        fixture(
            file_open_settings::FileOpenSettings {
                confirmation_mib: 250,
                ..Default::default()
            }
            .save(vault),
        );
    });
}
fn journal_edit(edit: impl FnOnce(&mut serde_json::Value)) {
    with_vault(|vault| {
        let mut journal: serde_json::Value =
            serde_json::from_slice(&vault.get("local-cloud-sync-mutations-v1").unwrap().unwrap())
                .unwrap();
        edit(&mut journal);
        vault
            .put(
                "local-cloud-sync-mutations-v1",
                &serde_json::to_vec(&journal).unwrap(),
            )
            .unwrap();
    });
}
/// The journal loses its pending stamps without any journal write, as an
/// older apply did when it materialized a unit in this device's own form.
fn lose_pending_stamps() {
    journal_edit(|journal| journal["pending"] = serde_json::json!({}));
}
/// The journal is rebased under another actor than the ledger (an interrupted
/// target switch): the driver must report it, never paper over it.
fn break_journal_actor() {
    journal_edit(|journal| {
        journal["actor"] = serde_json::json!("cccccccccccccccccccccccccccccccc")
    });
}
fn restore_journal_actor() {
    let actor = with_vault(|vault| {
        let ledger: serde_json::Value =
            serde_json::from_slice(&vault.get("local-cloud-sync-ledger-v1").unwrap().unwrap())
                .unwrap();
        ledger["actor"].clone()
    });
    journal_edit(move |journal| journal["actor"] = actor);
}

/// The reported deployment, end to end, through the real driver against one
/// WebDAV dataset: the creator (domain root), a second desktop (intranet
/// root + trailing slash) that first adopts and then adds its own hosts —
/// one of them a second entry for the creator's server — plus an orphaned
/// draft, a fresh phone, a journal backlog left by failed rounds, and a
/// device whose ledger acknowledges a form it does not hold. Every round must
/// converge, every failure must carry its structured cause, and nothing any
/// device recorded may be lost.
async fn realistic_dataset_round_trips(
    root_a: &str,
    root_b: &str,
    root_phone: &str,
    dav: Option<std::sync::Arc<Dav>>,
) {
    let addresses = [
        "10.0.0.11",
        "10.0.0.12",
        "10.0.0.13",
        "10.0.0.14",
        "10.0.0.15",
        "10.0.0.21",
    ];
    let commands = [
        "ls -la",
        "df -h",
        "uptime",
        "free -m",
        "systemctl status nginx",
        "cat /etc/hosts",
        "git status --short",
    ];
    let dir = tempfile::tempdir().unwrap();
    let path_a = dir.path().join("creator-a.vault");
    let path_b = dir.path().join("desktop-b.vault");
    let path_phone = dir.path().join("phone.vault");

    // --- A: the creator, a domain root without a trailing slash ---
    unlock(&path_a).await;
    let prod = save_host(
        new_host(
            "prod",
            "10.0.0.11",
            "root",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-prod",
    );
    realistic_creator_configuration(&prod);
    remember(&prod.id, &commands[..3]);
    save_bookmark(Some(&prod.id), "/var/log");
    let collection = save_root(root_a, None, false);
    let mut a = open_device().await;
    expect_committed("A", &mut a, 2, "local").await;
    close(&mut a).await;

    // --- B: the second desktop, intranet root WITH a trailing slash, first
    // contact: it adopts the cloud wholesale ---
    unlock(&path_b).await;
    assert_eq!(save_root(root_b, None, false), collection);
    let mut b = open_at(&path_b).await;
    expect_committed("B adopt", &mut b, 2, "local").await;
    assert_eq!(hosts_by_address().len(), 5, "A's servers arrived");
    close(&mut b).await;

    // B then records its own content: a laptop, a second entry for the
    // creator's server (one cloud identity), bookmarks and history, and an
    // unsaved draft in a deleted group (used to fail EVERY later apply).
    let laptop = save_host(
        new_host(
            "laptop",
            "10.0.0.21",
            "me",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-laptop",
    );
    let alias = save_host(
        new_host(
            "prod-alias",
            "10.0.0.11",
            "root",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-alias",
    );
    remember(&laptop.id, &commands[3..5]);
    remember(&alias.id, &commands[5..6]);
    save_bookmark(Some(&laptop.id), "/home/me");
    orphaned_draft();
    let drafts_b = draft_ids();
    assert_eq!(drafts_b.len(), 1);
    let mut b = open_at(&path_b).await;
    expect_committed("B own content", &mut b, 3, "local").await;
    let hosts_b = hosts_by_address();
    for address in addresses {
        assert_eq!(
            hosts_b[address].len(),
            1,
            "B: one entry for {address}: {hosts_b:?}"
        );
    }
    assert_eq!(
        draft_ids(),
        drafts_b,
        "the draft is device-only and untouched"
    );
    close(&mut b).await;
    let _ = alias;
    let _ = prod;

    // --- A changes the duplicated server's entry and publishes; B pulls it.
    // Which entry keeps that server depends on the random ids; the fold is
    // the same on every device.
    unlock(&path_a).await;
    let prod_a = one_host("10.0.0.11");
    edit_host_note(&prod_a, "rotated on A");
    remember(&prod_a, &commands[6..]);
    save_bookmark(None, "/srv/shared");
    let mut a2 = open_at(&path_a).await;
    expect_committed("A", &mut a2, 2, "local").await;
    close(&mut a2).await;
    let mut b2 = open_at(&path_b).await;
    expect_committed("B", &mut b2, 2, "local").await;
    let prod_b = one_host("10.0.0.11");
    assert_eq!(prod_a, prod_b, "all devices keep the same cloud identity");
    assert_eq!(host_note(&prod_b), "rotated on A");
    assert!(raw_history().contains("git status --short"));
    assert_eq!(bookmark_count(), 3);
    close(&mut b2).await;

    // --- B: several failed rounds leave a journal backlog ---
    let mut b3 = open_at(&path_b).await;
    if let Some(dav) = &dav {
        dav.blackhole
            .store(true, std::sync::atomic::Ordering::Release);
    }
    for attempt in 0..3 {
        edit_host_note(&laptop.id, &format!("edit {attempt} during failures"));
        let _ = sync_round(&mut b3).await;
        let failed = status(&b3.owner);
        assert_eq!(failed["phase"], "failed", "round {attempt}: {failed}");
        assert_eq!(failed["write_unknown"], true, "round {attempt}: {failed}");
        // The status names the step, the error and the transport outcome.
        let detail = &failed["detail"];
        assert_eq!(detail["stage"], "confirm.publish", "{failed}");
        assert_eq!(detail["error"], "TransportError::WriteUnknown", "{failed}");
        assert_eq!(detail["http"]["method"], "PUT", "{failed}");
        assert_eq!(detail["http"]["etag"], "not_applicable", "{failed}");
        assert!(
            detail["http"]["failure"].is_string(),
            "the transport failure class is named: {failed}"
        );
        assert_eq!(detail["first_contact"], false, "{failed}");
        assert_eq!(detail["derivation"], "v2", "{failed}");
        assert_eq!(detail["ledger"], true, "{failed}");
    }
    let log = crate::run_log::export();
    let failure_lines: Vec<&str> = log
        .lines()
        .filter(|line| line.contains("status=write_unknown kind=webdav.write_unknown"))
        .collect();
    assert_eq!(failure_lines.len(), 3, "one line per failed round: {log}");
    for line in failure_lines {
        assert!(line.contains("stage=confirm.publish"), "{line}");
        assert!(
            line.contains("error=TransportError::WriteUnknown"),
            "{line}"
        );
        assert!(line.contains("first_contact=no"), "{line}");
        assert!(line.contains("derivation=v2"), "{line}");
        assert!(
            line.contains("http=PUT:status=-,etag=n/a,failure="),
            "{line}"
        );
    }
    if let Some(dav) = &dav {
        dav.blackhole
            .store(false, std::sync::atomic::Ordering::Release);
    }
    // The backlog converges: the last local edit lands, the earlier ones were
    // superseded, nothing else moved.
    expect_committed("B backlog", &mut b3, 1, "local").await;
    assert_eq!(host_note(&laptop.id), "edit 2 during failures");
    assert_eq!(host_note(&prod_b), "rotated on A");
    close(&mut b3).await;
    let mut a3 = open_at(&path_a).await;
    expect_committed("A", &mut a3, 2, "local").await;
    assert_eq!(host_note(&laptop.id), "edit 2 during failures");
    close(&mut a3).await;

    // --- a fresh phone adopts the whole dataset (first contact), carrying
    // an unsaved draft in a deleted group ---
    unlock(&path_phone).await;
    orphaned_draft();
    assert_eq!(save_root(root_phone, None, false), collection);
    let mut c = open_at(&path_phone).await;
    expect_committed("C adopt", &mut c, 3, "local").await;
    let hosts_c = hosts_by_address();
    for address in addresses {
        assert_eq!(hosts_c[address].len(), 1, "the phone must hold {address}");
    }
    assert_eq!(draft_ids().len(), 1);
    assert_eq!(bookmark_count(), 3);
    close(&mut c).await;

    // --- B's ledger acknowledges a form it does not hold, with no stamp ---
    // (an older apply, or a configuration restored under a newer ledger).
    // Every prepare used to fail with source_changed, forever.
    let mut b4 = open_at(&path_b).await;
    edit_host_note(&prod_b, "unjournaled on B");
    lose_pending_stamps();
    expect_committed("B recover", &mut b4, 2, "local").await;
    assert_eq!(host_note(&prod_b), "unjournaled on B");
    assert!(
        crate::run_log::export().contains("recovered_unstamped units=1 kinds=host:1"),
        "the repair must be visible in the run log"
    );
    close(&mut b4).await;
    let mut a4 = open_at(&path_a).await;
    expect_committed("A", &mut a4, 2, "local").await;
    assert_eq!(host_note(&prod_a), "unjournaled on B");
    close(&mut a4).await;
    let mut c2 = open_at(&path_phone).await;
    expect_committed("C", &mut c2, 2, "local").await;
    assert_eq!(host_note(&prod_a), "unjournaled on B");
    close(&mut c2).await;

    // --- a failure the driver must not repair names its cause ---
    let mut b5 = open_at(&path_b).await;
    break_journal_actor();
    let owner = b5.owner.clone();
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    assert!(
        crate::configuration_sync::prepare(owner.clone(), operation.clone())
            .await
            .is_err()
    );
    let failed = status(&b5.owner);
    assert_eq!(failed["error"], "source_changed", "{failed}");
    let detail = &failed["detail"];
    assert_eq!(detail["stage"], "prepare.baseline", "{failed}");
    assert_eq!(detail["reason"], "baseline.journal_actor", "{failed}");
    assert_eq!(detail["error"], "SyncError::Changed", "{failed}");
    assert_eq!(detail["first_contact"], false, "{failed}");
    assert_eq!(detail["derivation"], "v2", "{failed}");
    assert_eq!(detail["ledger"], true, "{failed}");
    let log = crate::run_log::export();
    let source_changed: Vec<&str> = log
        .lines()
        .filter(|line| line.contains("status=source_changed kind=sync.changed"))
        .collect();
    assert!(
        source_changed.iter().any(|line| {
            line.contains(
                "stage=prepare.baseline reason=baseline.journal_actor error=SyncError::Changed",
            ) && line.contains("first_contact=no")
                && line.contains("derivation=v2")
        }),
        "the run log must carry the structured cause: {log}"
    );
    // Diagnostics never carry an address, a user name, a credential, a group
    // name, a bookmark path or a command.
    for secret in [
        "10.0.0.",
        "synthetic-pw",
        "synthetic-proxy-secret",
        "proxyuser",
        "生产环境",
        "/var/log",
        "git status",
    ] {
        for line in log
            .lines()
            .filter(|line| line.contains("configuration_sync:"))
        {
            assert!(!line.contains(secret), "{secret} leaked into: {line}");
        }
    }
    restore_journal_actor();
    expect_committed("B after repair", &mut b5, 1, "local").await;
    close(&mut b5).await;

    // --- everything recorded on any device survived everywhere ---
    let mut history = Vec::new();
    let mut host_sets = Vec::new();
    for path in [&path_a, &path_b, &path_phone] {
        unlock(path).await;
        history.push(raw_history());
        host_sets.push(hosts_by_address());
    }
    for (label, text) in ["A", "B", "C"].iter().zip(&history) {
        for command in commands {
            assert!(text.contains(command), "{label} lost {command}");
        }
    }
    for (label, hosts) in ["A", "B", "C"].iter().zip(&host_sets) {
        assert_eq!(hosts.len(), 6, "{label}: {hosts:?}");
        for address in addresses {
            assert_eq!(hosts[address].len(), 1, "{label}: {hosts:?}");
        }
    }

    if let Some(dav) = dav {
        let requests = dav.requests.lock().unwrap().clone();
        assert_eq!(
            requests
                .iter()
                .filter(|(method, _)| method == "MKCOL")
                .count(),
            3,
            "one MKCOL per device"
        );
    }
}

#[tokio::test]
async fn realistic_dataset_converges_and_failures_name_their_cause() {
    let _guard = serial_guard().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    realistic_dataset_round_trips(
        &format!("http://localhost:{port}/dav/jia"),
        &format!("http://127.0.0.1:{port}/dav/jia/"),
        &format!("http://127.0.0.1:{port}/dav/jia"),
        Some(state),
    )
    .await;
}

/// Real-server reproduction (the bundled Python WebDAV server,
/// `validation/android-sync-2026-12-11/webdav_server.py --port 18080`), opt-in:
/// `HSPTERM_REPRO_ROOTS="http://127.0.0.1:18080/dav/jia|http://127.0.0.1:18080/dav/jia/|http://127.0.0.1:18080/dav/jia/"`.
#[tokio::test]
#[ignore = "needs a WebDAV server; set HSPTERM_REPRO_ROOTS to run"]
async fn external_webdav_realistic_dataset_round_trips() {
    let _guard = serial_guard().await;
    let roots: Vec<String> = std::env::var("HSPTERM_REPRO_ROOTS")
        .expect("HSPTERM_REPRO_ROOTS")
        .split('|')
        .map(str::to_owned)
        .collect();
    assert_eq!(roots.len(), 3, "three roots: A|B|C");
    realistic_dataset_round_trips(&roots[0], &roots[1], &roots[2], None).await;
}

/// The Android-shaped environment: the vault lives in the application's
/// private directory while the process temporary directory does not exist
/// (Android's `std::env::temp_dir()` falls back to `/data/local/tmp`, which
/// the application cannot write). The whole sync chain — prepare, publish,
/// apply, commit — must not depend on it. Opt-in:
/// `TMPDIR=/data/local/tmp SQLITE_TMPDIR=/data/local/tmp HSPTERM_VAULT_DIR=<writable dir> cargo test ... -- --ignored`.
#[tokio::test]
#[ignore = "needs HSPTERM_VAULT_DIR and an unusable TMPDIR to run"]
async fn android_shaped_unusable_temporary_directory_round_trips() {
    let _guard = serial_guard().await;
    let vault_dir = std::env::var("HSPTERM_VAULT_DIR").expect("HSPTERM_VAULT_DIR");
    let temp = std::env::temp_dir();
    let writable = tempfile::Builder::new()
        .prefix("hspterm-android-shape-probe")
        .tempfile_in(&temp)
        .is_ok();
    assert!(
        !writable,
        "run with an unusable TMPDIR ({} is writable)",
        temp.display()
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    let dir = std::path::PathBuf::from(vault_dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path_a = dir.join("creator-a.vault");
    let path_phone = dir.join("phone.vault");
    for path in [&path_a, &path_phone] {
        let _ = std::fs::remove_file(path);
    }
    let root = format!("http://127.0.0.1:{port}/dav/jia/");
    unlock(&path_a).await;
    let prod = save_host(
        new_host(
            "prod",
            "10.0.0.11",
            "root",
            hspterm_storage_sync::AuthMethod::Password,
        ),
        "synthetic-pw-prod",
    );
    realistic_creator_configuration(&prod);
    remember(&prod.id, &["ls -la"]);
    save_bookmark(Some(&prod.id), "/var/log");
    save_root(&root, None, false);
    let mut a = open_device().await;
    expect_committed("A", &mut a, 2, "local").await;
    close(&mut a).await;
    // The phone-shaped vault: fresh, an orphaned draft, adopting the cloud.
    unlock(&path_phone).await;
    orphaned_draft();
    save_root(&root, None, false);
    let mut c = open_at(&path_phone).await;
    expect_committed("C adopt (android-shaped)", &mut c, 3, "local").await;
    assert!(hosts_by_address().contains_key("10.0.0.14"));
    // ... and a full publish/apply round of its own.
    edit_host_note(&prod.id, "edited on the phone");
    remember(&prod.id, &["df -h"]);
    expect_committed("C publish (android-shaped)", &mut c, 2, "local").await;
    assert_eq!(host_note(&prod.id), "edited on the phone");
    close(&mut c).await;
    let _ = std::fs::remove_dir_all(&dir);
}

// ===== A WebDAV behind a proxy or tunnel that strips validators =====

/// The validator this device's ledger recorded for the cloud object, as the
/// server spells it (a stored server ETag is quoted in the ledger).
fn ledger_validator() -> Option<String> {
    with_vault(|vault| {
        let ledger: serde_json::Value = serde_json::from_slice(
            &vault
                .get("local-cloud-sync-ledger-v1")
                .unwrap()
                .expect("a ledger"),
        )
        .unwrap();
        ledger["etag"]
            .as_str()
            .map(|value| value.trim_matches('"').to_owned())
    })
}
fn host_present(host: &str) -> bool {
    with_vault(|vault| {
        use hspterm_storage_sync::Repository;
        fixture(Repository::new(vault).host(host)).is_some()
    })
}
/// Methods of the last [count] requests the server received, oldest first.
fn tail(state: &std::sync::Arc<Dav>, count: usize) -> Vec<String> {
    let requests = state.requests.lock().unwrap().clone();
    requests
        .iter()
        .rev()
        .take(count)
        .rev()
        .map(|(method, _)| method.clone())
        .collect()
}
/// Methods of the requests received since the server saw [mark] requests.
fn since(state: &std::sync::Arc<Dav>, mark: usize) -> Vec<String> {
    state.requests.lock().unwrap()[mark..]
        .iter()
        .map(|(method, _)| method.clone())
        .collect()
}
async fn prepare_review(owner: &str, operation: &str) -> serde_json::Value {
    serde_json::from_str(
        &crate::configuration_sync::prepare(owner.to_owned(), operation.to_owned())
            .await
            .unwrap(),
    )
    .unwrap()
}
/// The controller's auto-confirm of consent-free reviews, until the
/// operation leaves the review phase.
async fn finish_review(
    owner: &str,
    operation: &str,
    mut state: serde_json::Value,
) -> serde_json::Value {
    for _ in 0..6 {
        assert_eq!(state["phase"], "review", "{state}");
        let token = state["review"]["token"].as_str().unwrap().to_owned();
        state = serde_json::from_str(
            &crate::configuration_sync::confirm(owner.to_owned(), operation.to_owned(), token)
                .await
                .unwrap(),
        )
        .unwrap();
        if state["phase"] != "review" {
            return state;
        }
    }
    panic!("the review never settled: {state}");
}

/// The reported deployment, end to end through the real driver: a reverse
/// proxy strips the ETag from every successful PUT (GET keeps its own). The
/// first publication and every later one are confirmed by the read-back —
/// never `write_unknown` again — and the ledger keeps the ETag the verifying
/// GET returned.
#[tokio::test]
async fn put_responses_without_an_etag_are_confirmed_by_read_back() {
    let _guard = serial_guard().await;
    crate::run_log::clear();
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(new_dav());
    state.strip.store(1, std::sync::atomic::Ordering::Release);
    tokio::spawn(serve(listener, state.clone()));
    let path_a = dir.path().join("creator.vault");
    let path_b = dir.path().join("phone.vault");
    unlock(&path_a).await;
    add_host("Creator host", "creator-endpoint.invalid");
    save_settings(&root);
    let mut a = open_device().await;
    // First contact: the PUT is answered 201 without an ETag.
    let first = sync_round(&mut a)
        .await
        .unwrap_or_else(|e| panic!("A first: {e}"));
    assert_eq!(first["phase"], "committed", "{first}");
    assert_eq!(first["remote_published"], true, "{first}");
    assert_eq!(first["write_unknown"], false, "{first}");
    // MKCOL, the 404, the PUT, then the GET that verified the published bytes.
    assert_eq!(tail(&state, 4), ["MKCOL", "GET", "PUT", "GET"]);
    assert_eq!(*state.preconditions.lock().unwrap(), ["create"]);
    let cloud = state.store.lock().unwrap().clone().unwrap();
    assert_eq!(
        ledger_validator().as_deref(),
        Some(cloud.0.as_str()),
        "the ledger keeps the ETag the verifying GET returned"
    );
    close(&mut a).await;

    unlock(&path_b).await;
    let host_b = add_host("Phone host", "phone-endpoint.invalid");
    save_settings(&root);
    let mut b = open_at(&path_b).await;
    // The phone keeps its own host and publishes the union; the same
    // stripped answer confirms it.
    let joined = sync_round_toward(&mut b, "local")
        .await
        .unwrap_or_else(|e| panic!("B join: {e}"));
    assert_eq!(joined["phase"], "committed", "{joined}");
    assert_eq!(joined["remote_published"], true, "{joined}");
    assert_eq!(joined["write_unknown"], false, "{joined}");
    assert_eq!(*state.preconditions.lock().unwrap(), ["create", "match"]);
    let cloud = state.store.lock().unwrap().clone().unwrap();
    assert_eq!(
        ledger_validator().as_deref(),
        Some(cloud.0.as_str()),
        "the ledger keeps the ETag the verifying GET returned"
    );
    // An idle round publishes nothing; an edit publishes through the
    // read-back again.
    let idle = sync_round(&mut b).await.unwrap();
    assert_eq!(idle["remote_published"], false, "{idle}");
    edit_host_note(&host_b, "edited on the phone");
    let edited = sync_round(&mut b)
        .await
        .unwrap_or_else(|e| panic!("B edit: {e}"));
    assert_eq!(edited["phase"], "committed", "{edited}");
    assert_eq!(edited["remote_published"], true, "{edited}");
    assert_eq!(edited["write_unknown"], false, "{edited}");
    assert_eq!(tail(&state, 3), ["GET", "PUT", "GET"]);
    assert_eq!(
        *state.preconditions.lock().unwrap(),
        ["create", "match", "match"]
    );
    close(&mut b).await;

    // The creator pulls the phone's host and edit through the same path.
    unlock(&path_a).await;
    let mut a = open_at(&path_a).await;
    expect_committed("A again", &mut a, 1, "local").await;
    assert!(host_present(&host_b));
    assert_eq!(host_note(&host_b), "edited on the phone");
    close(&mut a).await;
    assert!(
        !crate::run_log::export().contains("write_unknown"),
        "{}",
        crate::run_log::export()
    );
    crate::run_log::clear();
}

/// A server that returns no validator at all (no ETag on PUT or GET, no
/// Last-Modified; conditional headers unevaluated), through the real driver.
/// A fresh device adopts; a local edit publishes as GET-compare, PUT,
/// GET-verify; and another device's write that lands either before the
/// comparison or right after this device's own is reported as the remote
/// race and merged on the retry — never overwritten, never `write_unknown`.
#[tokio::test]
async fn no_validator_server_converges_and_never_overwrites_another_device() {
    let _guard = serial_guard().await;
    crate::run_log::clear();
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    let path_creator = dir.path().join("creator.vault");
    let path_phone = dir.path().join("phone.vault");
    let path_other = dir.path().join("other.vault");
    unlock(&path_creator).await;
    let shared = add_host("Creator host", "creator-endpoint.invalid");
    save_settings(&root);
    let mut creator = open_device().await;
    expect_committed("Creator", &mut creator, 1, "local").await;
    close(&mut creator).await;
    let original = state.store.lock().unwrap().clone();
    // From here on the server strips every validator.
    state.strip.store(2, std::sync::atomic::Ordering::Release);

    // A fresh phone adopts the cloud and records the content validator.
    let mut phone = open_at(&path_phone).await;
    save_settings(&root);
    expect_committed("Phone adopt", &mut phone, 1, "local").await;
    assert!(
        ledger_validator().unwrap().starts_with("hspterm-sha256:"),
        "the ledger must record a content validator"
    );
    assert_eq!(state.store.lock().unwrap().clone(), original);
    // Its own edit publishes as compare, write, verify — with no If-Match.
    state.preconditions.lock().unwrap().clear();
    edit_host_note(&shared, "edited on the phone");
    let published = sync_round(&mut phone)
        .await
        .unwrap_or_else(|e| panic!("Phone publish: {e}"));
    assert_eq!(published["phase"], "committed", "{published}");
    assert_eq!(published["remote_published"], true, "{published}");
    assert_eq!(published["write_unknown"], false, "{published}");
    assert_eq!(*state.preconditions.lock().unwrap(), ["none"]);
    assert_eq!(tail(&state, 3), ["GET", "PUT", "GET"]);
    let phone_bytes = state.store.lock().unwrap().clone();
    assert_ne!(phone_bytes, original, "the phone's edit reached the cloud");
    let idle = sync_round(&mut phone).await.unwrap();
    assert_eq!(idle["remote_published"], false, "{idle}");
    assert_eq!(*state.preconditions.lock().unwrap(), ["none"]);
    close(&mut phone).await;

    // Another device modified the dataset in the meantime, on top of the
    // phone's last publication. Its write is produced by a real third vault,
    // so it is a valid document this device has never seen.
    let mut other = open_at(&path_other).await;
    save_settings(&root);
    expect_committed("Other adopt", &mut other, 1, "local").await;
    let other_host = add_host("Other host", "other-endpoint.invalid");
    expect_committed("Other publish", &mut other, 2, "local").await;
    let foreign = state.store.lock().unwrap().clone();
    close(&mut other).await;
    // The phone's next exchange starts from its own publication again.
    *state.store.lock().unwrap() = phone_bytes.clone();

    // Race 1: that write lands between the phone's read and its comparison.
    let mut phone = open_at(&path_phone).await;
    save_settings(&root);
    edit_host_note(&shared, "second phone edit");
    let owner = phone.owner.clone();
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    let review = prepare_review(&owner, &operation).await;
    assert_eq!(review["phase"], "review", "{review}");
    assert!(
        review["review"]["summary"]["diverged"]
            .as_array()
            .unwrap()
            .is_empty(),
        "{review}"
    );
    let mark = state.requests.lock().unwrap().len();
    // The comparison GET is parked; meanwhile the other device's object
    // replaces the one this publication was merged on.
    state.park.store(1, std::sync::atomic::Ordering::Release);
    let token = review["review"]["token"].as_str().unwrap().to_owned();
    let confirming = tokio::spawn({
        let (owner, operation) = (owner.clone(), operation.clone());
        async move { crate::configuration_sync::confirm(owner, operation, token).await }
    });
    tokio::time::timeout(Duration::from_secs(30), state.parked.notified())
        .await
        .unwrap();
    *state.store.lock().unwrap() = foreign.clone();
    state.release.notify_one();
    let after: serde_json::Value =
        serde_json::from_str(&confirming.await.unwrap().unwrap()).unwrap();
    assert_eq!(after["phase"], "review", "{after}");
    assert!(after["error"].is_null(), "{after}");
    // The comparison refused the publication before any PUT was sent; the
    // driver re-read the moved object and re-merged it for review.
    assert_eq!(since(&state, mark), ["GET", "GET"]);
    let settled = finish_review(&owner, &operation, after).await;
    assert_eq!(settled["phase"], "committed", "{settled}");
    assert_eq!(settled["write_unknown"], false, "{settled}");
    assert!(
        host_present(&other_host),
        "the other device's write survives"
    );
    assert_eq!(host_note(&shared), "second phone edit");
    assert!(
        ledger_validator().unwrap().starts_with("hspterm-sha256:"),
        "a stripped server still records a content validator"
    );
    close(&mut phone).await;

    // Race 2: a later write by the other device lands right after the
    // phone's own PUT. It is built the same way, on top of the current cloud.
    let current = state.store.lock().unwrap().clone();
    let mut other = open_at(&path_other).await;
    save_settings(&root);
    expect_committed("Other pull", &mut other, 1, "local").await;
    let later_host = add_host("Later host", "later-endpoint.invalid");
    expect_committed("Other publish", &mut other, 2, "local").await;
    let later = state.store.lock().unwrap().clone();
    close(&mut other).await;
    *state.store.lock().unwrap() = current.clone();

    let mut phone = open_at(&path_phone).await;
    save_settings(&root);
    edit_host_note(&shared, "third phone edit");
    let owner = phone.owner.clone();
    let operation = crate::configuration_sync::reserve(&owner).unwrap();
    let review = prepare_review(&owner, &operation).await;
    assert_eq!(review["phase"], "review", "{review}");
    let mark = state.requests.lock().unwrap().len();
    // The comparison passes and the write lands; the verifying GET is parked
    // and the other device's object replaces the published bytes.
    state.park.store(2, std::sync::atomic::Ordering::Release);
    let token = review["review"]["token"].as_str().unwrap().to_owned();
    let confirming = tokio::spawn({
        let (owner, operation) = (owner.clone(), operation.clone());
        async move { crate::configuration_sync::confirm(owner, operation, token).await }
    });
    tokio::time::timeout(Duration::from_secs(30), state.parked.notified())
        .await
        .unwrap();
    assert_eq!(since(&state, mark), ["GET", "PUT", "GET"]);
    *state.store.lock().unwrap() = later.clone();
    state.release.notify_one();
    let after: serde_json::Value =
        serde_json::from_str(&confirming.await.unwrap().unwrap()).unwrap();
    assert_eq!(after["phase"], "review", "{after}");
    assert!(after["error"].is_null(), "{after}");
    // Comparison, write, read-back, then the re-read of the moved object.
    assert_eq!(since(&state, mark), ["GET", "PUT", "GET", "GET"]);
    let settled = finish_review(&owner, &operation, after).await;
    assert_eq!(settled["phase"], "committed", "{settled}");
    assert_eq!(settled["write_unknown"], false, "{settled}");
    assert_eq!(host_note(&shared), "third phone edit");
    assert!(host_present(&other_host));
    assert!(host_present(&later_host), "the later write survives");
    close(&mut phone).await;

    // The creator pulls everything: nothing any device recorded was lost.
    unlock(&path_creator).await;
    let mut creator = open_device().await;
    expect_committed("Creator again", &mut creator, 1, "local").await;
    assert_eq!(host_note(&shared), "third phone edit");
    assert!(host_present(&other_host));
    assert!(host_present(&later_host));
    close(&mut creator).await;
    // Every write of the stripped phase was an unconditional PUT, each one
    // guarded by a comparison read and verified by a read-back.
    assert!(
        state
            .preconditions
            .lock()
            .unwrap()
            .iter()
            .all(|value| *value == "none")
    );
    assert!(
        !crate::run_log::export().contains("write_unknown"),
        "{}",
        crate::run_log::export()
    );
    crate::run_log::clear();
}

/// The cloud OBJECT is what the devices could not open (two of them, with
/// independent ledgers and the same derivation, failed at the same step).
/// Through the REAL driver and server: an object sealed for another
/// password's collection, a truncated object and a server error page stored
/// in place of the object are each reported with their reason and the
/// object's size and shape in the status detail and the run log, and with a
/// summary that names the cause instead of a blanket "password or data
/// version mismatch". The explicit recovery — replace the cloud with this
/// device's configuration, under the validator of the bytes that were read —
/// commits locally untouched, and the other device then reads the new object
/// and merges its own content against it. A readable object is never
/// replaced: the same operation hands back the ordinary review.
#[tokio::test]
async fn unreadable_cloud_object_is_classified_and_replace_cloud_recovers() {
    let _guard = serial_guard().await;
    crate::run_log::clear();
    let dir = tempfile::tempdir().unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let root = format!("http://127.0.0.1:{port}/dav/");
    let state = std::sync::Arc::new(new_dav());
    tokio::spawn(serve(listener, state.clone()));
    let path_a = dir.path().join("device-a.vault");
    let path_b = dir.path().join("device-b.vault");
    unlock(&path_a).await;
    let host_a = add_host("A host", "a-endpoint.invalid");
    edit_host_note(&host_a, "kept through the replace");
    // An object another password derived (the same address, another dataset),
    // sealed before this device has a journal of its own.
    let foreign = with_vault(|v| {
        use hspterm_storage_sync::cloud_sync::Document;
        Document::empty("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
            .unwrap()
            .capture(v, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", now_ms())
            .unwrap()
            .encrypt(b"another-password", now_ms())
            .unwrap()
    });
    save_settings(&root);
    *state.store.lock().unwrap() = Some(("foreign".into(), foreign.clone()));
    let mut a = open_device().await;
    let failed = sync_round(&mut a).await.unwrap_err();
    assert!(
        failed.contains("同步密码或派生标识与该数据集不一致"),
        "the summary names the cause: {failed}"
    );
    assert!(failed.contains("或用本机配置覆盖云端"), "{failed}");
    let view = status(&a.owner);
    assert_eq!(view["phase"], "failed", "{view}");
    // A first contact keeps its own status code; the reason and the summary
    // still name the cause.
    assert_eq!(view["error"], "first_read_decrypt");
    let detail = &view["detail"];
    assert_eq!(detail["reason"], "envelope.legacy_aead", "{view}");
    assert_eq!(detail["error"], "FirstReadMismatch");
    assert_eq!(detail["stage"], "prepare.accept");
    assert_eq!(detail["first_contact"], true, "{view}");
    assert_eq!(detail["object_kind"], "hspsyn01");
    assert_eq!(detail["object_bytes"], foreign.len());
    let line = failure_line();
    for expected in [
        "status=first_read_decrypt",
        "kind=sync.first_read_decrypt",
        "stage=prepare.accept",
        "reason=envelope.legacy_aead",
        "error=FirstReadMismatch",
        "ledger=none",
        "first_contact=yes",
        &format!("object={}bytes/hspsyn01", foreign.len()),
    ] {
        assert!(line.contains(expected), "{line} lacks {expected}");
    }
    // The recovery: this device's configuration replaces the object.
    let operation = crate::configuration_sync::reserve(&a.owner).unwrap();
    let replaced = crate::configuration_sync::replace_cloud(a.owner.clone(), operation.clone())
        .await
        .unwrap();
    let replaced: serde_json::Value = serde_json::from_str(&replaced).unwrap();
    assert_eq!(replaced["phase"], "committed", "{replaced}");
    assert_eq!(replaced["commits"], 1);
    assert_eq!(
        host_note(&host_a),
        "kept through the replace",
        "nothing local changed"
    );
    let log = crate::run_log::export();
    assert!(
        log.contains(&format!(
            "replaced_unreadable_object object={}bytes/hspsyn01 units=",
            foreign.len()
        )),
        "{log}"
    );
    let (etag, published) = state.store.lock().unwrap().clone().unwrap();
    assert_ne!(etag, "foreign");
    assert_ne!(published, foreign, "the object was replaced");
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
    // The other device reads the replaced object and merges against it.
    unlock(&path_b).await;
    add_host("B host", "b-endpoint.invalid");
    save_settings(&root);
    let mut b = open_device().await;
    let merged = sync_round_toward(&mut b, "remote").await.unwrap();
    assert_eq!(merged["phase"], "committed", "{merged}");
    // A first contact that holds a host of its own asks for a whole
    // direction (the existing rule); "remote" adopts the replaced object.
    let names: Vec<String> = host_names().keys().cloned().collect();
    assert_eq!(names, ["A host"], "B read the replaced object: {names:?}");
    crate::configuration_sync::close(b.owner.clone())
        .await
        .unwrap();
    // A truncated object and a server error page in place of the object.
    unlock(&path_a).await;
    let mut a = open_device().await;
    let mut truncated = published.clone();
    truncated.truncate(60);
    *state.store.lock().unwrap() = Some(("cut".into(), truncated.clone()));
    let failed = sync_round(&mut a).await.unwrap_err();
    assert!(failed.contains("云端同步对象为空或不完整"), "{failed}");
    let view = status(&a.owner);
    assert_eq!(view["detail"]["reason"], "envelope.short", "{view}");
    assert_eq!(view["detail"]["object_kind"], "truncated");
    assert_eq!(view["detail"]["object_bytes"], 60);
    let operation = crate::configuration_sync::reserve(&a.owner).unwrap();
    let replaced = crate::configuration_sync::replace_cloud(a.owner.clone(), operation.clone())
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&replaced).unwrap()["phase"],
        "committed"
    );
    let page = b"<!DOCTYPE html><html><head><title>507 Insufficient Storage</title></head><body><h1>507 Insufficient Storage</h1></body></html>".to_vec();
    *state.store.lock().unwrap() = Some(("page".into(), page.clone()));
    let failed = sync_round(&mut a).await.unwrap_err();
    assert!(failed.contains("不是 HSPTerm 同步对象"), "{failed}");
    let view = status(&a.owner);
    assert_eq!(view["detail"]["reason"], "envelope.header", "{view}");
    assert_eq!(view["detail"]["object_kind"], "html");
    let operation = crate::configuration_sync::reserve(&a.owner).unwrap();
    let replaced = crate::configuration_sync::replace_cloud(a.owner.clone(), operation.clone())
        .await
        .unwrap();
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&replaced).unwrap()["phase"],
        "committed"
    );
    // A readable object is never replaced: the same operation hands back the
    // ordinary review of a merge.
    let operation = crate::configuration_sync::reserve(&a.owner).unwrap();
    let review = crate::configuration_sync::replace_cloud(a.owner.clone(), operation.clone())
        .await
        .unwrap();
    let review: serde_json::Value = serde_json::from_str(&review).unwrap();
    assert_eq!(review["phase"], "review", "{review}");
    assert_eq!(review["review"]["uploads"], false, "{review}");
    assert_eq!(host_note(&host_a), "kept through the replace");
    crate::configuration_sync::close(a.owner.clone())
        .await
        .unwrap();
}
fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}
/// The last `configuration_sync` failure line of the run log.
fn failure_line() -> String {
    crate::run_log::export()
        .lines()
        .rev()
        .find(|line| line.contains("configuration_sync") && line.contains("status="))
        .unwrap_or_default()
        .to_owned()
}
