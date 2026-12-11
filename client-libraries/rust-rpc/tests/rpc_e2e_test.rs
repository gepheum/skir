use std::net::{IpAddr, Ipv4Addr, TcpListener as StdTcpListener};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::StreamExt;
use skir_client::{
    BidiStreamingMethod, Headers, HttpErrorCode, Method, RequestStreamingMethod,
    ResponseStreamingMethod, RpcError, RpcErrorCode, Serializer, SimpleCallOptions,
    SimpleRpcClient, SimpleRpcClientOptions,
};
use skir_rpc::{
    using_stream_writer, using_stream_writer_with_options, BoxClientRequestStream, BoxServerStream,
    CallOptions, ClientInterceptCall, ClientInterceptor, ClientInterceptorNext,
    InterceptedClientStream, LoadBalancingPolicy, RequestStream, ResolvedDnsRecord, RetryPolicy,
    RpcCancellationToken, RpcServer, RpcServerOptions, ServerCallContext, ServerInterceptor,
    ServerInterceptorNext, ServingStatus, StreamingRpcClient, StreamingRpcClientOptions,
    TlsClientOptions, TlsServerOptions,
};
use tokio::sync::Notify;

fn echo_method() -> Method<String, String> {
    Method::new(
        "Echo",
        100,
        Serializer::string(),
        Serializer::string(),
        "Echo unary",
    )
}

fn range_method() -> ResponseStreamingMethod<i32, i32> {
    ResponseStreamingMethod::new(
        "Range",
        101,
        Serializer::int32(),
        Serializer::int32(),
        "Streams 1..=n",
    )
}

fn sum_method() -> RequestStreamingMethod<i32, i32> {
    RequestStreamingMethod::new(
        "Sum",
        102,
        Serializer::int32(),
        Serializer::int32(),
        "Sums incoming ints",
    )
}

fn chat_method() -> BidiStreamingMethod<String, String> {
    BidiStreamingMethod::new(
        "Chat",
        103,
        Serializer::string(),
        Serializer::string(),
        "Bidi chat",
    )
}

#[tokio::test]
async fn all_four_modes_compression_headers_trailers_auth_interceptors_and_error_details() {
    #[derive(Clone, Debug)]
    struct AuthUser {
        user_id: String,
    }

    let server_intercept_count = Arc::new(AtomicUsize::new(0));
    let server_ic_clone = Arc::clone(&server_intercept_count);

    let opts = RpcServerOptions::<AuthUser>::new()
        .with_base_path("/api")
        .with_response_compression("br")
        .with_min_compression_bytes(16)
        .with_auth_extractor(|headers, _ctx| async move {
            match headers.get_first("authorization") {
                Some(tok) if tok.starts_with("Bearer ") => Ok(AuthUser {
                    user_id: tok["Bearer ".len()..].to_owned(),
                }),
                _ => Err(
                    RpcError::new(RpcErrorCode::Unauthenticated, "missing bearer")
                        .with_detail("auth-required"),
                ),
            }
        })
        .with_interceptor(
            move |reqs: BoxServerStream,
                  ctx: ServerCallContext<AuthUser>,
                  next: ServerInterceptorNext<AuthUser>| {
                server_ic_clone.fetch_add(1, Ordering::SeqCst);
                ctx.response_headers().set("x-server-ic", "1");
                next(reqs, ctx)
            },
        );

    let mut server = RpcServer::with_auth_options(opts);
    let echo = echo_method();
    let range = range_method();
    let sum = sum_method();
    let chat = chat_method();

    server.add_method(&echo, |req, ctx| async move {
        if req == "quota-err" {
            ctx.response_trailers().set("x-ctx-trl", "from-ctx");
            return Err(RpcError::new(RpcErrorCode::ResourceExhausted, "rate limit")
                .with_headers([("x-err-trl", "retry-5s")])
                .with_detail(r#"{"limit":429,"bucket":"api"}"#));
        }
        ctx.response_headers().set("x-user", &ctx.auth().user_id);
        ctx.response_trailers().set("x-done", "true");
        Ok(format!("{}:{req}", ctx.auth().user_id))
    });

    server.add_method(
        &range,
        using_stream_writer_with_options(4, |n, writer, ctx| async move {
            ctx.response_headers().set("x-stream-hdr", "flushed-early");
            ctx.flush_response_headers();
            for i in 1..=n {
                if i == 99 {
                    return Err(
                        RpcError::new(RpcErrorCode::Aborted, "stopped at 99").with_detail("99")
                    );
                }
                writer.write(i).await?;
            }
            ctx.response_trailers().set("x-items", n.to_string());
            Ok(())
        }),
    );

    server.add_method(&sum, |mut reqs, _ctx| async move {
        let mut total = 0;
        while let Some(v) = reqs.next().await {
            total += v?;
        }
        Ok(total)
    });

    server.add_method(
        &chat,
        using_stream_writer(|mut reqs: RequestStream<String>, writer, _ctx| async move {
            while let Some(msg) = reqs.next().await {
                let msg = msg?;
                writer.write(msg.to_uppercase()).await?;
            }
            Ok(())
        }),
    );

    let addr = server.listen("127.0.0.1", 0).await.unwrap();

    // 1. Unauthenticated client rejected by auth_extractor with string detail
    let unauth_client = StreamingRpcClient::new(&addr.url).unwrap();
    let unauth_err = unauth_client
        .invoke_remote(&echo, "hi".to_owned())
        .await
        .unwrap_err();
    assert_eq!(unauth_err.code, RpcErrorCode::Unauthenticated);
    assert_eq!(unauth_err.detail, "auth-required");
    unauth_client.close().await;

    // 2. Authenticated client with gzip request compression + client interceptor
    let client_ic_count = Arc::new(AtomicUsize::new(0));
    let client_ic_clone = Arc::clone(&client_ic_count);
    let client = StreamingRpcClient::with_options(
        &addr.url,
        StreamingRpcClientOptions::new()
            .with_default_header("authorization", "Bearer alice")
            .with_request_compression("gzip")
            .with_min_compression_bytes(16)
            .with_interceptor(
                move |mut call: ClientInterceptCall,
                      reqs: BoxClientRequestStream,
                      next: ClientInterceptorNext| {
                    client_ic_clone.fetch_add(1, Ordering::SeqCst);
                    call.headers.set("x-client-ic", "yes");
                    next(call, reqs)
                },
            ),
    )
    .unwrap();

    // Unary + Brotli response compression + headers + trailers
    let big_payload = "compress-me-".repeat(30);
    let seen_hdr = Arc::new(Mutex::new(Headers::new()));
    let seen_trl = Arc::new(Mutex::new(Headers::new()));
    let h_clone = Arc::clone(&seen_hdr);
    let t_clone = Arc::clone(&seen_trl);

    let unary_out = client
        .invoke_remote_with_options(
            &echo,
            &big_payload,
            CallOptions::new()
                .with_on_headers(move |h| *h_clone.lock().unwrap() = h.clone())
                .with_on_trailers(move |t| *t_clone.lock().unwrap() = t.clone()),
        )
        .await
        .unwrap();
    assert_eq!(unary_out, format!("alice:{big_payload}"));
    // Allow brief spawn completion for callbacks
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(seen_hdr.lock().unwrap().get_first("x-user"), Some("alice"));
    assert_eq!(seen_hdr.lock().unwrap().get_first("x-server-ic"), Some("1"));
    assert_eq!(seen_trl.lock().unwrap().get_first("x-done"), Some("true"));

    // Structured error detail + merged trailers
    let quota_err = client
        .invoke_remote(&echo, "quota-err".to_owned())
        .await
        .unwrap_err();
    assert_eq!(quota_err.code, RpcErrorCode::ResourceExhausted);
    assert_eq!(quota_err.detail, r#"{"limit":429,"bucket":"api"}"#);
    assert_eq!(quota_err.headers.get_first("x-ctx-trl"), Some("from-ctx"));
    assert_eq!(quota_err.headers.get_first("x-err-trl"), Some("retry-5s"));

    // Response-streaming + headers() + trailers() + mid-stream error
    let mut rcall = client.invoke_remote(&range, 5);
    assert_eq!(
        rcall.headers().await.unwrap().get_first("x-stream-hdr"),
        Some("flushed-early")
    );
    let mut items = Vec::new();
    while let Some(v) = rcall.next().await {
        items.push(v.unwrap());
    }
    assert_eq!(items, vec![1, 2, 3, 4, 5]);
    assert_eq!(
        rcall.trailers().await.unwrap().get_first("x-items"),
        Some("5")
    );

    // Mid-stream error at item 99
    let mut mid_err_call = client.invoke_remote(&range, 100);
    let mut count_before_err = 0;
    let mut terminal_err = None;
    while let Some(res) = mid_err_call.next().await {
        match res {
            Ok(_) => count_before_err += 1,
            Err(e) => {
                terminal_err = Some(e);
                break;
            }
        }
    }
    assert_eq!(count_before_err, 98);
    let mid_e = terminal_err.unwrap();
    assert_eq!(mid_e.code, RpcErrorCode::Aborted);
    assert_eq!(mid_e.detail, "99");

    // Request-streaming via Vec AND via open_stream
    let sum1 = client.invoke_remote(&sum, vec![10, 20, 12]).await.unwrap();
    assert_eq!(sum1, 42);

    let writable = client.open_stream(&sum);
    writable.write(5).await.unwrap();
    writable.write(15).await.unwrap();
    writable.write(25).await.unwrap();
    writable.end();
    assert_eq!(writable.response().await.unwrap(), 45);

    // Full-duplex Bidi-streaming via Vec AND via open_stream
    let mut bidi_vec = client.invoke_remote(&chat, vec!["one".to_owned(), "two".to_owned()]);
    let mut bidi_out = Vec::new();
    while let Some(r) = bidi_vec.next().await {
        bidi_out.push(r.unwrap());
    }
    assert_eq!(bidi_out, vec!["ONE".to_owned(), "TWO".to_owned()]);

    let mut duplex = client.open_stream(&chat);
    duplex.write("ping".to_owned()).await.unwrap();
    assert_eq!(duplex.next().await.unwrap().unwrap(), "PING");
    duplex.write("pong".to_owned()).await.unwrap();
    assert_eq!(duplex.next().await.unwrap().unwrap(), "PONG");
    duplex.end();
    assert!(duplex.next().await.is_none());

    assert!(server_intercept_count.load(Ordering::SeqCst) >= 6);
    assert!(client_ic_count.load(Ordering::SeqCst) >= 6);

    client.close().await;
    server.shutdown(Duration::from_millis(200)).await;
}

#[tokio::test]
async fn early_drop_cancels_server_stream_and_parent_context_cascades_deadline_and_cancel() {
    let server_cancelled = Arc::new(Notify::new());
    let server_cancelled_flag = Arc::new(AtomicBool::new(false));
    let sc_notify = Arc::clone(&server_cancelled);
    let sc_flag = Arc::clone(&server_cancelled_flag);

    let infinite_stream = ResponseStreamingMethod::new(
        "Infinite",
        200,
        Serializer::int32(),
        Serializer::int32(),
        "",
    );
    let slow_leaf = Method::new(
        "SlowLeaf",
        201,
        Serializer::int32(),
        Serializer::int32(),
        "",
    );
    let gateway_call = Method::new("Gateway", 202, Serializer::int32(), Serializer::int32(), "");

    let mut leaf_server = RpcServer::new();
    let leaf_cancel_seen = Arc::new(Notify::new());
    let leaf_cancel_clone = Arc::clone(&leaf_cancel_seen);

    leaf_server.add_method(
        &infinite_stream,
        using_stream_writer(move |_start, writer, ctx| {
            let n = Arc::clone(&sc_notify);
            let f = Arc::clone(&sc_flag);
            async move {
                writer.write(1).await?;
                ctx.cancelled().await;
                f.store(true, Ordering::SeqCst);
                n.notify_waiters();
                Ok(())
            }
        }),
    );
    leaf_server.add_method(&slow_leaf, move |sleep_ms, ctx| {
        let lc = Arc::clone(&leaf_cancel_clone);
        async move {
            ctx.add_cancel_callback(move || lc.notify_waiters());
            tokio::select! {
                _ = ctx.cancelled() => Err(RpcError::new(RpcErrorCode::Cancelled, "leaf cancelled")),
                _ = tokio::time::sleep(Duration::from_millis(sleep_ms as u64)) => Ok(sleep_ms),
            }
        }
    });

    let leaf_addr = leaf_server.listen("127.0.0.1", 0).await.unwrap();
    let leaf_client = StreamingRpcClient::new(&leaf_addr.url).unwrap();

    // 1. Dropping ServerStreamingCall after 1 item immediately cancels server context
    {
        let mut call = leaf_client.invoke_remote(&infinite_stream, 0);
        assert_eq!(call.next().await.unwrap().unwrap(), 1);
        // `call` dropped here -> sends RST_STREAM(CANCEL)
    }
    tokio::time::timeout(Duration::from_secs(2), server_cancelled.notified())
        .await
        .expect("server should observe RST_STREAM cancellation immediately on client Drop");
    assert!(server_cancelled_flag.load(Ordering::SeqCst));

    // 2. Gateway server forwarding `parent_context` (deadline + cancellation)
    let mut gateway_server = RpcServer::new();
    let downstream = leaf_client.clone();
    let slow_leaf_ref = slow_leaf.clone();
    gateway_server.add_method(&gateway_call, move |sleep_ms, ctx| {
        let ds = downstream.clone();
        let m = slow_leaf_ref.clone();
        async move {
            ds.invoke_remote_with_options(
                &m,
                sleep_ms,
                CallOptions::new().with_parent_context(&ctx),
            )
            .await
        }
    });
    let gw_addr = gateway_server.listen("127.0.0.1", 0).await.unwrap();
    let gw_client = StreamingRpcClient::new(&gw_addr.url).unwrap();

    // Cascaded deadline expiry
    let dl_err = gw_client
        .invoke_remote_with_options(
            &gateway_call,
            500,
            CallOptions::new().with_timeout(Duration::from_millis(60)),
        )
        .await
        .unwrap_err();
    assert_eq!(dl_err.code, RpcErrorCode::DeadlineExceeded);

    // Cascaded explicit cancellation token -> cancels gateway -> cancels leaf!
    let tok = RpcCancellationToken::new();
    let tok_trigger = tok.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(50)).await;
        tok_trigger.cancel();
    });
    let cancel_err = gw_client
        .invoke_remote_with_options(
            &gateway_call,
            2_000,
            CallOptions::new().with_cancellation_token(tok),
        )
        .await
        .unwrap_err();
    assert_eq!(cancel_err.code, RpcErrorCode::Cancelled);
    tokio::time::timeout(Duration::from_secs(2), leaf_cancel_seen.notified())
        .await
        .expect("leaf should observe cascaded cancellation from parent_context");

    gw_client.close().await;
    leaf_client.close().await;
    gateway_server.shutdown(Duration::from_millis(100)).await;
    leaf_server.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn http1_simple_client_list_studio_healthz_cors_and_web_streaming_framed_http1() {
    let mut server = RpcServer::with_options(
        RpcServerOptions::new()
            .with_base_path("/myapi")
            .with_response_compression("gzip")
            .with_min_compression_bytes(16),
    );
    let echo = echo_method();
    let range = range_method();

    server.add_method(&echo, |req, ctx| async move {
        if req == "fail-simple" {
            return Err(RpcError::new(RpcErrorCode::InvalidArgument, "simple bad")
                .with_detail("café % detail\nline2"));
        }
        ctx.response_headers().set("x-proto", ctx.protocol());
        Ok(format!("ok:{req}"))
    });
    server.add_method(
        &range,
        using_stream_writer(|n, writer, _ctx| async move {
            for i in 1..=n {
                writer.write(i * 10).await?;
            }
            Ok(())
        }),
    );
    server.set_health_status("orders", ServingStatus::Serving);
    server.set_health_status("billing", ServingStatus::NotServing);

    let addr = server.listen("127.0.0.1", 0).await.unwrap();

    // 1. SimpleRpcClient POST against RpcServer
    let simple = SimpleRpcClient::with_options(
        &addr.url,
        SimpleRpcClientOptions::new().with_default_header("x-caller", "simple"),
    )
    .unwrap();
    let seen_proto = Arc::new(Mutex::new(String::new()));
    let sp_clone = Arc::clone(&seen_proto);
    assert_eq!(
        simple
            .invoke_remote_with_options(
                &echo,
                &"via-post".to_owned(),
                SimpleCallOptions::new().with_on_headers(move |h| {
                    *sp_clone.lock().unwrap() = h.get_first("x-proto").unwrap_or("").to_owned();
                }),
            )
            .await
            .unwrap(),
        "ok:via-post"
    );
    assert_eq!(*seen_proto.lock().unwrap(), "simple");

    let simple_err = simple
        .invoke_remote(&echo, &"fail-simple".to_owned())
        .await
        .unwrap_err();
    assert_eq!(simple_err.code, RpcErrorCode::InvalidArgument);
    assert_eq!(simple_err.message, "simple bad");
    assert_eq!(simple_err.detail, "café % detail\nline2");

    // 2. HTTP/1.1 GET query RPC (for browser TypeScript clients), ?list, ?studio, /healthz, OPTIONS CORS
    let http = reqwest::Client::new();
    let get_rpc_resp = http
        .get(format!("{}?Echo:100::%22via-get%22", addr.url))
        .send()
        .await
        .unwrap();
    assert_eq!(get_rpc_resp.status(), 200);
    assert_eq!(get_rpc_resp.text().await.unwrap(), "\"ok:via-get\"");
    let list_resp = http.get(format!("{}?list", addr.url)).send().await.unwrap();
    assert_eq!(list_resp.status(), 200);
    let list_json: serde_json::Value =
        serde_json::from_str(&list_resp.text().await.unwrap()).unwrap();
    let methods = list_json["methods"].as_array().unwrap();
    assert_eq!(
        methods.len(),
        2,
        "built-in health methods must be excluded from ?list"
    );
    assert_eq!(methods[0]["method"], "Echo");
    assert_eq!(methods[0]["requestStream"], false);
    assert_eq!(methods[0]["responseStream"], false);
    assert!(
        methods[0]["request"].is_object(),
        "TypeDescriptor must be embedded JSON object"
    );
    assert_eq!(methods[1]["method"], "Range");
    assert_eq!(methods[1]["requestStream"], false);
    assert_eq!(methods[1]["responseStream"], true);

    let studio_resp = http
        .get(format!("{}?studio", addr.url))
        .send()
        .await
        .unwrap();
    assert_eq!(studio_resp.status(), 200);
    assert!(studio_resp
        .text()
        .await
        .unwrap()
        .contains("skir-studio-app"));

    let hz_ok = http
        .get(format!("{}/healthz?service=orders", addr.url))
        .send()
        .await
        .unwrap();
    assert_eq!(hz_ok.status(), 200);
    assert_eq!(hz_ok.text().await.unwrap(), "SERVING");

    let hz_down = http
        .get(format!("{}/healthz?service=billing", addr.url))
        .send()
        .await
        .unwrap();
    assert_eq!(hz_down.status(), 503);
    assert_eq!(hz_down.text().await.unwrap(), "NOT_SERVING");

    let hz_missing = http
        .get(format!("{}/healthz?service=nope", addr.url))
        .send()
        .await
        .unwrap();
    assert_eq!(hz_missing.status(), 404);

    let cors_resp = http
        .request(reqwest::Method::OPTIONS, &addr.url)
        .send()
        .await
        .unwrap();
    assert_eq!(cors_resp.status(), 204);
    assert_eq!(
        cors_resp
            .headers()
            .get("access-control-allow-origin")
            .unwrap(),
        "*"
    );

    // 3. WebStreamingRpcClient-style HTTP/1.1 POST with `Content-Type: application/skir`
    let req_frame = skir_rpc::framing::encode_envelope_frame(
        b"3",
        &skir_rpc::IdentityCodec,
        256,
        4 * 1024 * 1024,
    )
    .unwrap();
    let web_resp = http
        .post(format!("{}/Range:101", addr.url))
        .header("content-type", "application/skir")
        .header("skir-accept-encoding", "gzip")
        .body(req_frame.to_vec())
        .send()
        .await
        .unwrap();
    assert_eq!(web_resp.status(), 200);
    let resp_enc = web_resp
        .headers()
        .get("skir-encoding")
        .and_then(|v| v.to_str().ok())
        .map(ToOwned::to_owned);
    let reg = skir_rpc::CompressionRegistry::default();
    let codec = reg.get(resp_enc.as_deref()).unwrap();
    let body_bytes = web_resp.bytes().await.unwrap();
    let mut dec = skir_rpc::FrameDecoder::new(4 * 1024 * 1024, codec);
    let frames = dec.push(&body_bytes).unwrap();
    dec.finish().unwrap();
    assert_eq!(frames.len(), 4); // 3 items + 1 end-stream
    let mut vals = Vec::new();
    for f in &frames[..3] {
        if let skir_rpc::DecodedFrame::Message(b) = f {
            vals.push(
                skir_rpc::framing::deserialize_message(&Serializer::int32(), b, true).unwrap(),
            );
        }
    }
    assert_eq!(vals, vec![10, 20, 30]);

    // 4. Health RPC Check + Watch over StreamingRpcClient
    let h2_client = StreamingRpcClient::new(&addr.url).unwrap();
    assert_eq!(
        h2_client.check_health("orders").await.unwrap(),
        ServingStatus::Serving
    );
    assert_eq!(
        h2_client
            .check_health("unregistered")
            .await
            .unwrap_err()
            .code,
        RpcErrorCode::NotFound
    );

    let mut watch = h2_client.watch_health("orders");
    assert_eq!(watch.next().await.unwrap().unwrap(), ServingStatus::Serving);
    server.set_health_status("orders", ServingStatus::NotServing);
    assert_eq!(
        watch.next().await.unwrap().unwrap(),
        ServingStatus::NotServing
    );
    drop(watch);

    h2_client.close().await;
    server.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn session_scaling_dns_discovery_wait_for_ready_retries_keepalive_and_goaway_drain() {
    let echo = echo_method();
    let slow = Method::new("Slow", 300, Serializer::int32(), Serializer::int32(), "");

    // 1. Session scaling when server MAX_CONCURRENT_STREAMS = 2
    let barrier = Arc::new(tokio::sync::Barrier::new(6));
    let barrier_clone = Arc::clone(&barrier);
    let mut capped_server =
        RpcServer::with_options(RpcServerOptions::new().with_max_concurrent_streams(2));
    capped_server.add_method(&slow, move |id, _ctx| {
        let b = Arc::clone(&barrier_clone);
        async move {
            b.wait().await;
            Ok(id * 2)
        }
    });
    let capped_addr = capped_server.listen("127.0.0.1", 0).await.unwrap();

    let scaling_client = StreamingRpcClient::with_options(
        &capped_addr.url,
        StreamingRpcClientOptions::new()
            .with_max_sessions_per_endpoint(4)
            .with_keepalive_interval(Duration::from_millis(40)),
    )
    .unwrap();

    let mut tasks = Vec::new();
    for i in 1..=6 {
        let c = scaling_client.clone();
        let m = slow.clone();
        tasks.push(tokio::spawn(async move {
            c.invoke_remote(&m, i).await.unwrap()
        }));
    }
    let mut results = Vec::new();
    for t in tasks {
        results.push(t.await.unwrap());
    }
    assert_eq!(results, vec![2, 4, 6, 8, 10, 12]);
    assert!(
        scaling_client.active_session_count() >= 3,
        "expected >= 3 pooled H2 sessions for 6 concurrent streams at max_concurrent_streams=2, got {}",
        scaling_client.active_session_count()
    );
    scaling_client.close().await;
    capped_server.shutdown(Duration::from_millis(100)).await;

    // 2. Dynamic `dns:///` resolution + RoundRobin + `refresh_dns`
    let mut s1 = RpcServer::new();
    let mut s2 = RpcServer::new();
    s1.add_method(&echo, |r, _| async move { Ok(format!("s1:{r}")) });
    s2.add_method(&echo, |r, _| async move { Ok(format!("s2:{r}")) });
    let a1 = s1.listen("127.0.0.1", 0).await.unwrap();
    let a2 = s2.listen("127.0.0.1", 0).await.unwrap();

    let active_ports = Arc::new(Mutex::new(vec![a1.port]));
    let ports_for_dns = Arc::clone(&active_ports);

    let dns_client = StreamingRpcClient::with_options(
        "dns:///svc.internal:9999",
        StreamingRpcClientOptions::new()
            .with_load_balancing_policy(LoadBalancingPolicy::RoundRobin)
            .with_dns_refresh_interval(Duration::ZERO)
            .with_dns_resolver(move |_host, _port| {
                let ports = ports_for_dns.lock().unwrap().clone();
                async move {
                    Ok(ports
                        .into_iter()
                        .map(|p| ResolvedDnsRecord::with_port(IpAddr::V4(Ipv4Addr::LOCALHOST), p))
                        .collect())
                }
            }),
    )
    .unwrap();

    assert_eq!(
        dns_client
            .invoke_remote(&echo, "a".to_owned())
            .await
            .unwrap(),
        "s1:a"
    );

    // Add s2 dynamically and refresh DNS
    active_ports.lock().unwrap().push(a2.port);
    dns_client.refresh_dns().await.unwrap();

    let mut seen_backends = std::collections::HashSet::new();
    for _ in 0..4 {
        let out = dns_client
            .invoke_remote(&echo, "x".to_owned())
            .await
            .unwrap();
        seen_backends.insert(out);
    }
    assert!(seen_backends.contains("s1:x") && seen_backends.contains("s2:x"));
    dns_client.close().await;
    s1.shutdown(Duration::from_millis(50)).await;
    s2.shutdown(Duration::from_millis(50)).await;

    // 3. `wait_for_ready` + Unary `RetryPolicy` + Graceful `GOAWAY` drain
    let free_port = {
        let l = StdTcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let future_url = format!("http://127.0.0.1:{free_port}");

    let attempts = Arc::new(AtomicUsize::new(0));
    let attempts_clone = Arc::clone(&attempts);
    let in_flight_started = Arc::new(Notify::new());
    let in_flight_clone = Arc::clone(&in_flight_started);

    let wait_client = StreamingRpcClient::with_options(
        &future_url,
        StreamingRpcClientOptions::new()
            .with_wait_for_ready(true)
            .with_retry_policy(
                RetryPolicy::new(3)
                    .with_initial_backoff(Duration::from_millis(15))
                    .with_jitter(false),
            ),
    )
    .unwrap();

    let call_client = wait_client.clone();
    let echo_clone = echo.clone();
    let call_task = tokio::spawn(async move {
        call_client
            .invoke_remote_with_options(
                &echo_clone,
                "delayed".to_owned(),
                CallOptions::new().with_timeout(Duration::from_secs(3)),
            )
            .await
    });

    tokio::time::sleep(Duration::from_millis(80)).await;
    let mut delayed_server = RpcServer::new();
    delayed_server.add_method(&echo, move |req, _ctx| {
        let n = attempts_clone.fetch_add(1, Ordering::SeqCst) + 1;
        async move {
            if req == "delayed" && n < 3 {
                return Err(RpcError::new(RpcErrorCode::Unavailable, "warming up"));
            }
            Ok(format!("ready-{n}:{req}"))
        }
    });
    delayed_server.add_method(&slow, move |ms, _ctx| {
        let started = Arc::clone(&in_flight_clone);
        async move {
            started.notify_waiters();
            tokio::time::sleep(Duration::from_millis(ms as u64)).await;
            Ok(ms)
        }
    });
    delayed_server.listen("127.0.0.1", free_port).await.unwrap();

    assert_eq!(call_task.await.unwrap().unwrap(), "ready-3:delayed");

    // Start an in-flight call and trigger graceful GOAWAY shutdown while it runs
    let drain_client = wait_client.clone();
    let slow_clone = slow.clone();
    let drain_call =
        tokio::spawn(async move { drain_client.invoke_remote(&slow_clone, 120).await });
    in_flight_started.notified().await;
    delayed_server.shutdown(Duration::from_secs(2)).await;
    assert_eq!(
        drain_call.await.unwrap().unwrap(),
        120,
        "in-flight RPC must finish cleanly during graceful GOAWAY drain"
    );

    wait_client.close().await;
}

#[tokio::test]
#[allow(deprecated)]
async fn fallible_method_service_error_and_unknown_error_masking() {
    let logged = Arc::new(Mutex::new(Vec::<String>::new()));
    let logged_clone = Arc::clone(&logged);

    let mut server = RpcServer::with_options(
        RpcServerOptions::new()
            .with_error_logger(move |info| {
                logged_clone.lock().unwrap().push(format!(
                    "{}:{}",
                    info.method.name(),
                    info.error_message
                ));
            })
            .with_can_send_unknown_error_message_fn(|info| {
                info.context.request_headers().get_first("x-debug") == Some("1")
            }),
    );

    let echo = echo_method();
    server.add_fallible_method(&echo, |req, _ctx| async move {
        if req == "svc-err" {
            return Err(skir_client::ServiceError {
                status_code: HttpErrorCode::_404_NotFound,
                message: "legacy missing".to_owned(),
                source: None,
            }
            .into());
        }
        if req == "boom" {
            return Err("secret database error".into());
        }
        if req == "panic" {
            panic!("unexpected panic detail");
        }
        Ok(req)
    });

    let addr = server.listen("127.0.0.1", 0).await.unwrap();
    let client = StreamingRpcClient::new(&addr.url).unwrap();

    let e1 = client
        .invoke_remote(&echo, "svc-err".to_owned())
        .await
        .unwrap_err();
    assert_eq!(e1.code, RpcErrorCode::NotFound);
    assert_eq!(e1.message, "legacy missing");

    let e2 = client
        .invoke_remote(&echo, "boom".to_owned())
        .await
        .unwrap_err();
    assert_eq!(e2.code, RpcErrorCode::Internal);
    assert_eq!(e2.message, "internal server error");

    let e3 = client
        .invoke_remote_with_options(
            &echo,
            "panic".to_owned(),
            CallOptions::new().with_header("x-debug", "1"),
        )
        .await
        .unwrap_err();
    assert_eq!(e3.code, RpcErrorCode::Internal);
    assert_eq!(e3.message, "server error: unexpected panic detail");

    assert_eq!(logged.lock().unwrap().len(), 2);

    client.close().await;
    server.shutdown(Duration::from_millis(50)).await;
}

struct TestPki {
    ca_cert_pem: Vec<u8>,
    server_cert_pem: Vec<u8>,
    server_key_pem: Vec<u8>,
    client_cert_pem: Vec<u8>,
    client_key_pem: Vec<u8>,
}

fn generate_test_mtls_pki() -> TestPki {
    let dir = std::env::temp_dir().join(format!(
        "skir-rust-rpc-mtls-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&dir).unwrap();

    let run_openssl = |args: &[&str]| {
        let out = Command::new("openssl")
            .args(args)
            .current_dir(&dir)
            .output()
            .expect("openssl required for mTLS test");
        assert!(
            out.status.success(),
            "openssl {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
    };

    // CA
    run_openssl(&[
        "req",
        "-x509",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-nodes",
        "-keyout",
        "ca.key",
        "-out",
        "ca.crt",
        "-days",
        "2",
        "-subj",
        "/CN=Skir Test CA",
    ]);

    std::fs::write(
        dir.join("server.ext"),
        "subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n",
    )
    .unwrap();
    run_openssl(&[
        "req",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-nodes",
        "-keyout",
        "server.key",
        "-out",
        "server.csr",
        "-subj",
        "/CN=localhost",
    ]);
    run_openssl(&[
        "x509",
        "-req",
        "-in",
        "server.csr",
        "-CA",
        "ca.crt",
        "-CAkey",
        "ca.key",
        "-CAcreateserial",
        "-out",
        "server.crt",
        "-days",
        "2",
        "-extfile",
        "server.ext",
    ]);

    std::fs::write(dir.join("client.ext"), "extendedKeyUsage=clientAuth\n").unwrap();
    run_openssl(&[
        "req",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-nodes",
        "-keyout",
        "client.key",
        "-out",
        "client.csr",
        "-subj",
        "/CN=skir-mtls-client",
    ]);
    run_openssl(&[
        "x509",
        "-req",
        "-in",
        "client.csr",
        "-CA",
        "ca.crt",
        "-CAkey",
        "ca.key",
        "-CAcreateserial",
        "-out",
        "client.crt",
        "-days",
        "2",
        "-extfile",
        "client.ext",
    ]);

    let pki = TestPki {
        ca_cert_pem: std::fs::read(dir.join("ca.crt")).unwrap(),
        server_cert_pem: std::fs::read(dir.join("server.crt")).unwrap(),
        server_key_pem: std::fs::read(dir.join("server.key")).unwrap(),
        client_cert_pem: std::fs::read(dir.join("client.crt")).unwrap(),
        client_key_pem: std::fs::read(dir.join("client.key")).unwrap(),
    };
    let _ = std::fs::remove_dir_all(&dir);
    pki
}

#[tokio::test]
async fn mutual_tls_exposes_peer_certificates_and_rejects_unauthenticated_clients() {
    let pki = generate_test_mtls_pki();
    let echo = echo_method();

    let server_tls = TlsServerOptions::new(pki.server_cert_pem, pki.server_key_pem)
        .with_client_ca_pem(pki.ca_cert_pem.clone())
        .with_require_client_cert(true);

    let mut server = RpcServer::with_options(RpcServerOptions::new().with_tls(server_tls));
    server.add_method(&echo, |req, ctx| async move {
        let cert_count = ctx.tls_peer_certificates().len();
        let first_len = ctx
            .tls_peer_certificates()
            .first()
            .map(|c| c.len())
            .unwrap_or(0);
        Ok(format!("certs={cert_count};bytes={first_len};msg={req}"))
    });

    let addr = server.listen("127.0.0.1", 0).await.unwrap();
    assert_eq!(addr.protocol, "https");

    // 1. Authenticated mTLS client succeeds & server sees verified peer cert DER
    let mtls_client = StreamingRpcClient::with_options(
        &addr.url,
        StreamingRpcClientOptions::new().with_tls(
            TlsClientOptions::new()
                .with_ca_pem(pki.ca_cert_pem.clone())
                .with_client_identity(pki.client_cert_pem, pki.client_key_pem)
                .with_server_name("localhost"),
        ),
    )
    .unwrap();

    let out = mtls_client
        .invoke_remote(&echo, "secure".to_owned())
        .await
        .unwrap();
    assert!(out.starts_with("certs=1;bytes="));
    assert!(out.ends_with(";msg=secure"));
    mtls_client.close().await;

    // 2. Client without client certificate is rejected during mTLS handshake
    let no_cert_client = StreamingRpcClient::with_options(
        &addr.url,
        StreamingRpcClientOptions::new().with_tls(
            TlsClientOptions::new()
                .with_ca_pem(pki.ca_cert_pem)
                .with_server_name("localhost"),
        ),
    )
    .unwrap();
    let err = no_cert_client
        .invoke_remote(&echo, "nope".to_owned())
        .await
        .unwrap_err();
    assert_eq!(err.code, RpcErrorCode::Unavailable);
    no_cert_client.close().await;

    server.shutdown(Duration::from_millis(100)).await;
}

struct StructServerInterceptor {
    header_name: &'static str,
    header_value: &'static str,
}

impl ServerInterceptor<()> for StructServerInterceptor {
    fn intercept(
        &self,
        requests: BoxServerStream,
        context: ServerCallContext<()>,
        next: ServerInterceptorNext<()>,
    ) -> BoxServerStream {
        context
            .response_headers()
            .set(self.header_name, self.header_value);
        next(requests, context)
    }
}

struct StructClientInterceptor {
    header_name: &'static str,
    header_value: &'static str,
}

impl ClientInterceptor for StructClientInterceptor {
    fn intercept(
        &self,
        mut call: ClientInterceptCall,
        requests: BoxClientRequestStream,
        next: ClientInterceptorNext,
    ) -> InterceptedClientStream {
        call.headers.set(self.header_name, self.header_value);
        next(call, requests)
    }
}

#[tokio::test]
async fn unified_interceptors_accept_closures_and_structs() {
    let echo = echo_method();
    let opts = RpcServerOptions::new()
        .with_interceptor(StructServerInterceptor {
            header_name: "x-srv-struct-opt",
            header_value: "1",
        })
        .with_interceptor(
            |reqs: BoxServerStream, ctx: ServerCallContext<()>, next: ServerInterceptorNext<()>| {
                ctx.response_headers().set("x-srv-closure-opt", "2");
                next(reqs, ctx)
            },
        );
    let mut server = RpcServer::with_options(opts);
    server
        .add_interceptor(StructServerInterceptor {
            header_name: "x-srv-struct-add",
            header_value: "3",
        })
        .add_interceptor(
            |reqs: BoxServerStream, ctx: ServerCallContext<()>, next: ServerInterceptorNext<()>| {
                ctx.response_headers().set("x-srv-closure-add", "4");
                next(reqs, ctx)
            },
        );
    server.add_method(&echo, |req, ctx| async move {
        let a = ctx
            .request_headers()
            .get_first("x-cli-struct-opt")
            .unwrap_or("");
        let b = ctx
            .request_headers()
            .get_first("x-cli-closure-opt")
            .unwrap_or("");
        let c = ctx
            .request_headers()
            .get_first("x-cli-struct-add")
            .unwrap_or("");
        let d = ctx
            .request_headers()
            .get_first("x-cli-closure-add")
            .unwrap_or("");
        Ok(format!("{req}:{a}{b}{c}{d}"))
    });

    let addr = server.listen("127.0.0.1", 0).await.unwrap();
    let client = StreamingRpcClient::with_options(
        &addr.url,
        StreamingRpcClientOptions::new()
            .with_interceptor(StructClientInterceptor {
                header_name: "x-cli-struct-opt",
                header_value: "a",
            })
            .with_interceptor(
                |mut call: ClientInterceptCall,
                 reqs: BoxClientRequestStream,
                 next: ClientInterceptorNext| {
                    call.headers.set("x-cli-closure-opt", "b");
                    next(call, reqs)
                },
            ),
    )
    .unwrap();
    client
        .add_interceptor(StructClientInterceptor {
            header_name: "x-cli-struct-add",
            header_value: "c",
        })
        .add_interceptor(
            |mut call: ClientInterceptCall,
             reqs: BoxClientRequestStream,
             next: ClientInterceptorNext| {
                call.headers.set("x-cli-closure-add", "d");
                next(call, reqs)
            },
        );

    let seen_hdr = Arc::new(Mutex::new(Headers::new()));
    let h_clone = Arc::clone(&seen_hdr);
    let out = client
        .invoke_remote_with_options(
            &echo,
            "ok".to_owned(),
            CallOptions::new().with_on_headers(move |h| {
                *h_clone.lock().unwrap() = h.clone();
            }),
        )
        .await
        .unwrap();
    assert_eq!(out, "ok:abcd");
    {
        let hdrs = seen_hdr.lock().unwrap();
        assert_eq!(hdrs.get_first("x-srv-struct-opt"), Some("1"));
        assert_eq!(hdrs.get_first("x-srv-closure-opt"), Some("2"));
        assert_eq!(hdrs.get_first("x-srv-struct-add"), Some("3"));
        assert_eq!(hdrs.get_first("x-srv-closure-add"), Some("4"));
    }

    client.close().await;
    server.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn simple_http_error_forwards_rpc_error_and_response_headers() {
    let echo = echo_method();
    let opts = RpcServerOptions::<String>::new().with_auth_extractor(|headers, ctx| async move {
        ctx.response_headers().set("x-pre-auth", "seen");
        match headers.get_first("authorization") {
            Some("Bearer ok") => Ok("user1".to_owned()),
            _ => Err(RpcError::new(RpcErrorCode::Unauthenticated, "no token")
                .with_headers([("x-auth-err", "realm-test")])),
        }
    });
    let mut server = RpcServer::with_auth_options(opts);
    server.add_method(&echo, |req, ctx| async move {
        ctx.response_headers().set("x-handler-hdr", "from-ctx");
        if req == "fail" {
            return Err(RpcError::new(RpcErrorCode::ResourceExhausted, "quota hit")
                .with_headers([("x-retry-after", "30")]));
        }
        Ok(req)
    });

    let addr = server.listen("127.0.0.1", 0).await.unwrap();
    let simple_client = SimpleRpcClient::new(&addr.url).unwrap();

    // 1. Auth error over HTTP/1.1 simple protocol forwards both ctx and rpc_err headers
    let auth_err = simple_client
        .invoke_remote(&echo, &"hi".to_owned())
        .await
        .unwrap_err();
    assert_eq!(auth_err.status_code, 401);
    assert_eq!(auth_err.headers.get_first("x-pre-auth"), Some("seen"));
    assert_eq!(auth_err.headers.get_first("x-auth-err"), Some("realm-test"));

    // 2. Handler error over HTTP/1.1 simple protocol forwards both ctx and rpc_err headers
    let handler_err = simple_client
        .invoke_remote_with_options(
            &echo,
            &"fail".to_owned(),
            SimpleCallOptions::new().with_header("authorization", "Bearer ok"),
        )
        .await
        .unwrap_err();
    assert_eq!(handler_err.status_code, 429);
    assert_eq!(
        handler_err.headers.get_first("x-handler-hdr"),
        Some("from-ctx")
    );
    assert_eq!(handler_err.headers.get_first("x-retry-after"), Some("30"));

    server.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn rpc_server_max_nesting_depth_enforced() {
    let nested_ser = Serializer::array(Serializer::array(Serializer::string()));
    let deep_ser = Serializer::array(nested_ser.clone());
    let m_nested = Method::new("Nested", 9101, nested_ser.clone(), nested_ser, "");
    let m_deep = Method::new("Deep", 9102, deep_ser.clone(), deep_ser, "");

    let mut server = RpcServer::with_options(RpcServerOptions::new().with_max_nesting_depth(2));
    server.add_method(&m_nested, |req, _ctx| async move { Ok(req) });
    server.add_method(&m_deep, |req, _ctx| async move { Ok(req) });

    let addr = server.listen("127.0.0.1", 0).await.unwrap();
    let client = StreamingRpcClient::new(&addr.url).unwrap();

    // Framed binary: depth 2 succeeds
    let ok_val = vec![vec!["ok".to_owned()]];
    let got = client.invoke_remote(&m_nested, &ok_val).await.unwrap();
    assert_eq!(got, ok_val);

    // Framed binary: depth 3 rejected with InvalidArgument
    let deep_val = vec![ok_val.clone()];
    let err = client.invoke_remote(&m_deep, &deep_val).await.unwrap_err();
    assert_eq!(err.code, RpcErrorCode::InvalidArgument);

    // HTTP/1.1 unary: depth 2 succeeds, depth 3 rejected with 400
    let simple = SimpleRpcClient::new(&addr.url).unwrap();
    let got_simple = simple.invoke_remote(&m_nested, &ok_val).await.unwrap();
    assert_eq!(got_simple, ok_val);

    let err_simple = simple.invoke_remote(&m_deep, &deep_val).await.unwrap_err();
    assert_eq!(err_simple.status_code, 400);

    server.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn rpc_server_simple_http1_body_size_limit() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpStream;

    let echo = echo_method();
    let mut server =
        RpcServer::with_options(RpcServerOptions::new().with_max_receive_message_bytes(64));
    server.add_method(&echo, |req, _ctx| async move { Ok(format!("ok:{req}")) });

    let addr = server.listen("127.0.0.1", 0).await.unwrap();
    let simple = SimpleRpcClient::new(&addr.url).unwrap();

    // Within limit succeeds with 200.
    let got = simple.invoke_remote(&echo, &"hi".to_owned()).await.unwrap();
    assert_eq!(got, "ok:hi");

    // Oversized Content-Length POST is rejected with 413.
    let big = "a".repeat(80);
    let err = simple.invoke_remote(&echo, &big).await.unwrap_err();
    assert_eq!(err.status_code, 413);

    // Oversized chunked HTTP/1.1 POST is rejected with 413.
    let mut stream = TcpStream::connect(format!("127.0.0.1:{}", addr.port))
        .await
        .unwrap();
    let chunk_body = format!("Echo:101::\"{}\"", "b".repeat(80));
    let raw_req = format!(
        "POST / HTTP/1.1\r\nHost: 127.0.0.1:{}\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{}\r\n0\r\n\r\n",
        addr.port,
        chunk_body.len(),
        chunk_body
    );
    stream.write_all(raw_req.as_bytes()).await.unwrap();
    let mut resp_buf = Vec::new();
    stream.read_to_end(&mut resp_buf).await.unwrap();
    let resp_str = String::from_utf8_lossy(&resp_buf);
    assert!(
        resp_str.starts_with("HTTP/1.1 413"),
        "expected HTTP/1.1 413, got: {resp_str}"
    );

    server.shutdown(Duration::from_millis(100)).await;
}

#[tokio::test]
async fn expose_schema_option_controls_list_studio_and_empty_query() {
    let echo = echo_method();
    let http = reqwest::Client::new();

    // Default (true): ?list, ?studio, and empty query return 200.
    let mut default_server = RpcServer::new();
    default_server.add_method(&echo, |req, _ctx| async move { Ok(format!("ok:{req}")) });
    let default_addr = default_server.listen("127.0.0.1", 0).await.unwrap();
    for suffix in ["?list", "?studio", ""] {
        let resp = http
            .get(format!("{}{suffix}", default_addr.url))
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 200, "default suffix={suffix:?}");
    }
    default_server.shutdown(Duration::from_millis(50)).await;

    // expose_schema = false: ?list, ?studio, and empty query return 404; RPC calls still work.
    let mut hidden_server =
        RpcServer::with_options(RpcServerOptions::new().with_expose_schema(false));
    hidden_server.add_method(&echo, |req, _ctx| async move { Ok(format!("ok:{req}")) });
    let hidden_addr = hidden_server.listen("127.0.0.1", 0).await.unwrap();

    for suffix in ["?list", "?studio", ""] {
        let resp = http
            .get(format!("{}{suffix}", hidden_addr.url))
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status(), 404, "hidden suffix={suffix:?}");
        assert_eq!(
            resp.headers()
                .get(reqwest::header::CONTENT_TYPE)
                .and_then(|v| v.to_str().ok()),
            Some("text/plain; charset=utf-8")
        );
        assert_eq!(resp.text().await.unwrap(), "not found");
    }

    let simple = SimpleRpcClient::new(&hidden_addr.url).unwrap();
    let got = simple
        .invoke_remote(&echo, &"hello".to_owned())
        .await
        .unwrap();
    assert_eq!(got, "ok:hello");

    hidden_server.shutdown(Duration::from_millis(50)).await;
}
