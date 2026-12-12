use super::*;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    task::JoinHandle,
};

async fn read_request(stream: &mut TcpStream) -> Vec<u8> {
    let mut request = Vec::new();
    let mut chunk = [0; 4096];
    loop {
        let n = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut chunk))
            .await
            .unwrap()
            .unwrap();
        assert!(n > 0, "synthetic peer closed before complete request");
        request.extend_from_slice(&chunk[..n]);
        assert!(request.len() < 64 * 1024);
        if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
            let headers = std::str::from_utf8(&request[..end]).unwrap();
            let length = headers
                .lines()
                .find_map(|line| {
                    line.split_once(':')
                        .filter(|(k, _)| k.eq_ignore_ascii_case("content-length"))
                        .map(|(_, v)| v.trim().parse::<usize>().unwrap())
                })
                .unwrap_or(0);
            if request.len() >= end + 4 + length {
                break;
            }
        }
    }
    request
}
async fn server(reply: Vec<u8>) -> (String, JoinHandle<Vec<u8>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = tokio::time::timeout(Duration::from_secs(5), listener.accept())
            .await
            .unwrap()
            .unwrap();
        let request = read_request(&mut stream).await;
        tokio::time::timeout(Duration::from_secs(5), stream.write_all(&reply))
            .await
            .unwrap()
            .unwrap();
        stream.shutdown().await.unwrap();
        request
    });
    (format!("http://{address}/private-object.hspconfig"), worker)
}
/// Serves one connection per request, each with its own raw reply, in order
/// (the client opens a new connection for every request). Returns the
/// requests exactly as received, in the same order.
async fn sequence(replies: Vec<Vec<u8>>) -> (String, JoinHandle<Vec<Vec<u8>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        let mut requests = Vec::new();
        for reply in replies {
            let (mut stream, _) = tokio::time::timeout(Duration::from_secs(5), listener.accept())
                .await
                .unwrap()
                .unwrap();
            requests.push(read_request(&mut stream).await);
            tokio::time::timeout(Duration::from_secs(5), stream.write_all(&reply))
                .await
                .unwrap()
                .unwrap();
            stream.shutdown().await.unwrap();
        }
        requests
    });
    (format!("http://{address}/private-object.hspconfig"), worker)
}
fn client(endpoint: &str) -> WebDav {
    WebDav::new(
        endpoint,
        Some(Authentication {
            username: "synthetic-user".into(),
            password: Zeroizing::new("synthetic-webdav-password".into()),
        }),
        None,
        3,
    )
    .unwrap()
}
fn response(status: &str, headers: &str, body: &[u8]) -> Vec<u8> {
    let mut bytes = format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n{headers}\r\n",
        body.len()
    )
    .into_bytes();
    bytes.extend_from_slice(body);
    bytes
}
fn upload(condition: PublicationCondition) -> PendingUpload {
    // HTTP-only fixture. The envelope protocol is separately covered by the
    // authenticated exchange test; these bytes are not claimed as valid E2E.
    super::super::exchange::http_fixture_upload(condition)
}
/// The fixture upload's bytes, as a 200 reply that carries no validator.
const PUBLISHED: &[u8] = &[0x81, 0x93, 0x67];
/// A reply that carries no validator header at all (no ETag, no
/// Last-Modified), the way a proxy leaves a plain answer.
fn without_validator(status: &str, body: &[u8]) -> Vec<u8> {
    let mut bytes = format!(
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )
    .into_bytes();
    bytes.extend_from_slice(body);
    bytes
}
fn has_header(request: &[u8], name: &str) -> bool {
    let end = request.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let name = format!("{}:", name.to_ascii_lowercase());
    std::str::from_utf8(&request[..end])
        .unwrap()
        .lines()
        .any(|line| line.to_ascii_lowercase().starts_with(&name))
}
#[tokio::test]
async fn bounded_get_keeps_strong_validator_and_does_not_expose_authentication_as_url_or_body() {
    let (url, worker) = server(response(
        "200 OK",
        "ETag: \"synthetic-get\"\r\n",
        &[0x83, 0x45, 0x21],
    ))
    .await;
    let read = client(&url).read(&CancellationToken::new()).await.unwrap();
    let RemoteRead::Present { etag, ciphertext } = read else {
        panic!("expected existing synthetic object")
    };
    assert!(!etag.is_content());
    assert_eq!(etag.header_value(), Some("\"synthetic-get\""));
    assert_eq!(ciphertext, [0x83, 0x45, 0x21]);
    let request = worker.await.unwrap();
    let text = std::str::from_utf8(&request).unwrap().to_lowercase();
    assert!(text.starts_with("get /private-object.hspconfig http/1.1\r\n"));
    assert!(text.contains("authorization: basic "));
    assert!(text.contains("accept-encoding: identity"));
    assert!(!text.contains("synthetic-webdav-password"));
}
#[tokio::test]
async fn absence_requires_404_and_redirects_partial_or_encoded_data_are_never_applied() {
    for (status, headers, missing) in [
        ("404 Not Found", "", true),
        ("401 Unauthorized", "", false),
        (
            "302 Found",
            "Location: https://unrelated-fixture.invalid/private\r\n",
            false,
        ),
        ("206 Partial Content", "ETag: \"partial\"\r\n", false),
        ("200 OK", "ETag: \"one\"\r\nETag: \"two\"\r\n", false),
        (
            "200 OK",
            "ETag: \"one\"\r\nContent-Encoding: gzip\r\n",
            false,
        ),
        ("200 OK", "ETag: \"unterminated\r\n", false),
        ("500 Internal Server Error", "", false),
    ] {
        let (url, worker) = server(response(status, headers, b"synthetic-server-body")).await;
        let result = client(&url).read(&CancellationToken::new()).await;
        if missing {
            assert!(matches!(result, Ok(RemoteRead::Missing)));
        } else {
            assert!(result.is_err());
        }
        worker.await.unwrap();
    }
    let oversized = format!(
        "HTTP/1.1 200 OK\r\nETag: \"too-large\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        MAX_ENCRYPTED_BYTES + 1
    );
    let (url, worker) = server(oversized.into_bytes()).await;
    assert!(matches!(
        client(&url).read(&CancellationToken::new()).await,
        Err(TransportError::Capacity)
    ));
    worker.await.unwrap();
}
/// A server that sends no strong ETag (absent, or the weak form a proxy may
/// leave behind) is still readable: the content itself becomes the validator.
/// It is never an `If-Match` value, and its ledger spelling round-trips.
#[tokio::test]
async fn a_get_without_a_strong_etag_yields_the_content_validator() {
    for (headers, modified) in [
        ("", None),
        ("ETag: W/\"weak\"\r\n", None),
        (
            "Last-Modified: Fri, 12 Dec 2026 12:33:16 GMT\r\n",
            Some("Fri, 12 Dec 2026 12:33:16 GMT"),
        ),
        ("Last-Modified: \u{e9}\r\n", None),
    ] {
        let (url, worker) = server(response("200 OK", headers, PUBLISHED)).await;
        let RemoteRead::Present { etag, ciphertext } =
            client(&url).read(&CancellationToken::new()).await.unwrap()
        else {
            panic!("the object must be readable without a strong ETag")
        };
        assert_eq!(ciphertext, PUBLISHED);
        assert!(etag.is_content(), "{headers}");
        assert_eq!(etag.header_value(), None, "{headers}");
        assert!(
            EntityTag::decode(&etag.encode()).unwrap() == etag,
            "{headers}"
        );
        assert_eq!(
            etag.encode().contains(";last-modified="),
            modified.is_some(),
            "{headers}"
        );
        worker.await.unwrap();
    }
    // Only a well-formed content validator is accepted back.
    for stored in [
        "hspterm-sha256:",
        "hspterm-sha256:zz",
        "hspterm-sha256:abc;last-modified=",
        "\"unterminated",
    ] {
        assert!(EntityTag::decode(stored).is_err(), "{stored}");
    }
    let legacy = EntityTag::decode("\"synthetic-etag\"").unwrap();
    assert!(!legacy.is_content());
    assert_eq!(legacy.header_value(), Some("\"synthetic-etag\""));
    // Two content validators match by digest, whatever Last-Modified says.
    let digest = sha256_hex(PUBLISHED);
    let first = EntityTag::content(digest.clone(), None);
    let second = EntityTag::content(digest, Some("Fri, 12 Dec 2026 12:33:16 GMT".into()));
    assert!(first.same_content(&second));
    assert!(!first.same_content(&EntityTag::content(sha256_hex(b"other"), None)));
    assert!(!first.same_content(&legacy));
}
fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
#[tokio::test]
async fn writes_send_exact_conditions_and_a_412_cannot_advance_the_baseline() {
    for condition in [
        PublicationCondition::CreateOnly,
        PublicationCondition::Match(EntityTag::parse("\"prior\"").unwrap()),
    ] {
        let create = matches!(condition, PublicationCondition::CreateOnly);
        let (url, worker) = server(response("201 Created", "ETag: \"saved\"\r\n", b"")).await;
        let PutResponse::Confirmed(acknowledged) = client(&url)
            .publish(upload(condition), &CancellationToken::new())
            .await
            .unwrap()
        else {
            panic!("a PUT answered with a strong ETag is confirmed without a read-back")
        };
        assert_eq!(acknowledged.etag.header_value(), Some("\"saved\""));
        let bytes = worker.await.unwrap();
        let text = String::from_utf8_lossy(&bytes).to_lowercase();
        if create {
            assert!(text.contains("if-none-match: *\r\n"));
            assert!(!text.contains("if-match:"));
        } else {
            assert!(text.contains("if-match: \"prior\"\r\n"));
            assert!(!text.contains("if-none-match:"));
        }
        assert!(bytes.ends_with(PUBLISHED));
    }
    let (url, worker) = server(response("412 Precondition Failed", "", b"")).await;
    assert!(matches!(
        client(&url)
            .publish(
                upload(PublicationCondition::CreateOnly),
                &CancellationToken::new()
            )
            .await
            .unwrap(),
        PutResponse::PreconditionFailed
    ));
    worker.await.unwrap();
}
/// Refused, denied and failed writes keep their meaning; none of them is
/// followed by a read-back.
#[tokio::test]
async fn denied_and_failed_puts_are_unchanged_and_never_read_back() {
    for (status, error) in [
        ("401 Unauthorized", "denied"),
        ("403 Forbidden", "denied"),
        ("500 Internal Server Error", "write_unknown"),
        ("302 Found", "write_unknown"),
        ("409 Conflict", "write_unknown"),
    ] {
        let (url, worker) = server(without_validator(status, b"")).await;
        let result = client(&url)
            .publish(
                upload(PublicationCondition::CreateOnly),
                &CancellationToken::new(),
            )
            .await;
        match error {
            "denied" => assert!(matches!(result, Err(TransportError::Denied)), "{status}"),
            _ => assert!(
                matches!(result, Err(TransportError::WriteUnknown)),
                "{status}"
            ),
        }
        worker.await.unwrap();
    }
    // A PUT that cannot connect at all: the outcome is unknown, no read-back.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}/object", listener.local_addr().unwrap());
    let transport = client(&endpoint);
    drop(listener);
    assert!(matches!(
        transport
            .publish(
                upload(PublicationCondition::CreateOnly),
                &CancellationToken::new()
            )
            .await,
        Err(TransportError::WriteUnknown)
    ));
}
/// The reported deployment: the PUT succeeds with 201 but a reverse proxy
/// strips the ETag from its response. The publication is confirmed by the GET
/// that follows, and the recorded validator is the one that GET returned.
#[tokio::test]
async fn a_put_without_an_etag_is_confirmed_by_reading_the_published_bytes_back() {
    // GET still carries a strong ETag: it becomes the validator, exactly as
    // if the PUT had answered with it.
    let (url, worker) = sequence(vec![
        without_validator("201 Created", b""),
        response("200 OK", "ETag: \"dav-after\"\r\n", PUBLISHED),
    ])
    .await;
    let transport = client(&url);
    let PutResponse::Confirmed(acknowledged) = transport
        .publish(
            upload(PublicationCondition::CreateOnly),
            &CancellationToken::new(),
        )
        .await
        .unwrap()
    else {
        panic!("the stored bytes must confirm the publication")
    };
    assert!(!acknowledged.etag.is_content());
    assert_eq!(acknowledged.etag.header_value(), Some("\"dav-after\""));
    // A confirmed publication writes no failure line; the recorded last
    // request is simply the verifying GET.
    assert_eq!(transport.diagnostic().unwrap().step, Some("readback"));
    let requests = worker.await.unwrap();
    assert_eq!(requests.len(), 2);
    assert!(has_header(&requests[0], "If-None-Match"));
    assert!(requests[1].starts_with(b"GET /private-object.hspconfig "));
    assert!(!has_header(&requests[1], "If-Match"));
    assert!(!has_header(&requests[1], "If-None-Match"));

    // GET carries no validator either: the content digest becomes it.
    let (url, worker) = sequence(vec![
        without_validator("204 No Content", b""),
        response(
            "200 OK",
            "Last-Modified: Fri, 12 Dec 2026 12:33:16 GMT\r\n",
            PUBLISHED,
        ),
    ])
    .await;
    let PutResponse::Confirmed(acknowledged) = client(&url)
        .publish(
            upload(PublicationCondition::CreateOnly),
            &CancellationToken::new(),
        )
        .await
        .unwrap()
    else {
        panic!("the stored bytes must confirm the publication")
    };
    assert!(acknowledged.etag.is_content());
    assert_eq!(acknowledged.etag.header_value(), None);
    assert_eq!(
        acknowledged.etag.encode(),
        format!(
            "hspterm-sha256:{};last-modified=Fri, 12 Dec 2026 12:33:16 GMT",
            sha256_hex(PUBLISHED)
        )
    );
    worker.await.unwrap();
}
/// A 2xx PUT whose bytes are not what the server stores afterwards is not a
/// confirmed publication: another writer replaced the object (or it is gone),
/// which is the remote race a lost If-Match reports.
#[tokio::test]
async fn a_read_back_that_differs_reports_the_remote_race_without_acknowledging() {
    for (reply, status) in [
        (response("200 OK", "", b"another writer"), Some(200)),
        (without_validator("404 Not Found", b""), Some(404)),
    ] {
        let (url, worker) = sequence(vec![without_validator("201 Created", b""), reply]).await;
        let transport = client(&url);
        assert!(matches!(
            transport
                .publish(
                    upload(PublicationCondition::CreateOnly),
                    &CancellationToken::new()
                )
                .await
                .unwrap(),
            PutResponse::PreconditionFailed
        ));
        let diagnostic = transport.diagnostic().unwrap();
        assert_eq!(
            (diagnostic.method, diagnostic.status, diagnostic.step),
            ("GET", status, Some("readback"))
        );
        assert_eq!(diagnostic.failure, Some("mismatch"));
        worker.await.unwrap();
    }
}
/// The write was accepted but could not be verified: the outcome stays
/// unknown, exactly like a PUT whose response never arrived.
#[tokio::test]
async fn a_failed_read_back_leaves_the_accepted_write_unknown() {
    for reply in [
        without_validator("500 Internal Server Error", b""),
        without_validator("401 Unauthorized", b""),
        without_validator("403 Forbidden", b""),
    ] {
        let (url, worker) = sequence(vec![without_validator("201 Created", b""), reply]).await;
        let transport = client(&url);
        assert!(matches!(
            transport
                .publish(
                    upload(PublicationCondition::CreateOnly),
                    &CancellationToken::new()
                )
                .await,
            Err(TransportError::WriteUnknown)
        ));
        assert_eq!(transport.diagnostic().unwrap().step, Some("readback"));
        worker.await.unwrap();
    }
    // The verifying GET itself fails on the transport.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}/object", listener.local_addr().unwrap());
    let transport = client(&endpoint);
    tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let _ = read_request(&mut stream).await;
        let _ = stream
            .write_all(&without_validator("201 Created", b""))
            .await;
    });
    assert!(matches!(
        transport
            .publish(
                upload(PublicationCondition::CreateOnly),
                &CancellationToken::new()
            )
            .await,
        Err(TransportError::WriteUnknown)
    ));
    assert_eq!(transport.diagnostic().unwrap().step, Some("readback"));
}
/// Without a strong server ETag a later publication cannot be an `If-Match`:
/// the stored content is compared by GET first, the PUT carries no validator,
/// and the published bytes are read back. Another device's write found by the
/// comparison is reported like a 412, before anything is sent.
#[tokio::test]
async fn without_a_strong_etag_a_publication_compares_then_writes_then_verifies() {
    let base = EntityTag::content(sha256_hex(b"stored-before"), None);
    let (url, worker) = sequence(vec![
        without_validator("200 OK", b"stored-before"),
        without_validator("201 Created", b""),
        without_validator("200 OK", PUBLISHED),
    ])
    .await;
    let PutResponse::Confirmed(acknowledged) = client(&url)
        .publish(
            upload(PublicationCondition::Match(base.clone())),
            &CancellationToken::new(),
        )
        .await
        .unwrap()
    else {
        panic!("an unchanged object and a verified write confirm the publication")
    };
    assert!(acknowledged.etag.is_content());
    assert!(
        acknowledged
            .etag
            .same_content(&EntityTag::content(sha256_hex(PUBLISHED), None))
    );
    let requests = worker.await.unwrap();
    assert_eq!(requests.len(), 3);
    for (index, request) in requests.iter().enumerate() {
        let expected = match index {
            0 => "GET",
            1 => "PUT",
            _ => "GET",
        };
        assert!(
            request.starts_with(format!("{expected} /private-object.hspconfig ").as_bytes()),
            "{index}"
        );
        assert!(!has_header(request, "If-Match"), "{index}");
        assert!(!has_header(request, "If-None-Match"), "{index}");
    }
    assert!(requests[1].ends_with(PUBLISHED));

    // The object changed since the read this upload was merged on: the
    // comparison reports it and no write is attempted.
    for (reply, failure) in [
        (
            without_validator("200 OK", b"another device"),
            Some("mismatch"),
        ),
        (without_validator("404 Not Found", b""), Some("missing")),
    ] {
        let (url, worker) = sequence(vec![reply]).await;
        let transport = client(&url);
        assert!(matches!(
            transport
                .publish(
                    upload(PublicationCondition::Match(base.clone())),
                    &CancellationToken::new()
                )
                .await
                .unwrap(),
            PutResponse::PreconditionFailed
        ));
        let diagnostic = transport.diagnostic().unwrap();
        assert_eq!(diagnostic.step, Some("precondition"));
        assert_eq!(diagnostic.failure, failure);
        assert_eq!(worker.await.unwrap().len(), 1, "no PUT was sent");
    }

    // A comparison read that fails is the read's own error: nothing was sent.
    let (url, worker) = sequence(vec![without_validator("401 Unauthorized", b"")]).await;
    assert!(matches!(
        client(&url)
            .publish(
                upload(PublicationCondition::Match(base.clone())),
                &CancellationToken::new()
            )
            .await,
        Err(TransportError::Denied)
    ));
    assert_eq!(worker.await.unwrap().len(), 1);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}/object", listener.local_addr().unwrap());
    let transport = client(&endpoint);
    drop(listener);
    assert!(matches!(
        transport
            .publish(
                upload(PublicationCondition::Match(base)),
                &CancellationToken::new()
            )
            .await,
        Err(TransportError::Network)
    ));
}
#[tokio::test]
async fn cancellation_does_not_launch_a_request_and_config_rejects_unsupported_schemes_or_userinfo()
{
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!("http://{}/object", listener.local_addr().unwrap());
    let transport = client(&endpoint);
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        transport.read(&cancel).await,
        Err(TransportError::Cancelled)
    ));
    for condition in [
        PublicationCondition::CreateOnly,
        PublicationCondition::Match(EntityTag::content(sha256_hex(b"x"), None)),
    ] {
        assert!(matches!(
            transport.publish(upload(condition), &cancel).await,
            Err(TransportError::WriteUnknown)
        ));
    }
    assert!(
        tokio::time::timeout(Duration::from_millis(30), listener.accept())
            .await
            .is_err()
    );
    for endpoint in [
        "ftp://127.0.0.1/object",
        "https://user:password@fixture.invalid/object",
        "https://fixture.invalid/object?secret=value",
        "https://fixture.invalid/dir/",
    ] {
        assert!(WebDav::new(endpoint, None, None, 3).is_err());
    }
}

#[tokio::test]
async fn an_explicit_http_proxy_failure_never_falls_back_to_the_target_socket() {
    let target = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let (proxy_url, worker) = server(response("407 Proxy Authentication Required", "", b"")).await;
    let mut proxy_address = Url::parse(&proxy_url).unwrap();
    proxy_address.set_path("");
    let endpoint = format!("http://{}/object", target.local_addr().unwrap());
    let transport = WebDav::new(
        &endpoint,
        None,
        Some(IndependentProxy {
            address: proxy_address.to_string(),
            username: Some("synthetic-proxy-user".into()),
            password: Zeroizing::new("synthetic-proxy-pass".into()),
        }),
        3,
    )
    .unwrap();
    assert!(transport.read(&CancellationToken::new()).await.is_err());
    let request = worker.await.unwrap();
    let text = String::from_utf8_lossy(&request).to_lowercase();
    assert!(text.contains("proxy-authorization: basic "));
    assert!(!text.contains("synthetic-proxy-pass"));
    assert!(
        tokio::time::timeout(Duration::from_millis(30), target.accept())
            .await
            .is_err()
    );
}

#[tokio::test]
async fn socks5_authentication_and_target_dns_stay_on_the_independent_proxy() {
    let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = proxy.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        let (mut peer, _) = proxy.accept().await.unwrap();
        let mut prefix = [0; 2];
        peer.read_exact(&mut prefix).await.unwrap();
        assert_eq!(prefix[0], 5);
        let mut methods = vec![0; prefix[1] as usize];
        peer.read_exact(&mut methods).await.unwrap();
        assert!(methods.contains(&2));
        peer.write_all(&[5, 2]).await.unwrap();
        peer.read_exact(&mut prefix).await.unwrap();
        assert_eq!(prefix[0], 1);
        let mut username = vec![0; prefix[1] as usize];
        peer.read_exact(&mut username).await.unwrap();
        let length = peer.read_u8().await.unwrap();
        let mut password = vec![0; length as usize];
        peer.read_exact(&mut password).await.unwrap();
        assert_eq!(username.as_slice(), b"synthetic-proxy-user");
        assert_eq!(password.as_slice(), b"synthetic-proxy-pass");
        peer.write_all(&[1, 0]).await.unwrap();
        let mut command = [0; 4];
        peer.read_exact(&mut command).await.unwrap();
        assert_eq!(command, [5, 1, 0, 3]);
        let length = peer.read_u8().await.unwrap();
        let mut domain = vec![0; length as usize];
        peer.read_exact(&mut domain).await.unwrap();
        assert_eq!(domain.as_slice(), b"socks-target-fixture.invalid");
        let port = peer.read_u16().await.unwrap();
        assert_eq!(port, 443);
        // Explicit proxy refusal; no target DNS or direct retry is permitted.
        peer.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
            .await
            .unwrap();
    });
    let transport = WebDav::new(
        "https://socks-target-fixture.invalid/object",
        None,
        Some(IndependentProxy {
            address: format!("socks5h://{address}"),
            username: Some("synthetic-proxy-user".into()),
            password: Zeroizing::new("synthetic-proxy-pass".into()),
        }),
        3,
    )
    .unwrap();
    assert!(transport.read(&CancellationToken::new()).await.is_err());
    tokio::time::timeout(Duration::from_secs(5), worker)
        .await
        .unwrap()
        .unwrap();
}

#[test]
fn public_webdav_accepts_explicit_http_without_relaxing_url_boundaries() {
    for endpoint in [
        "http://127.0.0.1/object",
        "http://dav.internal/config.enc",
        "https://dav.internal/config.enc",
    ] {
        assert!(WebDav::new(endpoint, None, None, 3).is_ok());
        assert!(checked_endpoint(endpoint).is_ok());
    }
    for endpoint in [
        "http://user:secret@dav.internal/object",
        "http://dav.internal/dir/",
        "http://dav.internal/object?token=x",
        "file:///tmp/object",
    ] {
        assert!(checked_endpoint(endpoint).is_err());
    }
}

#[test]
fn roots_normalize_to_one_object_and_derivation_rejects_ambiguous_input() {
    for (root, object) in [
        (
            "https://dav.internal",
            "https://dav.internal/hspterm/config.hspterm",
        ),
        (
            "https://dav.internal/",
            "https://dav.internal/hspterm/config.hspterm",
        ),
        (
            "http://127.0.0.1:8443/dav",
            "http://127.0.0.1:8443/dav/hspterm/config.hspterm",
        ),
        (
            "http://127.0.0.1:8443/dav/",
            "http://127.0.0.1:8443/dav/hspterm/config.hspterm",
        ),
    ] {
        assert_eq!(derive_object(root).unwrap(), object);
    }
    for root in [
        "ftp://dav.internal",
        "https://user:secret@dav.internal",
        "https://dav.internal/?token=x",
        "https://dav.internal/#section",
        "not a url",
    ] {
        assert!(checked_root(root).is_err());
        assert!(derive_object(root).is_err());
    }
}

#[tokio::test]
async fn first_sync_collection_creation_is_explicit_single_and_fail_closed() {
    for (status, ready) in [
        ("201 Created", true),
        ("405 Method Not Allowed", true),
        ("200 OK", true),
        ("204 No Content", true),
        ("409 Conflict", false),
        ("404 Not Found", false),
        ("500 Internal Server Error", false),
    ] {
        let (url, worker) = server(response(status, "", b"")).await;
        let result = client(&url)
            .ensure_collection(&CancellationToken::new())
            .await;
        assert_eq!(result.is_ok(), ready, "{status}");
        let request = worker.await.unwrap();
        let text = String::from_utf8_lossy(&request).to_lowercase();
        assert!(text.starts_with("mkcol / http/1.1\r\n"), "{status}");
        assert!(text.contains("authorization: basic "), "{status}");
    }
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let endpoint = format!(
        "http://{}/dav/hspterm/config.hspterm",
        listener.local_addr().unwrap()
    );
    let transport = client(&endpoint);
    let cancel = CancellationToken::new();
    cancel.cancel();
    assert!(matches!(
        transport.ensure_collection(&cancel).await,
        Err(TransportError::Cancelled)
    ));
    assert!(
        tokio::time::timeout(Duration::from_millis(30), listener.accept())
            .await
            .is_err()
    );
}
