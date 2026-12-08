use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use skir_client::{
    get_serializer_type_id, AnyMethod, BidiStreamingMethod, Headers, Method,
    RequestStreamingMethod, ResponseStreamingMethod, RpcError, RpcErrorCode, Serializer,
    ServiceBuilder, SimpleCallOptions, SimpleRpcClient, SimpleRpcClientOptions,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[test]
fn method_descriptors_and_any_method_trait() {
    // 1. Struct literal backward-compatible construction
    let unary = Method {
        name: "GetUser".to_owned(),
        number: 100,
        request_serializer: Serializer::int64(),
        response_serializer: Serializer::string(),
        doc: "Gets a user".to_owned(),
    };
    assert!(!unary.request_stream());
    assert!(!unary.response_stream());

    let resp_stream = ResponseStreamingMethod::new(
        "WatchUsers",
        101,
        Serializer::string(),
        Serializer::int32(),
        "Watch",
    );
    assert!(!resp_stream.request_stream());
    assert!(resp_stream.response_stream());

    let req_stream = RequestStreamingMethod::new(
        "Upload",
        102,
        Serializer::bytes(),
        Serializer::int64(),
        "Upload",
    );
    assert!(req_stream.request_stream());
    assert!(!req_stream.response_stream());

    let bidi =
        BidiStreamingMethod::new("Chat", 103, Serializer::string(), Serializer::string(), "");
    assert!(bidi.request_stream());
    assert!(bidi.response_stream());

    let methods: Vec<&dyn AnyMethod> = vec![&unary, &resp_stream, &req_stream, &bidi];
    assert_eq!(methods[0].name(), "GetUser");
    assert_eq!(methods[0].number(), 100);
    assert_eq!(methods[0].doc(), "Gets a user");
    assert!(!methods[0].request_stream());
    assert!(!methods[0].response_stream());
    assert!(methods[0].request_type_descriptor_json().contains("int64"));
    assert!(methods[0]
        .response_type_descriptor_json()
        .contains("string"));

    assert!(!methods[1].request_stream() && methods[1].response_stream());
    assert!(methods[2].request_stream() && !methods[2].response_stream());
    assert!(methods[3].request_stream() && methods[3].response_stream());
}

#[test]
fn headers_case_insensitive_multivalue_operations() {
    let mut h = Headers::empty();
    assert!(h.is_empty());
    assert_eq!(h.len(), 0);

    h.set("X-Request-Id", "req-1");
    h.append("X-Tag", "alpha");
    h.append("x-tag", "beta");
    assert!(!h.is_empty());
    assert_eq!(h.len(), 3);
    assert!(h.has("X-REQUEST-ID"));
    assert_eq!(h.get_first("x-request-id"), Some("req-1"));
    assert_eq!(h.get("X-TAG").as_deref(), Some("alpha, beta"));
    assert_eq!(h.get_all("X-Tag"), &["alpha".to_owned(), "beta".to_owned()]);

    h.set("X-TAG", "replaced");
    assert_eq!(h.get_all("x-tag"), &["replaced".to_owned()]);

    let extra = Headers::from([("x-tag", "override-1"), ("x-extra", "yes")]);
    let overridden = h.overridden_with(&extra);
    assert_eq!(overridden.get_first("x-request-id"), Some("req-1"));
    assert_eq!(overridden.get_all("x-tag"), &["override-1".to_owned()]);
    assert_eq!(overridden.get_first("x-extra"), Some("yes"));

    let merged = h.merged_with(&extra);
    assert_eq!(
        merged.get_all("x-tag"),
        &["replaced".to_owned(), "override-1".to_owned()]
    );

    let multi = merged.to_multi_map();
    assert_eq!(multi.get("x-extra").unwrap(), &vec!["yes".to_owned()]);

    let mut map = HashMap::new();
    map.insert("Authorization".to_owned(), "Bearer tok".to_owned());
    let from_map = Headers::from(map);
    assert_eq!(from_map.get_first("authorization"), Some("Bearer tok"));

    // Order-independent equality across keys
    let h1 = Headers::from([("a", "1"), ("b", "2")]);
    let h2 = Headers::from([("B", "2"), ("A", "1")]);
    assert_eq!(h1, h2);

    assert!(h.delete("X-REQUEST-ID"));
    assert!(!h.has("x-request-id"));
}

#[test]
fn rpc_error_codes_and_typed_details() {
    for (idx, code) in RpcErrorCode::ALL.iter().enumerate() {
        let wire = (idx + 1) as u8;
        assert_eq!(code.wire_number(), wire);
        assert_eq!(RpcErrorCode::from_wire_number(wire as i64), Some(*code));
        assert_eq!(RpcErrorCode::from_code_str(code.as_str()), Some(*code));
        assert_eq!(
            RpcErrorCode::from_code_str(&code.as_str().to_ascii_uppercase()),
            Some(*code)
        );
        assert_eq!(code.to_string(), code.as_str());
    }
    assert_eq!(RpcErrorCode::from_wire_number(0), None);
    assert_eq!(RpcErrorCode::from_wire_number(17), None);
    assert_eq!(RpcErrorCode::from_code_str("nonexistent"), None);

    assert_eq!(
        RpcErrorCode::from_http_status(400),
        RpcErrorCode::InvalidArgument
    );
    assert_eq!(
        RpcErrorCode::from_http_status(422),
        RpcErrorCode::InvalidArgument
    );
    assert_eq!(
        RpcErrorCode::from_http_status(401),
        RpcErrorCode::Unauthenticated
    );
    assert_eq!(
        RpcErrorCode::from_http_status(403),
        RpcErrorCode::PermissionDenied
    );
    assert_eq!(RpcErrorCode::from_http_status(404), RpcErrorCode::NotFound);
    assert_eq!(
        RpcErrorCode::from_http_status(409),
        RpcErrorCode::AlreadyExists
    );
    assert_eq!(
        RpcErrorCode::from_http_status(429),
        RpcErrorCode::ResourceExhausted
    );
    assert_eq!(RpcErrorCode::from_http_status(499), RpcErrorCode::Cancelled);
    assert_eq!(
        RpcErrorCode::from_http_status(501),
        RpcErrorCode::Unimplemented
    );
    assert_eq!(
        RpcErrorCode::from_http_status(503),
        RpcErrorCode::Unavailable
    );
    assert_eq!(
        RpcErrorCode::from_http_status(504),
        RpcErrorCode::DeadlineExceeded
    );
    assert_eq!(
        RpcErrorCode::from_http_status(418),
        RpcErrorCode::FailedPrecondition
    );
    assert_eq!(RpcErrorCode::from_http_status(500), RpcErrorCode::Internal);

    assert_eq!(
        get_serializer_type_id(&Serializer::string()),
        "primitive:string"
    );
    assert_eq!(
        get_serializer_type_id(&Serializer::optional(Serializer::int32())),
        r#"optional:{"kind":"primitive","value":"int32"}"#
    );
    assert_eq!(
        get_serializer_type_id(&Serializer::array(Serializer::bool())),
        r#"array:{"item":{"kind":"primitive","value":"bool"}}"#
    );

    let err = RpcError::new(RpcErrorCode::ResourceExhausted, "quota exceeded")
        .with_headers([("x-retry-after", "5")])
        .with_detail(&Serializer::string(), &"reason-1".to_owned())
        .with_detail(&Serializer::int32(), &42)
        .with_detail(&Serializer::string(), &"reason-2".to_owned());

    assert_eq!(err.code, RpcErrorCode::ResourceExhausted);
    assert_eq!(err.status_code, 429);
    assert_eq!(err.message, "quota exceeded");
    assert_eq!(err.headers.get_first("x-retry-after"), Some("5"));
    assert_eq!(
        err.get_detail(&Serializer::string()).as_deref(),
        Some("reason-1")
    );
    assert_eq!(err.get_detail(&Serializer::int32()), Some(42));
    assert_eq!(
        err.get_details(&Serializer::string()),
        vec!["reason-1".to_owned(), "reason-2".to_owned()]
    );
    assert_eq!(err.get_detail(&Serializer::bool()), None);
}

#[test]
fn simple_rpc_client_url_validation() {
    assert!(SimpleRpcClient::new("http://localhost:8787/api").is_ok());
    assert!(SimpleRpcClient::new("https://api.example.com").is_ok());
    assert!(SimpleRpcClient::new("http://localhost:8787/api?foo=1").is_err());
    assert!(SimpleRpcClient::new("http://localhost:8787/api#frag").is_err());
    assert!(SimpleRpcClient::new("ws://localhost:8787/api").is_err());
    assert!(SimpleRpcClient::new("http:///missing-host").is_err());
}

async fn start_test_http1_service() -> (String, tokio::task::JoinHandle<()>) {
    let echo = Method::new(
        "Echo",
        10,
        Serializer::string(),
        Serializer::string(),
        "Echoes message with caller metadata",
    );
    let slow = Method::new("Slow", 11, Serializer::int32(), Serializer::int32(), "");

    let service = Arc::new(
        ServiceBuilder::<Headers>::new()
            .set_error_logger(|_| {})
            .add_method(&echo, |req, hdrs| async move {
                if req == "not-found" {
                    return Err(RpcError::new(RpcErrorCode::NotFound, "missing item").into());
                }
                let auth = hdrs.get_first("authorization").unwrap_or("none");
                let tag = hdrs.get("x-tag").unwrap_or_default();
                let timeout = hdrs.get_first("skir-timeout").unwrap_or("");
                Ok(format!("{auth}|{tag}|{timeout}|{req}"))
            })
            .unwrap()
            .add_method(&slow, |ms, _| async move {
                tokio::time::sleep(Duration::from_millis(ms as u64)).await;
                Ok(ms)
            })
            .unwrap()
            .build(),
    );

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let url = format!("http://127.0.0.1:{}/myapi", addr.port());

    let handle = tokio::spawn(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let svc = Arc::clone(&service);
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut tmp = [0u8; 4096];
                let header_end = loop {
                    let n = match sock.read(&mut tmp).await {
                        Ok(0) | Err(_) => return,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                    if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        break pos;
                    }
                };
                let head_str = String::from_utf8_lossy(&buf[..header_end]).into_owned();
                let mut lines = head_str.split("\r\n");
                let req_line = lines.next().unwrap_or("");
                let http_method = req_line.split_whitespace().next().unwrap_or("");
                assert_eq!(http_method, "POST");

                let mut headers = Headers::new();
                let mut content_len = 0usize;
                for line in lines {
                    if let Some((k, v)) = line.split_once(':') {
                        if k.trim().eq_ignore_ascii_case("content-length") {
                            content_len = v.trim().parse().unwrap_or(0);
                        }
                        headers.append(k.trim(), v.trim());
                    }
                }

                let body_start = header_end + 4;
                while buf.len() < body_start + content_len {
                    let n = match sock.read(&mut tmp).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => n,
                    };
                    buf.extend_from_slice(&tmp[..n]);
                }

                let body = String::from_utf8_lossy(&buf[body_start..body_start + content_len])
                    .into_owned();

                let raw = svc.handle_request(&body, headers).await;
                let resp_bytes = format!(
                    "HTTP/1.1 {} OK\r\nContent-Type: {}\r\nX-Server: test-rust\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    raw.status_code,
                    raw.content_type,
                    raw.data.len(),
                    raw.data
                );
                let _ = sock.write_all(resp_bytes.as_bytes()).await;
            });
        }
    });

    (url, handle)
}

#[tokio::test]
async fn simple_rpc_client_post_headers_timeout_and_errors() {
    let (url, server_task) = start_test_http1_service().await;
    let echo = Method::new("Echo", 10, Serializer::string(), Serializer::string(), "");
    let slow = Method::new("Slow", 11, Serializer::int32(), Serializer::int32(), "");

    let opts = SimpleRpcClientOptions::new()
        .with_default_header("authorization", "Bearer static")
        .with_default_header("x-tag", "default");

    let client = SimpleRpcClient::with_options(&url, opts).unwrap();

    // 1. POST with default_headers + multi-value per-call override + on_headers
    let captured_server_hdr = Arc::new(Mutex::new(String::new()));
    let captured_clone = Arc::clone(&captured_server_hdr);
    let mut call_headers = Headers::new();
    call_headers.append("x-tag", "per-call-1");
    call_headers.append("x-tag", "per-call-2");
    let reply = client
        .invoke_remote_with_options(
            &echo,
            &"hello post".to_owned(),
            SimpleCallOptions::new()
                .with_headers(call_headers)
                .with_timeout(Duration::from_secs(5))
                .with_on_headers(move |h| {
                    *captured_clone.lock().unwrap() =
                        h.get_first("x-server").unwrap_or("").to_owned();
                }),
        )
        .await
        .unwrap();

    assert!(reply.starts_with("Bearer static|per-call-1, per-call-2|"));
    assert!(reply.ends_with("|hello post"));
    // Verify skir-timeout header was sent
    let parts: Vec<&str> = reply.split('|').collect();
    assert!(!parts[2].is_empty(), "expected skir-timeout header");
    assert_eq!(*captured_server_hdr.lock().unwrap(), "test-rust");

    // 2. POST with special characters and per-call authorization override
    let special_reply = client
        .invoke_remote_with_options(
            &echo,
            &"hello:world?a=1&b=2 🐙".to_owned(),
            SimpleCallOptions::new().with_header("authorization", "Bearer per-call"),
        )
        .await
        .unwrap();
    assert_eq!(
        special_reply,
        "Bearer per-call|default||hello:world?a=1&b=2 🐙"
    );

    // 3. Non-2xx error mapped to RpcErrorCode with response headers attached
    let err = client
        .invoke_remote(&echo, &"not-found".to_owned())
        .await
        .unwrap_err();
    assert_eq!(err.code, RpcErrorCode::NotFound);
    assert_eq!(err.status_code, 404);
    assert_eq!(err.message, "missing item");
    assert_eq!(err.headers.get_first("x-server"), Some("test-rust"));

    // 4. Client timeout -> DeadlineExceeded
    let timeout_err = client
        .invoke_remote_with_options(
            &slow,
            &300,
            SimpleCallOptions::new().with_timeout(Duration::from_millis(40)),
        )
        .await
        .unwrap_err();
    assert_eq!(timeout_err.code, RpcErrorCode::DeadlineExceeded);

    // 5. Already-expired deadline -> immediate DeadlineExceeded
    let past_deadline = SystemTime::now() - Duration::from_secs(1);
    let dl_err = client
        .invoke_remote_with_options(
            &echo,
            &"hi".to_owned(),
            SimpleCallOptions::new().with_deadline(past_deadline),
        )
        .await
        .unwrap_err();
    assert_eq!(dl_err.code, RpcErrorCode::DeadlineExceeded);

    // 6. Deprecated ServiceClient backward compatibility
    #[allow(deprecated)]
    {
        let legacy = skir_client::ServiceClient::new(&url)
            .unwrap()
            .with_default_header("Authorization", "Bearer legacy");
        let legacy_res = legacy
            .invoke_remote(&echo, &"ok".to_owned(), &[("X-Tag", "extra")])
            .await
            .unwrap();
        assert_eq!(legacy_res, "Bearer legacy|extra||ok");
    }

    client.close().await;
    server_task.abort();
}

fn encode_base64_for_test(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

#[tokio::test]
async fn simple_rpc_client_decodes_structured_http1_error_headers() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let url = format!("http://127.0.0.1:{}/api", addr.port());

    // Wire-pack two typed details: ("primitive:string", "\"field:state\"") and ("primitive:int32", "42")
    let mut wire = Vec::new();
    wire.extend_from_slice(&2u16.to_be_bytes());
    for (type_id, payload) in [
        ("primitive:string", b"\"field:state\"".as_slice()),
        ("primitive:int32", b"42".as_slice()),
    ] {
        wire.extend_from_slice(&(type_id.len() as u16).to_be_bytes());
        wire.extend_from_slice(type_id.as_bytes());
        wire.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        wire.extend_from_slice(payload);
    }
    let details_b64 = encode_base64_for_test(&wire);

    let server_task = tokio::spawn(async move {
        if let Ok((mut sock, _)) = listener.accept().await {
            let mut tmp = [0u8; 4096];
            let _ = sock.read(&mut tmp).await;
            let body = "fallback body";
            let resp = format!(
                "HTTP/1.1 400 Bad Request\r\n\
                 Content-Type: text/plain; charset=utf-8\r\n\
                 skir-status: failed_precondition\r\n\
                 skir-message: state%20conflict%20100%25%20%F0%9F%94%92\r\n\
                 skir-error-details-bin: {details_b64}\r\n\
                 Content-Length: {}\r\n\
                 Connection: close\r\n\r\n\
                 {body}",
                body.len()
            );
            let _ = sock.write_all(resp.as_bytes()).await;
        }
    });

    let echo = Method::new("Echo", 10, Serializer::string(), Serializer::string(), "");
    let client = SimpleRpcClient::new(&url).unwrap();
    let err = client
        .invoke_remote(&echo, &"check".to_owned())
        .await
        .unwrap_err();

    assert_eq!(err.code, RpcErrorCode::FailedPrecondition);
    assert_eq!(err.status_code, 400);
    assert_eq!(err.message, "state conflict 100% 🔒");
    assert_eq!(
        err.get_detail(&Serializer::string()).as_deref(),
        Some("field:state")
    );
    assert_eq!(err.get_detail(&Serializer::int32()), Some(42));

    server_task.abort();
}
