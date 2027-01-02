//! Exact-object WebDAV GET/conditional PUT plus ONE explicit first-sync MKCOL
//! of the object's parent collection. No nested MKCOL trees, redirects,
//! ambient proxy, SSH credentials or automatic retry. The only directory
//! listing is the bounded PROPFIND of that one collection that removes a
//! leftover publication temporary after a half-written object was read.
//!
//! A publication never writes the object's own path directly. The ciphertext
//! goes to a random temporary name in the same collection, a WebDAV MOVE then
//! replaces the object under the publication's condition (`Overwrite: F` for
//! a first creation, `If-Match` on a strong ETag), and a HEAD of the final
//! path must report exactly the published length. An upload that breaks off
//! halfway therefore leaves the stored object as it was — the temporary is
//! deleted on every failure path — and a server that reports another length
//! gets one more attempt. A server without MOVE (405/501), or one that
//! refuses a sibling name, gets the direct conditional PUT followed by the
//! same HEAD check and the same single retransmission.
//!
//! A strong ETag is the preferred validator: it guards the replacement
//! atomically through `If-Match`. A server or reverse proxy that strips the
//! ETag is still supported: the published bytes are read back and must match
//! exactly, and the validator recorded for the object is the one the final
//! path returned (its strong ETag, else the digest of the content). Without a
//! strong ETag a later publication cannot be conditional: it compares the
//! stored content by GET immediately before the upload, so another device's
//! write is never replaced unnoticed.
//! The stored endpoint stays the exact derived object
//! `<normalized root>hspterm/config.hspterm`; users only enter a root.
use super::{
    Acknowledged, EntityTag, MAX_ENCRYPTED_BYTES, PendingUpload, PublicationCondition, RemoteRead,
    valid_last_modified,
};
use reqwest::{Client, Method, RequestBuilder, Response, StatusCode, Url, header};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    sync::{Mutex, OnceLock},
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

/// Suffix of a publication's temporary object, in the object's own
/// collection: `<object>.hsptmp-<32 hex>`, random per attempt so two devices
/// publishing at once never share one.
const TEMPORARY: &str = ".hsptmp-";
const TEMPORARY_HEX: usize = 32;
/// At most this many leftover temporaries one cleanup deletes.
const MAX_LEFTOVERS: usize = 8;
/// Bound on the PROPFIND body a cleanup reads.
const MAX_LISTING_BYTES: usize = 256 * 1024;
/// The wire header of an HSPTerm object, only as far as the transport must
/// recognize a half-written object on a read (`envelope.rs` owns the format:
/// magic, then the sealed block's length in its last 8 bytes).
const ENVELOPE_MAGIC: &[u8; 8] = b"HSPSYN01";
const ENVELOPE_HEADER: usize = 76;
const DESTINATION: header::HeaderName = header::HeaderName::from_static("destination");
const OVERWRITE: header::HeaderName = header::HeaderName::from_static("overwrite");
const DEPTH: header::HeaderName = header::HeaderName::from_static("depth");

#[derive(Debug, thiserror::Error)]
pub enum TransportError {
    #[error("同步地址、认证、独立代理或超时配置无效")]
    Configuration,
    #[error("同步读取已取消；本机配置未应用")]
    Cancelled,
    #[error("同步网络或TLS请求失败；未把失败当作云端数据不存在")]
    Network,
    #[error("同步目标拒绝访问；请核对目标和认证")]
    Denied,
    #[error("同步服务器响应不支持安全条件写入或格式无效")]
    Response,
    #[error(
        "同步目录未就绪：服务器拒绝创建或父目录不存在；请核对根目录地址，或先在服务器上准备 hspterm 目录"
    )]
    Directory,
    #[error("同步响应超过安全容量")]
    Capacity,
    #[error("同步写入结果未确认；可能已写入，后续必须重新读取，不可盲目重发")]
    WriteUnknown,
}
type Result<T> = std::result::Result<T, TransportError>;

/// Separate network route, deliberately not an SSH ProxySettings reference.
/// Only http CONNECT and socks5h (proxy-side DNS) are supported here.
pub struct IndependentProxy {
    pub address: String,
    pub username: Option<String>,
    pub password: Zeroizing<String>,
}
pub struct Authentication {
    pub username: String,
    pub password: Zeroizing<String>,
}
/// How the ETag of the last response could be used (or why it could not).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum EtagState {
    /// The exchange step carries no validator (MKCOL, a failed send, a 412).
    #[default]
    NotApplicable,
    Strong,
    Missing,
    Weak,
    Malformed,
    Multiple,
}

/// Non-sensitive outcome of the LAST request this client sent: the method, the
/// HTTP status, the ETag state, the publication check it served and a fixed
/// failure class. It never carries a URL, a header value, a body, an address
/// or a credential. It exists so a failed exchange names the exact transport
/// result (for example a `302` on a publication, or a read-back that did not
/// return the published bytes) in the run log and status detail.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct RequestDiag {
    pub method: &'static str,
    pub status: Option<u16>,
    pub etag: EtagState,
    pub failure: Option<&'static str>,
    /// The publication check this request served, when it served one: the GET
    /// that compares the stored content right before a write no server ETag
    /// guards (`precondition`), the GET that reads the published bytes back
    /// after a write whose final path returned no usable ETag (`readback`),
    /// and the HEAD that checks the stored length after every write
    /// (`verify`). `None` for every other request.
    pub step: Option<&'static str>,
}
/// Diagnostic names of the GETs and the HEAD a publication needs.
const PRECONDITION: &str = "precondition";
const READBACK: &str = "readback";
const VERIFY: &str = "verify";

/// One object URL, not a base directory. Creating parent directories is an
/// explicit server-side setup task, never an implicit sync write elsewhere.
pub struct WebDav {
    client: Client,
    endpoint: Url,
    authentication: Option<Authentication>,
    /// Outcome of the most recent request on this client (diagnostic only).
    last: Mutex<Option<RequestDiag>>,
}
/// `Confirmed` is returned only for a verified publication: the final path
/// reported exactly the published length by HEAD, and a validator was found
/// for it (the strong ETag of that HEAD or of a direct PUT's answer, else the
/// one the read-back GET returned). `PreconditionFailed` means the stored
/// object is not the one this publication was built on (a 412 on the MOVE or
/// PUT, or another object on a GET before or after the write): nothing is
/// acknowledged, and the driver re-reads and merges.
pub enum PutResponse {
    Confirmed(Acknowledged),
    PreconditionFailed,
}
/// What one publication attempt established: the validator of the object now
/// at the final path (its stored length verified), or that the stored object
/// is not the one this publication was built on.
enum Published {
    Confirmed(EntityTag),
    PreconditionFailed,
}
/// The outcome of one staged attempt. `Unsupported`: this server offers no
/// MOVE (405/501). `Length`: the server accepted the write, but the final
/// path does not report the published length — one more attempt is allowed.
enum Stage {
    Done(Published),
    Unsupported,
    Length,
}
/// The condition a MOVE carries on the destination.
enum MoveCondition {
    /// A first creation: `Overwrite: F`, so an object another device created
    /// meanwhile is reported (412), never replaced.
    Create,
    /// `Overwrite: T`; a strong ETag guards the destination through
    /// `If-Match`, a content validator (compared by GET before the upload)
    /// guards nothing here.
    Replace(Option<EntityTag>),
    /// `Overwrite: T` without a condition: the object was just read and is
    /// the expected one (a server whose `If-Match` refused the MOVE itself).
    Unconditional,
}
enum Move {
    Moved,
    Unsupported,
    Refused,
}
/// What the HEAD after a write reported for the final path.
enum Stored {
    /// Exactly the published length; its strong ETag, if the HEAD had one.
    Exact(Option<EntityTag>),
    /// Another length, no Content-Length, another status or no answer.
    Other,
}
/// Outcome of the single first-sync MKCOL of the object's parent collection.
pub enum CollectionReady {
    Created,
    Exists,
}

pub(super) fn valid_auth(username: &str, password: &str) -> bool {
    !username.is_empty()
        && username.len() <= 1024
        && !username.contains(':')
        && !username.chars().any(char::is_control)
        && password.len() <= 4096
        && !password.chars().any(char::is_control)
}
fn exact_url(value: &str) -> Result<Url> {
    if value.len() > 8192 || value.chars().any(char::is_control) {
        return Err(TransportError::Configuration);
    }
    let url = Url::parse(value).map_err(|_| TransportError::Configuration)?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.path() == "/"
        || url.path().ends_with('/')
    {
        return Err(TransportError::Configuration);
    }
    Ok(url)
}
pub(super) fn checked_endpoint(value: &str) -> Result<String> {
    let result = exact_url(value)?.to_string();
    if result.len() > 8192 {
        return Err(TransportError::Configuration);
    }
    Ok(result)
}
/// Frozen single-object path appended to a user-supplied root. The stored
/// endpoint always remains the exact object URL; only the settings UI derives.
pub(in crate::backup) const DERIVED_OBJECT_PATH: &str = "hspterm/config.hspterm";
/// Validate a user-entered WebDAV ROOT (not an object URL): http/https with a
/// host, no userinfo/query/fragment; the path may be empty, "/" or end with
/// "/". The normalized form always ends with exactly one trailing slash.
pub(super) fn checked_root(value: &str) -> Result<String> {
    if value.len() > 8192 || value.chars().any(char::is_control) {
        return Err(TransportError::Configuration);
    }
    let mut url = Url::parse(value).map_err(|_| TransportError::Configuration)?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err(TransportError::Configuration);
    }
    if !url.path().ends_with('/') {
        url.set_path(&format!("{}/", url.path()));
    }
    Ok(url.to_string())
}
/// Path-only projection of a user-entered WebDAV ROOT after `checked_root`
/// normalization: the URL's path component, always slash-terminated. The url
/// crate folds an empty path into "/" for http/https, so a bare host, "/"
/// and "" all normalize to the same "/" path. Collection derivation hashes
/// exactly this string: scheme, host and port never influence the dataset id.
pub(super) fn checked_root_path(value: &str) -> Result<String> {
    let root = checked_root(value)?;
    Ok(Url::parse(&root)
        .map_err(|_| TransportError::Configuration)?
        .path()
        .to_owned())
}
/// Pure derivation: normalized root + the frozen single object path. The
/// result must still pass the existing exact-object validation that every
/// stored endpoint is checked against.
pub(super) fn derive_object(root: &str) -> Result<String> {
    let root = checked_root(root)?;
    let object = format!("{root}{DERIVED_OBJECT_PATH}");
    if object.len() > 8192 {
        return Err(TransportError::Configuration);
    }
    exact_url(&object)?;
    Ok(object)
}
pub(super) fn checked_proxy(value: &str) -> Result<bool> {
    if value.len() > 4096 || value.chars().any(char::is_control) {
        return Err(TransportError::Configuration);
    }
    let url = Url::parse(value).map_err(|_| TransportError::Configuration)?;
    if !matches!(url.scheme(), "http" | "socks5h")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !matches!(url.path(), "" | "/")
    {
        return Err(TransportError::Configuration);
    }
    Ok(url.scheme() == "socks5h")
}
/// OAuth/Drive keep HTTPS-only clients. WebDAV explicitly permits HTTP URLs
/// chosen by the user; redirects remain disabled for both protocols.
pub(super) fn client(
    proxy: Option<IndependentProxy>,
    timeout_seconds: u32,
    allow_http: bool,
) -> Result<Client> {
    if !(1..=300).contains(&timeout_seconds) {
        return Err(TransportError::Configuration);
    }
    // Only ring is enabled by this manifest. If another consumer installed
    // an explicit provider first, preserve it instead of changing process
    // TLS policy underneath already-running connections.
    static TLS: OnceLock<()> = OnceLock::new();
    TLS.get_or_init(|| {
        if rustls::crypto::CryptoProvider::get_default().is_none() {
            let _already_installed = rustls::crypto::ring::default_provider().install_default();
        }
    });
    let mut builder = Client::builder()
        .tls_backend_rustls()
        .https_only(!allow_http)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .referer(false)
        .retry(reqwest::retry::never())
        .no_gzip()
        .no_brotli()
        .no_deflate()
        .no_zstd()
        .http1_only()
        .http1_max_headers(64)
        .connection_verbose(false)
        .timeout(Duration::from_secs(timeout_seconds.into()))
        .connect_timeout(Duration::from_secs(u64::from(timeout_seconds.min(30))))
        .pool_max_idle_per_host(0)
        .tcp_keepalive(None);
    if let Some(proxy) = proxy {
        let socks = checked_proxy(&proxy.address)?;
        let url = Url::parse(&proxy.address).map_err(|_| TransportError::Configuration)?;
        let mut route = reqwest::Proxy::all(url).map_err(|_| TransportError::Configuration)?;
        if let Some(username) = &proxy.username {
            if !valid_auth(username, &proxy.password)
                || socks
                    && (username.len() > 255
                        || proxy.password.is_empty()
                        || proxy.password.len() > 255)
            {
                return Err(TransportError::Configuration);
            }
            route = route.basic_auth(username, &proxy.password);
        } else if !proxy.password.is_empty() {
            return Err(TransportError::Configuration);
        }
        builder = builder.proxy(route);
    }
    builder.build().map_err(|_| TransportError::Configuration)
}
impl WebDav {
    pub fn new(
        endpoint: &str,
        authentication: Option<Authentication>,
        proxy: Option<IndependentProxy>,
        timeout_seconds: u32,
    ) -> Result<Self> {
        if !(1..=300).contains(&timeout_seconds)
            || authentication
                .as_ref()
                .is_some_and(|a| !valid_auth(&a.username, &a.password))
        {
            return Err(TransportError::Configuration);
        }
        let endpoint = exact_url(endpoint)?;
        let client = client(proxy, timeout_seconds, endpoint.scheme() == "http")?;
        Ok(Self {
            client,
            endpoint,
            authentication,
            last: Mutex::new(None),
        })
    }
    /// The outcome of the last request this client sent, if any was sent.
    pub fn diagnostic(&self) -> Option<RequestDiag> {
        self.last.lock().ok().and_then(|last| *last)
    }
    fn note(
        &self,
        step: Option<&'static str>,
        method: &'static str,
        status: Option<u16>,
        etag: EtagState,
        failure: Option<&'static str>,
    ) {
        if let Ok(mut last) = self.last.lock() {
            *last = Some(RequestDiag {
                method,
                status,
                etag,
                failure,
                step,
            });
        }
    }
    /// Names the last request of a publication check as the one that rejected
    /// it, keeping that request's own method, status and ETag state.
    fn rejected(&self, step: &'static str, failure: &'static str) {
        if let Ok(mut last) = self.last.lock()
            && last.is_some_and(|note| note.step == Some(step))
            && let Some(note) = last.as_mut()
        {
            note.failure = Some(failure);
        }
    }
    fn authenticate(&self, request: RequestBuilder) -> RequestBuilder {
        let request = request
            .header(header::ACCEPT_ENCODING, "identity")
            .header(header::CACHE_CONTROL, "no-store");
        match &self.authentication {
            Some(a) => request.basic_auth(&a.username, Some(a.password.as_str())),
            None => request,
        }
    }
    pub async fn read(&self, cancel: &CancellationToken) -> Result<RemoteRead> {
        tokio::select! { biased;
            _ = cancel.cancelled() => Err(TransportError::Cancelled),
            result = self.read_inner() => result,
        }
    }
    /// A stored object that is half an HSPTerm envelope (`envelope.short`,
    /// `envelope.shape`): an upload that broke off halfway used to leave that
    /// at the object's own path, and a crashed publication may have left its
    /// temporary beside it. The leftover is removed best-effort; the object
    /// itself is never touched (its replacement is the user's explicit
    /// decision) and the read's own outcome is unchanged.
    async fn read_inner(&self) -> Result<RemoteRead> {
        let read = self.fetch(None).await?;
        if let RemoteRead::Present { ciphertext, .. } = &read
            && half_written(ciphertext)
        {
            self.discard_temporaries_inner().await;
        }
        Ok(read)
    }
    /// Best-effort removal of leftover publication temporaries beside the
    /// object: the parent collection is listed once (PROPFIND, Depth 1) and
    /// every entry named `<object>.hsptmp-<32 hex>` is deleted, at most
    /// [`MAX_LEFTOVERS`] of them. No other path is ever a target, no answer
    /// is recorded and nothing is reported: a failure here leaves things as
    /// they are.
    pub async fn discard_temporaries(&self, cancel: &CancellationToken) {
        tokio::select! { biased;
            _ = cancel.cancelled() => (),
            () = self.discard_temporaries_inner() => (),
        }
    }
    async fn discard_temporaries_inner(&self) {
        let method = match Method::from_bytes(b"PROPFIND") {
            Ok(method) => method,
            Err(_) => return,
        };
        let mut parent = self.parent();
        if !parent.path().ends_with('/') {
            let path = parent.path().to_owned();
            parent.set_path(&format!("{path}/"));
        }
        let sent = self
            .authenticate(self.client.request(method, parent))
            .header(DEPTH, "1")
            .header(header::CONTENT_TYPE, "application/xml; charset=utf-8")
            .body(
                r#"<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:getlastmodified/></d:prop></d:propfind>"#,
            )
            .send()
            .await;
        let mut response = match sent {
            Ok(response) if response.status() == StatusCode::MULTI_STATUS => response,
            _ => return,
        };
        let object = self.endpoint.path();
        let mut listing = Vec::new();
        loop {
            let chunk = match response.chunk().await {
                Ok(Some(chunk)) => chunk,
                Ok(None) => break,
                Err(_) => return,
            };
            if listing.len() + chunk.len() > MAX_LISTING_BYTES {
                return;
            }
            listing.extend_from_slice(&chunk);
        }
        let mut removed = 0;
        for path in hrefs(&listing) {
            if removed == MAX_LEFTOVERS {
                break;
            }
            // The entry's own name never builds the URL: the object's URL
            // plus the matched suffix does, so nothing but a temporary of
            // THIS object can ever be the target.
            if let Some(suffix) = temporary_suffix(path, object) {
                let mut url = self.endpoint.clone();
                url.set_path(&format!("{object}{TEMPORARY}{suffix}"));
                removed += 1;
                let _ = self.authenticate(self.client.delete(url)).send().await;
            }
        }
    }
    /// The object's parent collection.
    fn parent(&self) -> Url {
        let path = self.endpoint.path();
        let parent = match path.rfind('/') {
            Some(index) if index > 0 => &path[..index],
            _ => "/",
        };
        let mut collection = self.endpoint.clone();
        collection.set_path(parent);
        collection
    }
    /// One explicit MKCOL of the object's PARENT collection before the first
    /// synchronization of a WebDAV target. This is the ONLY directory write:
    /// 201/200/204 created or already usable, 405 means the collection exists
    /// (or MKCOL is unsupported but the path is usable); 409/404 mean a parent
    /// collection is missing and any other failure is rejected explicitly —
    /// never silently ignored and never compensated by nested MKCOL trees.
    pub async fn ensure_collection(&self, cancel: &CancellationToken) -> Result<CollectionReady> {
        tokio::select! { biased;
            _ = cancel.cancelled() => Err(TransportError::Cancelled),
            result = self.ensure_collection_inner() => result,
        }
    }
    async fn ensure_collection_inner(&self) -> Result<CollectionReady> {
        let collection = self.parent();
        let method =
            reqwest::Method::from_bytes(b"MKCOL").map_err(|_| TransportError::Configuration)?;
        let sent = self
            .authenticate(self.client.request(method, collection))
            .send()
            .await;
        let response = match sent {
            Ok(response) => response,
            Err(error) => {
                let failure = failure_class(&error);
                self.note(None, "MKCOL", None, EtagState::NotApplicable, Some(failure));
                return Err(TransportError::Network);
            }
        };
        let status = response.status();
        self.note(
            None,
            "MKCOL",
            Some(status.as_u16()),
            EtagState::NotApplicable,
            None,
        );
        match status {
            StatusCode::CREATED => Ok(CollectionReady::Created),
            StatusCode::OK | StatusCode::NO_CONTENT | StatusCode::METHOD_NOT_ALLOWED => {
                Ok(CollectionReady::Exists)
            }
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => Err(TransportError::Denied),
            // 409 Conflict is the WebDAV "intermediate collection missing"
            // signal; a missing parent must be fixed on the server or by
            // correcting the root, not by recursive implicit directory writes.
            _ => Err(TransportError::Directory),
        }
    }
    /// One bounded GET of the exact object. `step` names the publication
    /// check the read serves (diagnostics only); an ordinary read passes None.
    async fn fetch(&self, step: Option<&'static str>) -> Result<RemoteRead> {
        let sent = self
            .authenticate(self.client.get(self.endpoint.clone()))
            .send()
            .await;
        let mut response = match sent {
            Ok(response) => response,
            Err(error) => {
                let failure = failure_class(&error);
                self.note(step, "GET", None, EtagState::NotApplicable, Some(failure));
                return Err(TransportError::Network);
            }
        };
        let status = response.status();
        self.note(
            step,
            "GET",
            Some(status.as_u16()),
            EtagState::NotApplicable,
            None,
        );
        match status {
            StatusCode::NOT_FOUND => return Ok(RemoteRead::Missing),
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => return Err(TransportError::Denied),
            StatusCode::OK => {}
            _ => return Err(TransportError::Response),
        }
        if response.headers().contains_key(header::CONTENT_RANGE)
            || response
                .headers()
                .get(header::CONTENT_ENCODING)
                .is_some_and(|v| v.as_bytes() != b"identity")
        {
            self.note(
                step,
                "GET",
                Some(status.as_u16()),
                EtagState::NotApplicable,
                Some("headers"),
            );
            return Err(TransportError::Response);
        }
        // A strong ETag is the only validator a server can check for a later
        // write. Without one (absent, or weak) the content itself identifies
        // the stored object for this device.
        let (server, state) = match classify_etag(&response) {
            Ok(tag) => (Some(tag), EtagState::Strong),
            Err(state @ (EtagState::Missing | EtagState::Weak)) => (None, state),
            Err(state) => {
                self.note(step, "GET", Some(status.as_u16()), state, Some("etag"));
                return Err(TransportError::Response);
            }
        };
        let last_modified = if server.is_none() {
            last_modified(&response)
        } else {
            None
        };
        self.note(step, "GET", Some(status.as_u16()), state, None);
        if response
            .content_length()
            .is_some_and(|n| n > MAX_ENCRYPTED_BYTES as u64)
        {
            self.note(step, "GET", Some(status.as_u16()), state, Some("capacity"));
            return Err(TransportError::Capacity);
        }
        let mut bytes = Vec::new();
        loop {
            let chunk = response.chunk().await;
            match chunk {
                Err(error) => {
                    let failure = failure_class(&error);
                    self.note(step, "GET", Some(status.as_u16()), state, Some(failure));
                    return Err(TransportError::Network);
                }
                Ok(None) => break,
                Ok(Some(chunk)) => {
                    if bytes
                        .len()
                        .checked_add(chunk.len())
                        .is_none_or(|n| n > MAX_ENCRYPTED_BYTES)
                    {
                        self.note(step, "GET", Some(status.as_u16()), state, Some("capacity"));
                        return Err(TransportError::Capacity);
                    }
                    bytes.extend_from_slice(&chunk);
                }
            }
        }
        let etag = server.unwrap_or_else(|| EntityTag::content(sha256(&bytes), last_modified));
        Ok(RemoteRead::Present {
            etag,
            ciphertext: bytes,
        })
    }
    pub async fn publish(
        &self,
        upload: PendingUpload,
        cancel: &CancellationToken,
    ) -> Result<PutResponse> {
        // Even cancellation before the caller observes headers is conservatively
        // unknown: transport cancellation cannot retract a server-side write.
        tokio::select! { biased;
            _ = cancel.cancelled() => Err(TransportError::WriteUnknown),
            result = self.publish_inner(upload) => result,
        }
    }
    async fn publish_inner(&self, upload: PendingUpload) -> Result<PutResponse> {
        // No strong server ETag backs this publication, so there is no atomic
        // precondition. The stored content must still be the one this upload
        // was merged on: it is compared by GET right before the write.
        if let PublicationCondition::Match(expected) = upload.condition()
            && expected.is_content()
            && !self.unchanged(expected.clone()).await?
        {
            return Ok(PutResponse::PreconditionFailed);
        }
        let published = match self.staged(&upload).await? {
            Some(published) => published,
            // No MOVE here, or no temporary name accepted beside the object:
            // the direct conditional PUT, verified the same way.
            None => self.direct(&upload).await?,
        };
        Ok(match published {
            Published::Confirmed(etag) => PutResponse::Confirmed(upload.acknowledge(etag)),
            Published::PreconditionFailed => PutResponse::PreconditionFailed,
        })
    }
    /// The atomic publication. The ciphertext goes to a random temporary name
    /// in the object's own collection, a MOVE replaces the object under the
    /// publication's condition, and the final path must report exactly the
    /// published length. A server that reports another length gets one more
    /// attempt; a temporary that still exists after an attempt is deleted.
    /// `None`: this server offers no MOVE, or refuses the temporary name.
    async fn staged(&self, upload: &PendingUpload) -> Result<Option<Published>> {
        for attempt in 0..2 {
            let temporary = self.temporary();
            let stage = match self.put(&temporary, upload.ciphertext(), None).await {
                Ok(response) => match response.status() {
                    StatusCode::OK | StatusCode::CREATED | StatusCode::NO_CONTENT => {
                        match self.move_into_place(&temporary, upload).await {
                            // The MOVE consumed the temporary: whatever the
                            // final path shows now, nothing is left to remove.
                            Ok(None) => {
                                match self.stored_length(upload.ciphertext().len()).await {
                                    Stored::Exact(Some(tag)) => {
                                        Stage::Done(Published::Confirmed(tag))
                                    }
                                    // The final path returned no validator:
                                    // the published bytes are read back and
                                    // must match exactly.
                                    Stored::Exact(None) => self
                                        .read_back(upload.ciphertext())
                                        .await
                                        .map(Stage::Done)?,
                                    Stored::Other => Stage::Length,
                                }
                            }
                            // Refused, unsupported or failed: the temporary
                            // is still there and is removed.
                            Ok(Some(stage)) => {
                                self.discard(&temporary).await;
                                stage
                            }
                            Err(error) => {
                                self.discard(&temporary).await;
                                return Err(error);
                            }
                        }
                    }
                    StatusCode::UNAUTHORIZED => return Err(TransportError::Denied),
                    // The object's own path may be writable where a sibling
                    // is not (a path allowlist in front of the server):
                    // nothing was stored, the direct publication takes over.
                    StatusCode::FORBIDDEN | StatusCode::NOT_FOUND => return Ok(None),
                    status => {
                        self.note(
                            None,
                            "PUT",
                            Some(status.as_u16()),
                            EtagState::NotApplicable,
                            Some("status"),
                        );
                        self.discard(&temporary).await;
                        return Err(TransportError::WriteUnknown);
                    }
                },
                // The request may have reached storage before the failure:
                // the temporary may hold half an object.
                Err(error) => {
                    self.discard(&temporary).await;
                    return Err(error);
                }
            };
            match stage {
                Stage::Done(published) => return Ok(Some(published)),
                Stage::Unsupported => return Ok(None),
                // The server accepted the MOVE, but the final path reports
                // another length: once more, then the outcome is unknown.
                Stage::Length if attempt == 0 => {}
                Stage::Length => return Err(TransportError::WriteUnknown),
            }
        }
        Err(TransportError::WriteUnknown)
    }
    /// The MOVE of the temporary onto the object's path, under the
    /// publication's condition. `None`: it moved (the temporary is gone).
    /// `Some`: the attempt ended without a move — unsupported here, or a
    /// genuine 412 — and the temporary still exists.
    async fn move_into_place(
        &self,
        temporary: &Url,
        upload: &PendingUpload,
    ) -> Result<Option<Stage>> {
        let mut condition = match upload.condition() {
            PublicationCondition::CreateOnly => MoveCondition::Create,
            // A content validator is not a server ETag. Sent as If-Match it
            // would be ignored by a server without ETags or rejected forever;
            // the GET before the upload guards this write instead.
            PublicationCondition::Match(tag) if tag.is_content() => MoveCondition::Replace(None),
            PublicationCondition::Match(tag) => MoveCondition::Replace(Some(tag.clone())),
        };
        loop {
            match self.send_move(temporary, &condition).await? {
                Move::Moved => return Ok(None),
                Move::Unsupported => return Ok(Some(Stage::Unsupported)),
                Move::Refused if matches!(condition, MoveCondition::Unconditional) => {
                    return Ok(Some(Stage::Done(Published::PreconditionFailed)));
                }
                Move::Refused => {
                    // A 412 is genuine when the object is no longer the one
                    // this publication was built on. It is spurious on a
                    // server that evaluates `If-Match` on the SOURCE of the
                    // MOVE (RFC 9110 reads it that way): the object is still
                    // the expected one — checked by GET, exactly like a
                    // content validator — and the MOVE is repeated without
                    // a condition.
                    if !self.destination_unchanged(upload.condition()).await? {
                        return Ok(Some(Stage::Done(Published::PreconditionFailed)));
                    }
                    condition = MoveCondition::Unconditional;
                }
            }
        }
    }
    /// Whether the object is still the one a refused MOVE's condition named:
    /// absent for a first creation, the expected validator otherwise. A
    /// failed read is the read's own error (nothing moved).
    async fn destination_unchanged(&self, condition: &PublicationCondition) -> Result<bool> {
        match condition {
            PublicationCondition::CreateOnly => {
                if matches!(self.fetch(Some(PRECONDITION)).await?, RemoteRead::Missing) {
                    return Ok(true);
                }
                self.rejected(PRECONDITION, "exists");
                Ok(false)
            }
            PublicationCondition::Match(expected) => self.unchanged(expected.clone()).await,
        }
    }
    /// The publication on a server without MOVE: the direct conditional PUT
    /// to the object's own path, the same HEAD check and the same single
    /// retransmission. The object's previous copy is gone the moment this
    /// PUT starts, so this path is taken only when nothing can be staged.
    async fn direct(&self, upload: &PendingUpload) -> Result<Published> {
        for attempt in 0..2 {
            let response = self
                .put(
                    &self.endpoint,
                    upload.ciphertext(),
                    Some(upload.condition()),
                )
                .await?;
            let status = response.status();
            let published = match status {
                StatusCode::PRECONDITION_FAILED => Published::PreconditionFailed,
                StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => {
                    return Err(TransportError::Denied);
                }
                StatusCode::OK | StatusCode::CREATED | StatusCode::NO_CONTENT => {
                    // Stored; the validator of the PUT's answer is kept in
                    // case the HEAD carries none (a proxy may strip it).
                    let (tag, state) = match classify_etag(&response) {
                        Ok(tag) => (Some(tag), EtagState::Strong),
                        Err(state) => (None, state),
                    };
                    self.note(None, "PUT", Some(status.as_u16()), state, None);
                    match self.stored_length(upload.ciphertext().len()).await {
                        Stored::Exact(Some(tag)) => Published::Confirmed(tag),
                        Stored::Exact(None) => match tag {
                            Some(tag) => Published::Confirmed(tag),
                            None => self.read_back(upload.ciphertext()).await?,
                        },
                        Stored::Other if attempt == 0 => continue,
                        Stored::Other => return Err(TransportError::WriteUnknown),
                    }
                }
                // Server errors/redirects can arrive after a write reached
                // storage. Preserve the local baseline, and re-read on a
                // future explicit run.
                _ => {
                    self.note(
                        None,
                        "PUT",
                        Some(status.as_u16()),
                        EtagState::NotApplicable,
                        Some("status"),
                    );
                    return Err(TransportError::WriteUnknown);
                }
            };
            return Ok(published);
        }
        Err(TransportError::WriteUnknown)
    }
    /// A fresh temporary name for this object, in its own collection.
    fn temporary(&self) -> Url {
        let mut url = self.endpoint.clone();
        let path = url.path().to_owned();
        url.set_path(&format!(
            "{path}{TEMPORARY}{:0width$x}",
            rand::random::<u128>(),
            width = TEMPORARY_HEX
        ));
        url
    }
    /// One PUT of the ciphertext. `condition` is carried only by the direct
    /// publication; a temporary has a fresh random name and needs none.
    async fn put(
        &self,
        url: &Url,
        ciphertext: &[u8],
        condition: Option<&PublicationCondition>,
    ) -> Result<Response> {
        let mut request = self
            .authenticate(self.client.put(url.clone()))
            .header(header::CONTENT_TYPE, "application/octet-stream");
        if let Some(condition) = condition {
            request = match condition {
                PublicationCondition::CreateOnly => request.header(header::IF_NONE_MATCH, "*"),
                PublicationCondition::Match(tag) => match tag.header_value() {
                    Some(value) => request.header(header::IF_MATCH, value),
                    None => request,
                },
            };
        }
        // Only ciphertext enters the HTTP library. Its internal request buffer
        // cannot contain decrypted host credentials or command history.
        // A fixed-size body carries its Content-Length, so a server always
        // knows the full length before the first byte.
        let response = self
            .send(None, "PUT", request.body(ciphertext.to_vec()))
            .await
            .map_err(|_| {
                // The request may have reached storage before the failure:
                // the outcome stays unknown, the class (in the note) tells a
                // timeout apart from a refused/reset connection.
                TransportError::WriteUnknown
            })?;
        self.note(
            None,
            "PUT",
            Some(response.status().as_u16()),
            EtagState::NotApplicable,
            None,
        );
        Ok(response)
    }
    /// One MOVE of the temporary onto the object's path. `Overwrite: F` for
    /// a first creation (412 once the object exists), `Overwrite: T` with the
    /// `If-Match` of a strong ETag otherwise.
    async fn send_move(&self, temporary: &Url, condition: &MoveCondition) -> Result<Move> {
        let method = Method::from_bytes(b"MOVE").map_err(|_| TransportError::Configuration)?;
        let mut request = self
            .authenticate(self.client.request(method, temporary.clone()))
            .header(DESTINATION, self.endpoint.as_str())
            .header(
                OVERWRITE,
                if matches!(condition, MoveCondition::Create) {
                    "F"
                } else {
                    "T"
                },
            );
        if let MoveCondition::Replace(Some(tag)) = condition
            && let Some(value) = tag.header_value()
        {
            request = request.header(header::IF_MATCH, value);
        }
        let response = self
            .send(None, "MOVE", request)
            .await
            .map_err(|_| TransportError::WriteUnknown)?;
        let status = response.status();
        self.note(
            None,
            "MOVE",
            Some(status.as_u16()),
            EtagState::NotApplicable,
            None,
        );
        match status {
            StatusCode::OK | StatusCode::CREATED | StatusCode::NO_CONTENT => Ok(Move::Moved),
            StatusCode::PRECONDITION_FAILED => Ok(Move::Refused),
            StatusCode::METHOD_NOT_ALLOWED | StatusCode::NOT_IMPLEMENTED => Ok(Move::Unsupported),
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => Err(TransportError::Denied),
            _ => {
                self.note(
                    None,
                    "MOVE",
                    Some(status.as_u16()),
                    EtagState::NotApplicable,
                    Some("status"),
                );
                Err(TransportError::WriteUnknown)
            }
        }
    }
    /// The HEAD of the final path after a write: `Exact` when it reports
    /// exactly the published length, with its strong ETag if it has one. Any
    /// other length, a missing Content-Length, another status or a failed
    /// request is `Other`: the write is not verified.
    async fn stored_length(&self, len: usize) -> Stored {
        let response = match self
            .authenticate(self.client.head(self.endpoint.clone()))
            .send()
            .await
        {
            Ok(response) => response,
            Err(error) => {
                let failure = failure_class(&error);
                self.note(
                    Some(VERIFY),
                    "HEAD",
                    None,
                    EtagState::NotApplicable,
                    Some(failure),
                );
                return Stored::Other;
            }
        };
        let status = response.status();
        self.note(
            Some(VERIFY),
            "HEAD",
            Some(status.as_u16()),
            EtagState::NotApplicable,
            None,
        );
        if status != StatusCode::OK {
            self.note(
                Some(VERIFY),
                "HEAD",
                Some(status.as_u16()),
                EtagState::NotApplicable,
                Some("status"),
            );
            return Stored::Other;
        }
        // The header describes the object a GET would return; the HEAD's own
        // (empty) body is not the stored length.
        let declared = response
            .headers()
            .get(header::CONTENT_LENGTH)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.trim().parse::<u64>().ok());
        if declared != Some(len as u64) {
            self.note(
                Some(VERIFY),
                "HEAD",
                Some(200),
                EtagState::NotApplicable,
                Some("length"),
            );
            return Stored::Other;
        }
        match classify_etag(&response) {
            Ok(tag) => {
                self.note(Some(VERIFY), "HEAD", Some(200), EtagState::Strong, None);
                Stored::Exact(Some(tag))
            }
            Err(state) => {
                self.note(Some(VERIFY), "HEAD", Some(200), state, None);
                Stored::Exact(None)
            }
        }
    }
    /// One request; a transport failure is noted with its class and is the
    /// caller's to classify.
    async fn send(
        &self,
        step: Option<&'static str>,
        method: &'static str,
        request: RequestBuilder,
    ) -> Result<Response> {
        match request.send().await {
            Ok(response) => Ok(response),
            Err(error) => {
                let failure = failure_class(&error);
                self.note(
                    step,
                    method,
                    error.status().map(|s| s.as_u16()),
                    EtagState::NotApplicable,
                    Some(failure),
                );
                Err(TransportError::Network)
            }
        }
    }
    /// Deletes a leftover temporary. Best effort: the answer, whatever it is,
    /// is ignored and never recorded (the failure that leads here keeps its
    /// own note). The object's own path is never the target.
    async fn discard(&self, temporary: &Url) {
        let _ = self
            .authenticate(self.client.delete(temporary.clone()))
            .send()
            .await;
    }
    /// Whether the stored object is still the content a validator was
    /// derived from. A failed read is the read's own error (nothing was sent
    /// yet); a 404 or other content reports a moved remote exactly like a 412.
    async fn unchanged(&self, expected: EntityTag) -> Result<bool> {
        let RemoteRead::Present { etag, .. } = self.fetch(Some(PRECONDITION)).await? else {
            self.rejected(PRECONDITION, "missing");
            return Ok(false);
        };
        if etag.same_content(&expected) {
            return Ok(true);
        }
        self.rejected(PRECONDITION, "mismatch");
        Ok(false)
    }
    /// A write whose final path returned no usable validator: it is confirmed
    /// only by reading the object back and finding exactly the published
    /// bytes. The validator recorded for it is the one that GET returned.
    async fn read_back(&self, ciphertext: &[u8]) -> Result<Published> {
        match self.fetch(Some(READBACK)).await {
            Ok(RemoteRead::Present {
                etag,
                ciphertext: stored,
            }) if stored == ciphertext => Ok(Published::Confirmed(etag)),
            // The object is gone, or another writer replaced it between this
            // write and the read-back. The published bytes are not the stored
            // content, so nothing is acknowledged: the driver re-reads and
            // merges, exactly as after a lost If-Match.
            Ok(_) => {
                self.rejected(READBACK, "mismatch");
                Ok(Published::PreconditionFailed)
            }
            // The server accepted the write, so it may have landed; only its
            // verification failed. The read's own class stays in the note.
            Err(_) => Err(TransportError::WriteUnknown),
        }
    }
}
/// Whether a stored object is half an HSPTerm envelope: shorter than one
/// sealed block, or a header whose declared length is not what followed it.
fn half_written(bytes: &[u8]) -> bool {
    if bytes.len() < ENVELOPE_HEADER + 16 {
        return true;
    }
    let declared: [u8; 8] = match bytes[ENVELOPE_HEADER - 8..ENVELOPE_HEADER].try_into() {
        Ok(declared) => declared,
        Err(_) => return true,
    };
    bytes.starts_with(ENVELOPE_MAGIC)
        && u64::from_be_bytes(declared) != (bytes.len() - ENVELOPE_HEADER) as u64
}
/// The 32-hex suffix when `path` is `<object>.hsptmp-<32 hex>`, the name this
/// client gives a publication temporary (and nothing else).
fn temporary_suffix<'a>(path: &'a str, object: &str) -> Option<&'a str> {
    let rest = path.strip_prefix(object)?.strip_prefix(TEMPORARY)?;
    (rest.len() == TEMPORARY_HEX
        && rest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
    .then_some(rest)
}
/// Path of every `<...href>` element in a WebDAV multistatus body: the text
/// of each element named `href` under any namespace prefix.
fn hrefs(xml: &[u8]) -> impl Iterator<Item = &str> {
    xml.iter()
        .enumerate()
        .filter_map(move |(start, byte)| {
            if *byte != b'<' {
                return None;
            }
            let rest = &xml[start..];
            let open = rest.iter().skip(1).position(|b| *b == b'>' || *b == b' ')? + 1;
            let name = std::str::from_utf8(&rest[1..open]).ok()?;
            if !name
                .rsplit(':')
                .next()
                .is_some_and(|n| n.eq_ignore_ascii_case("href"))
            {
                return None;
            }
            let text = std::str::from_utf8(&rest[open + 1..])
                .ok()?
                .split_once('<')?
                .0
                .trim();
            (!text.is_empty()).then_some(text)
        })
        .map(href_path)
}
/// Path of a listing's href: an absolute URL is reduced to its path, and a
/// query or fragment is dropped.
fn href_path(href: &str) -> &str {
    let path = match href.split_once("://") {
        Some((_, rest)) => rest.find('/').map_or("", |index| &rest[index..]),
        None => href,
    };
    path.split(['?', '#']).next().unwrap_or(path)
}

/// The response's Last-Modified, kept only as a recorded attribute of a
/// content validator. An HTTP date is printable ASCII; anything else is
/// ignored.
fn last_modified(response: &Response) -> Option<String> {
    let value = response
        .headers()
        .get(header::LAST_MODIFIED)?
        .to_str()
        .ok()?
        .trim();
    valid_last_modified(value).then(|| value.to_owned())
}
/// Lowercase SHA-256 of stored bytes: the validator of content a server
/// returned without a strong ETag.
fn sha256(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
/// The response's one strong ETag, or why it cannot be used.
fn classify_etag(response: &Response) -> std::result::Result<EntityTag, EtagState> {
    let mut tags = response.headers().get_all(header::ETAG).iter();
    let Some(value) = tags.next() else {
        return Err(EtagState::Missing);
    };
    if tags.next().is_some() {
        return Err(EtagState::Multiple);
    }
    let Ok(text) = value.to_str() else {
        return Err(EtagState::Malformed);
    };
    match EntityTag::parse(text) {
        Ok(tag) => Ok(tag),
        Err(_) if text.trim_start().starts_with("W/") => Err(EtagState::Weak),
        Err(_) => Err(EtagState::Malformed),
    }
}
pub(super) fn response_tag(response: &Response) -> Result<EntityTag> {
    classify_etag(response).map_err(|_| TransportError::Response)
}
/// The `If-Match` precondition of a strong server ETag. A content validator
/// has none: a server that sent no ETag cannot match one.
pub(super) fn if_match(tag: &EntityTag) -> Result<&str> {
    tag.header_value().ok_or(TransportError::Configuration)
}
/// Fixed class of a failed HTTP request. Only enum-like words: the transport
/// error text can hold a URL, an address or a peer name.
fn failure_class(error: &reqwest::Error) -> &'static str {
    if error.is_timeout() {
        return "timeout";
    }
    if error.is_dns() {
        return "dns";
    }
    if error.is_connect() {
        return "connect";
    }
    if error.is_redirect() {
        return "redirect";
    }
    if error.is_builder() {
        return "builder";
    }
    // Underneath a failed send sits the socket I/O error: its KIND is the most
    // specific class a log may carry (its message can hold an address).
    let mut source = std::error::Error::source(error);
    while let Some(inner) = source {
        if let Some(io) = inner.downcast_ref::<std::io::Error>() {
            return match io.kind() {
                std::io::ErrorKind::ConnectionReset => "io.connection_reset",
                std::io::ErrorKind::ConnectionAborted => "io.connection_aborted",
                std::io::ErrorKind::ConnectionRefused => "io.connection_refused",
                std::io::ErrorKind::UnexpectedEof => "io.unexpected_eof",
                std::io::ErrorKind::BrokenPipe => "io.broken_pipe",
                std::io::ErrorKind::PermissionDenied => "io.permission_denied",
                std::io::ErrorKind::NotFound => "io.not_found",
                std::io::ErrorKind::TimedOut => "timeout",
                _ => "io.other",
            };
        }
        if inner.is::<rustls::Error>() {
            return "tls";
        }
        source = inner.source();
    }
    if error.is_body() {
        "body"
    } else if error.is_decode() {
        "decode"
    } else if error.is_request() {
        "request"
    } else {
        "other"
    }
}

#[cfg(test)]
mod tests;
