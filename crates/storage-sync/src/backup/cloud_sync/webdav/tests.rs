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
/// The request line's method and path.
fn request_line(request: &[u8]) -> (String, String) {
    let end = request.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let mut parts = std::str::from_utf8(&request[..end])
        .unwrap()
        .lines()
        .next()
        .unwrap()
        .split(' ');
    (
        parts.next().unwrap().to_owned(),
        parts.next().unwrap().to_owned(),
    )
}
/// A request header's value, when present.
fn header_value(request: &[u8], name: &str) -> Option<String> {
    let end = request.windows(4).position(|w| w == b"\r\n\r\n")?;
    std::str::from_utf8(&request[..end])
        .ok()?
        .lines()
        .skip(1)
        .find_map(|line| {
            let (key, value) = line.split_once(':')?;
            key.eq_ignore_ascii_case(name)
                .then(|| value.trim().to_owned())
        })
}
fn methods(requests: &[Vec<u8>]) -> Vec<String> {
    requests.iter().map(|r| request_line(r).0).collect()
}
fn paths(requests: &[Vec<u8>]) -> Vec<String> {
    requests.iter().map(|r| request_line(r).1).collect()
}
const OBJECT: &str = "/private-object.hspconfig";
/// The path of a publication temporary of `OBJECT` (`.hsptmp-` + 32 hex).
fn is_temporary(path: &str) -> bool {
    path.strip_prefix(OBJECT)
        .and_then(|rest| rest.strip_prefix(".hsptmp-"))
        .is_some_and(|suffix| {
            suffix.len() == 32
                && suffix
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
}
/// A HEAD answer: the headers describe the stored object, no body follows.
fn head(headers: &str, len: usize) -> Vec<u8> {
    format!("HTTP/1.1 200 OK\r\nContent-Length: {len}\r\nConnection: close\r\n{headers}\r\n")
        .into_bytes()
}
/// A MOVE that replaced the object, and the DELETE of a temporary the MOVE
/// already consumed.
const MOVED: &[u8] = b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
const GONE: &[u8] = b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
/// The staged publication's first two answers: the temporary's PUT, the MOVE.
fn staged(tail: Vec<Vec<u8>>) -> Vec<Vec<u8>> {
    let mut replies = vec![
        response("201 Created", "ETag: \"staged\"\r\n", b""),
        MOVED.to_vec(),
    ];
    replies.extend(tail);
    replies
}

/// A publication never writes the object's own path: the ciphertext goes to
/// a random temporary beside it (with its Content-Length and no condition),
/// the MOVE replaces the object under the publication's condition, and the
/// HEAD of the final path must report the published length. The validator
/// recorded is the one the final path carries, never the temporary's.
#[tokio::test]
async fn a_publication_stages_a_temporary_then_moves_it_into_place_and_verifies_its_length() {
    for (condition, overwrite, guarded) in [
        (PublicationCondition::CreateOnly, "F", false),
        (
            PublicationCondition::Match(EntityTag::parse("\"prior\"").unwrap()),
            "T",
            true,
        ),
    ] {
        let (url, worker) = sequence(staged(vec![head("ETag: \"final\"\r\n", 3)])).await;
        let PutResponse::Confirmed(acknowledged) = client(&url)
            .publish(upload(condition), &CancellationToken::new())
            .await
            .unwrap()
        else {
            panic!("a verified publication is confirmed without a read-back")
        };
        assert_eq!(acknowledged.etag.header_value(), Some("\"final\""));
        let requests = worker.await.unwrap();
        assert_eq!(methods(&requests), ["PUT", "MOVE", "HEAD"]);
        let paths = paths(&requests);
        assert!(is_temporary(&paths[0]), "{}", paths[0]);
        assert_eq!(paths[1], paths[0], "the MOVE source is the temporary");
        assert_eq!(paths[2], OBJECT);
        // Only ciphertext enters the library, under its full declared length.
        assert!(requests[0].ends_with(PUBLISHED));
        assert_eq!(
            header_value(&requests[0], "Content-Length").as_deref(),
            Some("3")
        );
        assert_eq!(
            header_value(&requests[0], "Content-Type").as_deref(),
            Some("application/octet-stream")
        );
        assert!(!has_header(&requests[0], "If-None-Match"));
        assert!(
            !has_header(&requests[0], "If-Match"),
            "a fresh name needs no condition"
        );
        assert_eq!(
            header_value(&requests[1], "Destination").as_deref(),
            Some(url.as_str())
        );
        assert_eq!(
            header_value(&requests[1], "Overwrite").as_deref(),
            Some(overwrite)
        );
        assert_eq!(has_header(&requests[1], "If-Match"), guarded);
        if guarded {
            assert_eq!(
                header_value(&requests[1], "If-Match").as_deref(),
                Some("\"prior\"")
            );
        }
        assert!(!has_header(&requests[2], "If-Match"));
        assert!(requests[2].ends_with(b"\r\n\r\n"), "a HEAD carries no body");
    }
}

/// A lost race on the MOVE is a 412 like a lost conditional PUT: nothing is
/// acknowledged, the baseline does not advance, and the temporary is removed.
#[tokio::test]
async fn a_refused_move_cannot_advance_the_baseline_and_removes_the_temporary() {
    for (condition, reply, failure) in [
        (
            PublicationCondition::Match(EntityTag::parse("\"prior\"").unwrap()),
            response("200 OK", "ETag: \"other\"\r\n", b"another writer"),
            "mismatch",
        ),
        (
            PublicationCondition::CreateOnly,
            response(
                "200 OK",
                "ETag: \"created-elsewhere\"\r\n",
                b"another writer",
            ),
            "exists",
        ),
    ] {
        let (url, worker) = sequence(vec![
            response("201 Created", "", b""),
            response("412 Precondition Failed", "", b""),
            reply,
            GONE.to_vec(),
        ])
        .await;
        let transport = client(&url);
        assert!(matches!(
            transport
                .publish(upload(condition), &CancellationToken::new())
                .await
                .unwrap(),
            PutResponse::PreconditionFailed
        ));
        // The GET that told the genuine 412 from a spurious one is the
        // request that rejected the publication.
        let diagnostic = transport.diagnostic().unwrap();
        assert_eq!(
            (
                diagnostic.method,
                diagnostic.status,
                diagnostic.step,
                diagnostic.failure
            ),
            ("GET", Some(200), Some("precondition"), Some(failure))
        );
        let requests = worker.await.unwrap();
        assert_eq!(methods(&requests), ["PUT", "MOVE", "GET", "DELETE"]);
        let paths = paths(&requests);
        assert_eq!(paths[1], paths[0]);
        assert_eq!(paths[2], OBJECT);
        assert_eq!(paths[3], paths[0], "the temporary is removed, nothing else");
    }
}

/// A server that evaluates `If-Match` on the SOURCE of a MOVE refuses every
/// conditional move while the object is untouched. The object is read to
/// tell that apart from a real race, and the MOVE is repeated without a
/// condition; a second refusal is the remote race.
#[tokio::test]
async fn a_move_refused_while_the_object_is_unchanged_is_repeated_without_a_condition() {
    let prior = EntityTag::parse("\"prior\"").unwrap();
    let (url, worker) = sequence(vec![
        response("201 Created", "", b""),
        response("412 Precondition Failed", "", b""),
        response("200 OK", "ETag: \"prior\"\r\n", b"stored-before"),
        MOVED.to_vec(),
        head("ETag: \"whole\"\r\n", 3),
    ])
    .await;
    let PutResponse::Confirmed(acknowledged) = client(&url)
        .publish(
            upload(PublicationCondition::Match(prior.clone())),
            &CancellationToken::new(),
        )
        .await
        .unwrap()
    else {
        panic!("the object was the expected one; the repeated MOVE publishes")
    };
    assert_eq!(acknowledged.etag.header_value(), Some("\"whole\""));
    let requests = worker.await.unwrap();
    assert_eq!(methods(&requests), ["PUT", "MOVE", "GET", "MOVE", "HEAD"]);
    let paths = paths(&requests);
    assert_eq!(paths[3], paths[0], "the same temporary is moved again");
    assert_eq!(
        header_value(&requests[1], "If-Match").as_deref(),
        Some("\"prior\"")
    );
    assert!(!has_header(&requests[3], "If-Match"));
    assert_eq!(
        header_value(&requests[3], "Overwrite").as_deref(),
        Some("T")
    );

    // A first creation refused while the object is still absent.
    let (url, worker) = sequence(vec![
        response("201 Created", "", b""),
        response("412 Precondition Failed", "", b""),
        without_validator("404 Not Found", b""),
        MOVED.to_vec(),
        head("ETag: \"created\"\r\n", 3),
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
        panic!("nothing exists at the object's path; the repeated MOVE publishes")
    };
    assert_eq!(acknowledged.etag.header_value(), Some("\"created\""));
    let requests = worker.await.unwrap();
    assert_eq!(methods(&requests), ["PUT", "MOVE", "GET", "MOVE", "HEAD"]);
    assert!(!has_header(&requests[3], "If-Match"));
    assert!(!has_header(&requests[3], "If-None-Match"));

    // The repeated MOVE is refused as well: the remote race.
    let (url, worker) = sequence(vec![
        response("201 Created", "", b""),
        response("412 Precondition Failed", "", b""),
        response("200 OK", "ETag: \"prior\"\r\n", b"stored-before"),
        response("412 Precondition Failed", "", b""),
        GONE.to_vec(),
    ])
    .await;
    let transport = client(&url);
    assert!(matches!(
        transport
            .publish(
                upload(PublicationCondition::Match(prior)),
                &CancellationToken::new(),
            )
            .await
            .unwrap(),
        PutResponse::PreconditionFailed
    ));
    let requests = worker.await.unwrap();
    assert_eq!(methods(&requests), ["PUT", "MOVE", "GET", "MOVE", "DELETE"]);
}

/// A server without MOVE (405/501), or one that refuses a sibling name while
/// accepting the object's own path, gets the direct conditional PUT followed
/// by the same HEAD check of the stored length.
#[tokio::test]
async fn a_server_without_move_falls_back_to_the_verified_direct_put() {
    for (answer, moved) in [
        ("405 Method Not Allowed", true),
        ("501 Not Implemented", true),
        ("403 Forbidden", false),
        ("404 Not Found", false),
    ] {
        // The temporary is stored first wherever the MOVE is what fails;
        // a refused sibling name fails the PUT itself.
        let mut replies = Vec::new();
        if moved {
            replies.push(response("201 Created", "", b""));
        }
        replies.push(response(answer, "", b""));
        if moved {
            replies.push(MOVED.to_vec());
        }
        replies.extend([
            response("204 No Content", "ETag: \"direct\"\r\n", b""),
            head("ETag: \"direct\"\r\n", 3),
        ]);
        let (url, worker) = sequence(replies).await;
        let PutResponse::Confirmed(acknowledged) = client(&url)
            .publish(
                upload(PublicationCondition::CreateOnly),
                &CancellationToken::new(),
            )
            .await
            .unwrap()
        else {
            panic!("{answer}: the direct PUT publishes")
        };
        assert_eq!(acknowledged.etag.header_value(), Some("\"direct\""));
        let requests = worker.await.unwrap();
        let expected: Vec<&str> = if moved {
            vec!["PUT", "MOVE", "DELETE", "PUT", "HEAD"]
        } else {
            vec!["PUT", "PUT", "HEAD"]
        };
        assert_eq!(methods(&requests), expected, "{answer}");
        assert!(is_temporary(&paths(&requests)[0]), "{answer}");
        let direct = &requests[expected.len() - 2];
        assert!(direct.starts_with(b"PUT /private-object.hspconfig HTTP/1.1\r\n"));
        assert!(has_header(direct, "If-None-Match"), "{answer}");
        assert_eq!(header_value(direct, "Content-Length").as_deref(), Some("3"));
        assert!(requests[expected.len() - 1].starts_with(b"HEAD /private-object.hspconfig "));
    }

    // The direct PUT landed with another length: the same conditional PUT is
    // sent once more and verified again.
    let prior = EntityTag::parse("\"prior\"").unwrap();
    let (url, worker) = sequence(vec![
        response("403 Forbidden", "", b""),
        response("204 No Content", "ETag: \"short\"\r\n", b""),
        head("ETag: \"short\"\r\n", 2),
        response("204 No Content", "ETag: \"whole\"\r\n", b""),
        head("ETag: \"whole\"\r\n", 3),
    ])
    .await;
    let PutResponse::Confirmed(acknowledged) = client(&url)
        .publish(
            upload(PublicationCondition::Match(prior.clone())),
            &CancellationToken::new(),
        )
        .await
        .unwrap()
    else {
        panic!("the retransmitted PUT is verified")
    };
    assert_eq!(acknowledged.etag.header_value(), Some("\"whole\""));
    let requests = worker.await.unwrap();
    assert_eq!(methods(&requests), ["PUT", "PUT", "HEAD", "PUT", "HEAD"]);
    for request in [&requests[1], &requests[3]] {
        assert_eq!(
            header_value(request, "If-Match").as_deref(),
            Some("\"prior\"")
        );
        assert!(request.ends_with(PUBLISHED));
    }
    // Still another length after the retransmission: unknown, not confirmed.
    let (url, worker) = sequence(vec![
        response("403 Forbidden", "", b""),
        response("204 No Content", "ETag: \"short\"\r\n", b""),
        head("ETag: \"short\"\r\n", 2),
        response("204 No Content", "ETag: \"short\"\r\n", b""),
        head("ETag: \"short\"\r\n", 2),
    ])
    .await;
    let transport = client(&url);
    assert!(matches!(
        transport
            .publish(
                upload(PublicationCondition::Match(prior)),
                &CancellationToken::new(),
            )
            .await,
        Err(TransportError::WriteUnknown)
    ));
    let diagnostic = transport.diagnostic().unwrap();
    assert_eq!(
        (
            diagnostic.method,
            diagnostic.status,
            diagnostic.step,
            diagnostic.failure
        ),
        ("HEAD", Some(200), Some("verify"), Some("length"))
    );
    assert_eq!(
        methods(&worker.await.unwrap()),
        ["PUT", "PUT", "HEAD", "PUT", "HEAD"]
    );
}

/// A server that accepted the MOVE but reports another length (or nothing
/// usable) at the final path gets one more attempt under a fresh temporary;
/// a second mismatch leaves the outcome unknown. A MOVE that moved leaves no
/// temporary behind; one that did not move is removed.
#[tokio::test]
async fn another_stored_length_is_attempted_once_more_under_a_fresh_temporary() {
    for (answer, failure) in [
        (head("", 2), "length"),
        (without_validator("404 Not Found", b""), "status"),
        (response("500 Internal Server Error", "", b""), "status"),
    ] {
        let (url, worker) = sequence(vec![
            response("201 Created", "", b""),
            MOVED.to_vec(),
            answer.clone(),
            response("201 Created", "", b""),
            MOVED.to_vec(),
            answer,
        ])
        .await;
        let transport = client(&url);
        assert!(matches!(
            transport
                .publish(
                    upload(PublicationCondition::CreateOnly),
                    &CancellationToken::new(),
                )
                .await,
            Err(TransportError::WriteUnknown)
        ));
        let diagnostic = transport.diagnostic().unwrap();
        assert_eq!(
            (diagnostic.method, diagnostic.step, diagnostic.failure),
            ("HEAD", Some("verify"), Some(failure))
        );
        // Both MOVEs consumed their temporary: nothing is left to remove,
        // and the second attempt staged a fresh one.
        let requests = worker.await.unwrap();
        assert_eq!(
            methods(&requests),
            ["PUT", "MOVE", "HEAD", "PUT", "MOVE", "HEAD"]
        );
        assert_ne!(request_line(&requests[0]).1, request_line(&requests[3]).1);
    }
    // The second attempt is stored whole: confirmed.
    let (url, worker) = sequence(vec![
        response("201 Created", "", b""),
        MOVED.to_vec(),
        head("", 2),
        response("201 Created", "", b""),
        MOVED.to_vec(),
        head("ETag: \"whole\"\r\n", 3),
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
        panic!("the second attempt is verified")
    };
    assert_eq!(acknowledged.etag.header_value(), Some("\"whole\""));
    assert_eq!(
        methods(&worker.await.unwrap()),
        ["PUT", "MOVE", "HEAD", "PUT", "MOVE", "HEAD"]
    );
}
#[tokio::test]
async fn denied_and_failed_puts_are_unchanged_and_never_read_back() {
    for (status, error, removed) in [
        ("401 Unauthorized", "denied", false),
        ("500 Internal Server Error", "write_unknown", true),
        ("302 Found", "write_unknown", true),
        ("409 Conflict", "write_unknown", true),
    ] {
        let mut replies = vec![without_validator(status, b"")];
        if removed {
            replies.push(GONE.to_vec());
        }
        let (url, worker) = sequence(replies).await;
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
        let requests = worker.await.unwrap();
        assert_eq!(methods(&requests).len(), if removed { 2 } else { 1 });
        assert!(!methods(&requests).contains(&"GET".to_owned()));
    }
    // A MOVE denied or failed after the temporary was stored.
    for (status, error) in [
        ("401 Unauthorized", "denied"),
        ("500 Internal Server Error", "write_unknown"),
        ("302 Found", "write_unknown"),
        ("207 Multi-Status", "write_unknown"),
    ] {
        let (url, worker) = sequence(vec![
            response("201 Created", "", b""),
            without_validator(status, b""),
            GONE.to_vec(),
        ])
        .await;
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
        let requests = worker.await.unwrap();
        assert_eq!(methods(&requests), ["PUT", "MOVE", "DELETE"], "{status}");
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
    assert_eq!(transport.diagnostic().unwrap().method, "PUT");
}

/// The reported failure: the connection breaks off halfway through the
/// upload. The server only ever received part of the body, and stored it —
/// under the TEMPORARY's name, never the object's. The outcome is unknown,
/// the temporary is removed, and the stored object is exactly what it was.
#[tokio::test]
async fn an_upload_that_breaks_off_leaves_the_object_untouched_and_removes_the_temporary() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        // The PUT: read the headers and the first body byte only, then
        // close before any response — the connection broke off.
        let mut request = Vec::new();
        let mut chunk = [0; 4096];
        loop {
            let n = stream.read(&mut chunk).await.unwrap();
            assert!(n > 0);
            request.extend_from_slice(&chunk[..n]);
            if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n")
                && request.len() > end + 4
            {
                break;
            }
        }
        drop(stream);
        // Whatever the client sends next: the temporary's removal.
        let (mut stream, _) = listener.accept().await.unwrap();
        let removal = read_request(&mut stream).await;
        stream.write_all(MOVED).await.unwrap();
        stream.shutdown().await.unwrap();
        (request, removal)
    });
    let url = format!("http://{address}{OBJECT}");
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
    let (request, removal) = worker.await.unwrap();
    let (method, path) = request_line(&request);
    assert_eq!(method, "PUT");
    assert!(is_temporary(&path), "{path}");
    assert_eq!(
        header_value(&request, "Content-Length").as_deref(),
        Some("3")
    );
    // The removal targets the temporary and nothing else.
    assert_eq!(request_line(&removal), ("DELETE".to_owned(), path));
    // The failure keeps its own note; the removal is never recorded.
    let diagnostic = transport.diagnostic().unwrap();
    assert_eq!((diagnostic.method, diagnostic.step), ("PUT", None));
}
/// A final path that carries no usable validator after the MOVE: the
/// published bytes are read back and must match exactly, and the validator
/// recorded for the object is the one that GET returned.
#[tokio::test]
async fn a_final_path_without_an_etag_is_confirmed_by_reading_the_published_bytes_back() {
    // GET still carries a strong ETag: it becomes the validator.
    let (url, worker) = sequence(staged(vec![
        head("", 3),
        response("200 OK", "ETag: \"dav-after\"\r\n", PUBLISHED),
    ]))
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
    assert_eq!(transport.diagnostic().unwrap().step, Some("readback"));
    let requests = worker.await.unwrap();
    assert_eq!(methods(&requests), ["PUT", "MOVE", "HEAD", "GET"]);
    assert!(requests[3].starts_with(b"GET /private-object.hspconfig "));
    assert!(!has_header(&requests[3], "If-Match"));
    assert!(!has_header(&requests[3], "If-None-Match"));

    // A weak ETag on the HEAD is no validator either, and GET carries none:
    // the content digest becomes it.
    let (url, worker) = sequence(staged(vec![
        head("ETag: W/\"weak\"\r\n", 3),
        response(
            "200 OK",
            "Last-Modified: Fri, 12 Dec 2026 12:33:16 GMT\r\n",
            PUBLISHED,
        ),
    ]))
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

/// A read-back whose bytes are not what was published is not a confirmed
/// publication: another writer replaced the object (or it is gone), which is
/// the remote race a lost If-Match reports.
#[tokio::test]
async fn a_read_back_that_differs_reports_the_remote_race_without_acknowledging() {
    for (reply, status) in [
        (response("200 OK", "", b"another writer"), Some(200)),
        (without_validator("404 Not Found", b""), Some(404)),
    ] {
        let (url, worker) = sequence(staged(vec![head("", 3), reply])).await;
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
        // The MOVE consumed the temporary: nothing is left to remove.
        assert_eq!(
            methods(&worker.await.unwrap()),
            ["PUT", "MOVE", "HEAD", "GET"]
        );
    }
}

/// The write was accepted but could not be verified: the outcome stays
/// unknown, exactly like a write whose response never arrived.
#[tokio::test]
async fn a_failed_read_back_leaves_the_accepted_write_unknown() {
    for reply in [
        without_validator("500 Internal Server Error", b""),
        without_validator("401 Unauthorized", b""),
        without_validator("403 Forbidden", b""),
    ] {
        let (url, worker) = sequence(staged(vec![head("", 3), reply])).await;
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
    // The verifying GET itself fails on the transport: the three answered
    // requests are followed by a refused connection.
    let (url, worker) = sequence(staged(vec![head("", 3)])).await;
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
    // The verifying HEAD fails on the transport: the attempt is not
    // verified and repeated once; the second upload fails the same way.
    let (url, worker) = sequence(staged(vec![])).await;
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
    assert_eq!(transport.diagnostic().unwrap().method, "PUT");
    worker.await.unwrap();
}

/// Without a strong server ETag a later publication cannot be an `If-Match`:
/// the stored content is compared by GET first, the MOVE carries no
/// validator, and the published bytes are read back when the final path has
/// none. Another device's write found by the comparison is reported like a
/// 412, before anything is sent.
#[tokio::test]
async fn without_a_strong_etag_a_publication_compares_then_writes_then_verifies() {
    let base = EntityTag::content(sha256_hex(b"stored-before"), None);
    let (url, worker) = sequence(vec![
        without_validator("200 OK", b"stored-before"),
        without_validator("201 Created", b""),
        MOVED.to_vec(),
        head("", 3),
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
    assert_eq!(methods(&requests), ["GET", "PUT", "MOVE", "HEAD", "GET"]);
    for (index, request) in requests.iter().enumerate() {
        let expected = match index {
            0 | 4 => "GET",
            1 => "PUT",
            2 => "MOVE",
            _ => "HEAD",
        };
        assert!(
            request.starts_with(format!("{expected} ").as_bytes()),
            "{index}"
        );
        assert!(!has_header(request, "If-Match"), "{index}");
        assert!(!has_header(request, "If-None-Match"), "{index}");
    }
    assert!(requests[1].ends_with(PUBLISHED));
    assert_eq!(
        header_value(&requests[2], "Overwrite").as_deref(),
        Some("T")
    );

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
        assert_eq!(worker.await.unwrap().len(), 1, "no upload was sent");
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

/// A half-written object (`envelope.shape`: a header whose declared length
/// is not what follows; `envelope.short`: shorter than one sealed block) is
/// read unchanged, and the publication temporaries beside it are removed
/// best-effort — only those, never the object and never anything else. A
/// whole object, or one this client cannot recognize, lists nothing.
#[tokio::test]
async fn a_half_written_object_on_read_removes_the_temporaries_beside_it() {
    let mut half = vec![0u8; ENVELOPE_HEADER];
    half[..8].copy_from_slice(ENVELOPE_MAGIC);
    half[ENVELOPE_HEADER - 8..].copy_from_slice(&200u64.to_be_bytes());
    half.extend_from_slice(&[7u8; 60]);
    let a = format!("{OBJECT}.hsptmp-{}", "a".repeat(32));
    let b = format!("{OBJECT}.hsptmp-{}", "b".repeat(32));
    let entry = |href: &str| {
        format!(
            "<D:response><D:href>{href}</D:href><D:propstat><D:prop><D:getlastmodified>Fri, 12 Dec 2026 12:33:16 GMT</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        )
    };
    let listing = format!(
        "<D:multistatus xmlns:D=\"DAV:\">{}{}{}{}{}{}</D:multistatus>",
        entry("/"),
        entry(OBJECT),
        entry(&format!("http://127.0.0.1{a}")),
        entry(&b),
        entry(&format!("/other.hspconfig.hsptmp-{}", "c".repeat(32))),
        entry(&format!("{OBJECT}.hsptmp-{}", "A".repeat(32))),
    );
    let (url, worker) = sequence(vec![
        response("200 OK", "ETag: \"cut\"\r\n", &half),
        response(
            "207 Multi-Status",
            "Content-Type: application/xml\r\n",
            listing.as_bytes(),
        ),
        GONE.to_vec(),
        MOVED.to_vec(),
    ])
    .await;
    let transport = client(&url);
    let RemoteRead::Present { ciphertext, .. } =
        transport.read(&CancellationToken::new()).await.unwrap()
    else {
        panic!("the object is read as it is stored")
    };
    assert_eq!(ciphertext, half, "the read itself is unchanged");
    assert_eq!(
        transport.diagnostic().unwrap().method,
        "GET",
        "the cleanup records nothing"
    );
    let requests = worker.await.unwrap();
    assert_eq!(methods(&requests), ["GET", "PROPFIND", "DELETE", "DELETE"]);
    assert!(requests[1].starts_with(b"PROPFIND / HTTP/1.1\r\n"));
    assert_eq!(header_value(&requests[1], "Depth").as_deref(), Some("1"));
    assert_eq!(paths(&requests)[2..], [a, b]);

    // A whole object needs no listing: the listener stays up and no second
    // request ever arrives.
    let mut whole = half.clone();
    whole.extend_from_slice(&[7u8; 140]);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let request = read_request(&mut stream).await;
        let reply = response("200 OK", "ETag: \"whole\"\r\n", &whole);
        stream.write_all(&reply).await.unwrap();
        stream.shutdown().await.unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(200), listener.accept())
                .await
                .is_err(),
            "a whole object triggers no listing"
        );
        request
    });
    let url = format!("http://{address}{OBJECT}");
    assert!(client(&url).read(&CancellationToken::new()).await.is_ok());
    assert!(worker.await.unwrap().starts_with(b"GET "));

    // `envelope.short`: the cleanup runs as well, and its own refusal
    // changes nothing about the read.
    let (url, worker) = sequence(vec![
        response("200 OK", "ETag: \"cut\"\r\n", &half[..ENVELOPE_HEADER - 16]),
        without_validator("403 Forbidden", b""),
    ])
    .await;
    let read = client(&url).read(&CancellationToken::new()).await;
    assert!(matches!(read, Ok(RemoteRead::Present { .. })));
    assert_eq!(methods(&worker.await.unwrap()), ["GET", "PROPFIND"]);

    // An object below its collection root lists that collection.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let worker = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let _ = read_request(&mut stream).await;
        stream
            .write_all(&response("200 OK", "ETag: \"cut\"\r\n", &half))
            .await
            .unwrap();
        stream.shutdown().await.unwrap();
        let (mut stream, _) = listener.accept().await.unwrap();
        let listing = read_request(&mut stream).await;
        stream
            .write_all(&without_validator("403 Forbidden", b""))
            .await
            .unwrap();
        stream.shutdown().await.unwrap();
        listing
    });
    let url = format!("http://{address}/dav/hspterm/config.hspterm");
    assert!(client(&url).read(&CancellationToken::new()).await.is_ok());
    assert!(
        worker
            .await
            .unwrap()
            .starts_with(b"PROPFIND /dav/hspterm/ HTTP/1.1\r\n"),
        "the parent collection, with its trailing slash"
    );
}
