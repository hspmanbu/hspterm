//! Exact-object WebDAV GET/conditional PUT plus ONE explicit first-sync MKCOL
//! of the object's parent collection. No directory scans, nested MKCOL trees,
//! DELETE, redirects, ambient proxy, SSH credentials or automatic retry.
//!
//! A strong ETag is the preferred validator: it acknowledges a PUT and guards
//! the next one atomically through `If-Match`. A server behind a reverse proxy
//! or tunnel that strips the ETag from a 2xx PUT is still supported: the
//! published bytes are read back and must match exactly, and the validator
//! recorded for the object is the one that GET returned (its strong ETag,
//! else the digest of the content). Without a strong ETag on GET either, a
//! later publication cannot be conditional: it compares the stored content by
//! GET immediately before the PUT and verifies the write by GET right after,
//! so another device's write is never replaced unnoticed.
//! The stored endpoint stays the exact derived object
//! `<normalized root>hspterm/config.hspterm`; users only enter a root.
use super::{
    Acknowledged, EntityTag, MAX_ENCRYPTED_BYTES, PendingUpload, PublicationCondition, RemoteRead,
    valid_last_modified,
};
use reqwest::{Client, RequestBuilder, Response, StatusCode, Url, header};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::{
    sync::{Mutex, OnceLock},
    time::Duration,
};
use tokio_util::sync::CancellationToken;
use zeroize::Zeroizing;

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
    /// guards (`precondition`), and the GET that reads the published bytes
    /// back after a PUT that returned no usable ETag (`readback`). `None` for
    /// every other request.
    pub step: Option<&'static str>,
}
/// Diagnostic names of the two GETs a publication without a server ETag needs.
const PRECONDITION: &str = "precondition";
const READBACK: &str = "readback";

/// One object URL, not a base directory. Creating parent directories is an
/// explicit server-side setup task, never an implicit sync write elsewhere.
pub struct WebDav {
    client: Client,
    endpoint: Url,
    authentication: Option<Authentication>,
    /// Outcome of the most recent request on this client (diagnostic only).
    last: Mutex<Option<RequestDiag>>,
}
/// `Confirmed` is returned only for a verified write: the server answered the
/// conditional PUT with a strong ETag, or the object was read back and holds
/// exactly the published bytes. `PreconditionFailed` means the stored content
/// is not the one this publication was built on (a 412, or another object on
/// the GET before or after the write): nothing is acknowledged, and the
/// driver re-reads and merges.
pub enum PutResponse {
    Confirmed(Acknowledged),
    PreconditionFailed,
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
            result = self.fetch(None) => result,
        }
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
        let path = self.endpoint.path().to_owned();
        let parent = match path.rfind('/') {
            Some(index) if index > 0 => &path[..index],
            _ => "/",
        };
        let mut collection = self.endpoint.clone();
        collection.set_path(parent);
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
        let mut request = self
            .authenticate(self.client.put(self.endpoint.clone()))
            .header(header::CONTENT_TYPE, "application/octet-stream");
        request = match upload.condition() {
            PublicationCondition::CreateOnly => request.header(header::IF_NONE_MATCH, "*"),
            PublicationCondition::Match(tag) => match tag.header_value() {
                Some(value) => request.header(header::IF_MATCH, value),
                // A content validator is not a server ETag. Sent as If-Match
                // it would be ignored by a server without ETags or rejected
                // forever; the GET above guards this write instead.
                None => request,
            },
        };
        // Only ciphertext enters the HTTP library. Its internal request buffer
        // cannot contain decrypted host credentials or command history.
        let sent = request.body(upload.ciphertext().to_vec()).send().await;
        let response = match sent {
            Ok(response) => response,
            Err(error) => {
                // The request may have reached storage before the failure:
                // the outcome stays unknown, the class tells a timeout apart
                // from a refused/reset connection.
                let failure = failure_class(&error);
                self.note(
                    None,
                    "PUT",
                    error.status().map(|s| s.as_u16()),
                    EtagState::NotApplicable,
                    Some(failure),
                );
                return Err(TransportError::WriteUnknown);
            }
        };
        let status = response.status();
        self.note(
            None,
            "PUT",
            Some(status.as_u16()),
            EtagState::NotApplicable,
            None,
        );
        match status {
            StatusCode::PRECONDITION_FAILED => Ok(PutResponse::PreconditionFailed),
            StatusCode::OK | StatusCode::CREATED | StatusCode::NO_CONTENT => {
                match classify_etag(&response) {
                    Ok(tag) => {
                        self.note(None, "PUT", Some(status.as_u16()), EtagState::Strong, None);
                        Ok(PutResponse::Confirmed(upload.acknowledge(tag)))
                    }
                    Err(state) => {
                        // Stored, but the response carries no usable
                        // validator (a reverse proxy or tunnel may strip
                        // it): confirm by reading the published bytes back.
                        self.note(None, "PUT", Some(status.as_u16()), state, None);
                        self.read_back(upload).await
                    }
                }
            }
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => Err(TransportError::Denied),
            // Server errors/redirects can arrive after a write reached storage.
            // Preserve the local baseline, and re-read on a future explicit run.
            _ => {
                self.note(
                    None,
                    "PUT",
                    Some(status.as_u16()),
                    EtagState::NotApplicable,
                    Some("status"),
                );
                Err(TransportError::WriteUnknown)
            }
        }
    }
    /// Whether the stored object is still the content a content validator was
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
    /// A 2xx PUT that returned no usable validator: the write is confirmed
    /// only by reading the object back and finding exactly the published
    /// bytes. The validator recorded for it is the one that GET returned.
    async fn read_back(&self, upload: PendingUpload) -> Result<PutResponse> {
        match self.fetch(Some(READBACK)).await {
            Ok(RemoteRead::Present { etag, ciphertext }) if ciphertext == upload.ciphertext() => {
                Ok(PutResponse::Confirmed(upload.acknowledge(etag)))
            }
            // The object is gone, or another writer replaced it between this
            // write and the read-back. The published bytes are not the stored
            // content, so nothing is acknowledged: the driver re-reads and
            // merges, exactly as after a lost If-Match.
            Ok(_) => {
                self.rejected(READBACK, "mismatch");
                Ok(PutResponse::PreconditionFailed)
            }
            // The server accepted the PUT, so the write may have landed; only
            // its verification failed. The read's own class stays in the note.
            Err(_) => Err(TransportError::WriteUnknown),
        }
    }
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
