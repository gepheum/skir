import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import skir_client
import skir_client/headers
import skir_client/method
import skir_client/rpc_error
import skir_client/serializer
import skir_client/simple_rpc_client
import skir_rpc
import skir_rpc/client
import skir_rpc/framing
import skir_rpc/health
import skir_rpc/internal/sys
import skir_rpc/server
import skir_rpc/stream
import skir_rpc/tls

// =============================================================================
// Test Method Descriptors
// =============================================================================

fn echo_method() -> method.Method(String, String) {
  method.Method(
    name: "Echo",
    number: 101,
    doc: "Echoes a string",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}

fn count_stream_method() -> method.ResponseStreamingMethod(Int, Int) {
  method.ResponseStreamingMethod(
    name: "Count",
    number: 102,
    doc: "Streams integers 1..n",
    request_serializer: skir_client.int32_serializer(),
    response_serializer: skir_client.int32_serializer(),
  )
}

fn sum_stream_method() -> method.RequestStreamingMethod(Int, Int) {
  method.RequestStreamingMethod(
    name: "Sum",
    number: 103,
    doc: "Sums a stream of integers",
    request_serializer: skir_client.int32_serializer(),
    response_serializer: skir_client.int32_serializer(),
  )
}

fn chat_bidi_method() -> method.BidiStreamingMethod(String, String) {
  method.BidiStreamingMethod(
    name: "Chat",
    number: 104,
    doc: "Full-duplex bidi echo",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}

// =============================================================================
// 1. All 4 RPC Modes + Headers/Trailers + Auth + Typed Error Details + using_stream_writer
// =============================================================================

pub fn all_four_modes_headers_trailers_auth_errors_test() {
  let opts =
    server.RpcServerOptions(
      ..server.default_options_with_auth(fn(hdrs) {
        case headers.get_first(hdrs, "authorization") {
          Ok("Bearer secret-token") -> Ok("user-42")
          _ ->
            Error(rpc_error.new(
              rpc_error.Unauthenticated,
              "Missing or invalid bearer token",
            ))
        }
      }),
      base_path: "/api",
    )

  let srv =
    server.new_with_options(opts)
    |> server.add_method(echo_method(), fn(req, ctx) {
      server.set_response_header(ctx, "x-served-by", "gleam-rpc")
      server.set_response_trailer(ctx, "x-caller", server.auth(ctx))
      case req {
        "fail-detail" ->
          Error(
            rpc_error.new(rpc_error.InvalidArgument, "invalid payload")
            |> rpc_error.with_detail(
              skir_client.string_serializer(),
              "bad_field_name",
            )
            |> rpc_error.with_detail(skir_client.int32_serializer(), 99),
          )
        _ -> {
          let tag =
            headers.get_first(server.request_headers(ctx), "x-req-tag")
            |> result.unwrap("none")
          Ok(req <> ":" <> server.auth(ctx) <> ":" <> tag)
        }
      }
    })
    |> server.add_response_streaming_method(
      count_stream_method(),
      skir_rpc.using_stream_writer(fn(n, writer, ctx) {
        server.set_response_header(ctx, "x-stream", "yes")
        server.flush_response_headers(ctx)
        let res = emit_range(1, n, writer)
        server.set_response_trailer(ctx, "x-emitted", int.to_string(n))
        res
      }),
    )
    |> server.add_request_streaming_method(sum_stream_method(), fn(reader, ctx) {
      use items <- result.try(stream.to_list(reader))
      let total = list.fold(items, 0, fn(a, b) { a + b })
      server.set_response_trailer(
        ctx,
        "x-count",
        int.to_string(list.length(items)),
      )
      Ok(total)
    })
    |> server.add_bidi_streaming_method(
      chat_bidi_method(),
      fn(reader, writer, ctx) {
        server.flush_response_headers(ctx)
        bidi_echo_loop(reader, writer, server.auth(ctx))
      },
    )

  let assert Ok(running) = server.listen(srv)

  // Unauthenticated client fails with Unauthenticated
  let assert Ok(unauth_client) = client.new(server.url(running))
  let assert Error(unauth_err) =
    client.invoke_remote(unauth_client, echo_method(), "hi")
  unauth_err.code |> should.equal(rpc_error.Unauthenticated)
  client.close(unauth_client)

  // Authenticated client
  let c_opts =
    client.StreamingRpcClientOptions(
      ..client.default_options(),
      default_headers: headers.of([#("authorization", "Bearer secret-token")]),
    )
  let assert Ok(c) = client.new_with_options(server.url(running), c_opts)
  client.connect(c) |> should.equal(Ok(Nil))

  // 1. Unary + on_headers + on_trailers + per-call headers
  let seen_h = sys.cell_new(headers.empty())
  let seen_t = sys.cell_new(headers.empty())
  let call_opts =
    client.CallOptions(
      ..client.default_call_options(),
      headers: headers.of([#("x-req-tag", "t1")]),
      on_headers: Some(fn(h) { sys.cell_set(seen_h, h) }),
      on_trailers: Some(fn(t) { sys.cell_set(seen_t, t) }),
    )
  let assert Ok(reply) =
    client.invoke_remote_with_options(c, echo_method(), "hello", call_opts)
  reply |> should.equal("hello:user-42:t1")
  headers.get_first(sys.cell_get(seen_h), "x-served-by")
  |> should.equal(Ok("gleam-rpc"))
  headers.get_first(sys.cell_get(seen_t), "x-caller")
  |> should.equal(Ok("user-42"))

  // 1b. Typed error details
  let assert Error(detail_err) =
    client.invoke_remote(c, echo_method(), "fail-detail")
  detail_err.code |> should.equal(rpc_error.InvalidArgument)
  detail_err.message |> should.equal("invalid payload")
  rpc_error.get_detail(detail_err, skir_client.string_serializer())
  |> should.equal(Ok("bad_field_name"))
  rpc_error.get_detail(detail_err, skir_client.int32_serializer())
  |> should.equal(Ok(99))
  headers.get_first(detail_err.trailers, "x-caller")
  |> should.equal(Ok("user-42"))

  // 2. Response streaming
  let assert Ok(s_call) =
    client.invoke_response_stream(c, count_stream_method(), 5)
  let assert Ok(nums) = stream.collect_responses(s_call)
  nums |> should.equal([1, 2, 3, 4, 5])
  headers.get_first(stream.server_stream_headers(s_call), "x-stream")
  |> should.equal(Ok("yes"))
  headers.get_first(stream.server_stream_trailers(s_call), "x-emitted")
  |> should.equal(Ok("5"))

  // 3a. Request streaming (list helper)
  let assert Ok(sum1) =
    client.invoke_request_stream(c, sum_stream_method(), [10, 20, 30])
  sum1 |> should.equal(60)

  // 3b. Request streaming (imperative ClientWritableCall)
  let assert Ok(w_call) = client.open_client_stream(c, sum_stream_method())
  stream.write_request(w_call, 7) |> should.equal(Ok(Nil))
  stream.write_request(w_call, 8) |> should.equal(Ok(Nil))
  stream.end_requests(w_call) |> should.equal(Ok(Nil))
  let assert Ok(sum2) = stream.await_response(w_call)
  sum2 |> should.equal(15)
  headers.get_first(stream.client_stream_trailers(w_call), "x-count")
  |> should.equal(Ok("2"))

  // 4. Bidi streaming (interleaved write/read)
  let assert Ok(b_call) = client.open_bidi_stream(c, chat_bidi_method())
  stream.bidi_write(b_call, "ping1") |> should.equal(Ok(Nil))
  stream.bidi_next(b_call) |> should.equal(Ok(Some("user-42:ping1")))
  stream.bidi_write(b_call, "ping2") |> should.equal(Ok(Nil))
  stream.bidi_next(b_call) |> should.equal(Ok(Some("user-42:ping2")))
  stream.bidi_end(b_call) |> should.equal(Ok(Nil))
  stream.bidi_next(b_call) |> should.equal(Ok(None))

  // 5. SimpleRpcClient against RpcServer (same port!)
  let simple_opts =
    simple_rpc_client.SimpleRpcClientOptions(
      ..simple_rpc_client.default_options(),
      default_headers: headers.of([#("authorization", "Bearer secret-token")]),
    )
  let assert Ok(sc) =
    simple_rpc_client.new_with_options(server.url(running), simple_opts)
  let assert Ok(simple_reply) =
    simple_rpc_client.invoke_remote(sc, echo_method(), "via-http1")
  simple_reply |> should.equal("via-http1:user-42:none")

  // SimpleRpcClient structured error + typed detail decoding!
  let assert Error(simple_err) =
    simple_rpc_client.invoke_remote(sc, echo_method(), "fail-detail")
  simple_err.code |> should.equal(rpc_error.InvalidArgument)
  simple_err.message |> should.equal("invalid payload")
  rpc_error.get_detail(simple_err, skir_client.string_serializer())
  |> should.equal(Ok("bad_field_name"))
  let _ = simple_rpc_client.close(sc)

  client.close(c)
  server.shutdown(running, 2000)
}

// =============================================================================
// 2. Gzip & Deflate Compression + Zip-Bomb Protection
// =============================================================================

pub fn gzip_and_deflate_e2e_test() {
  let srv_opts =
    server.RpcServerOptions(
      ..server.default_options(),
      response_compression: "gzip",
      min_compression_bytes: 64,
    )
  let srv =
    server.new_with_options(srv_opts)
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok(req) })
  let assert Ok(running) = server.listen(srv)

  let big_payload = string.repeat("compressible-skir-payload-", 40)

  // Client with gzip request compression
  let seen_enc = sys.cell_new("")
  let assert Ok(c_gz) =
    client.new_with_options(
      server.url(running),
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        request_compression: "gzip",
        min_compression_bytes: 64,
      ),
    )
  let assert Ok(res1) =
    client.invoke_remote_with_options(
      c_gz,
      echo_method(),
      big_payload,
      client.CallOptions(
        ..client.default_call_options(),
        on_headers: Some(fn(h) {
          sys.cell_set(
            seen_enc,
            headers.get_first(h, "skir-encoding") |> result.unwrap(""),
          )
        }),
      ),
    )
  res1 |> should.equal(big_payload)
  sys.cell_get(seen_enc) |> should.equal("gzip")

  // Per-call deflate request compression
  let assert Ok(res2) =
    client.invoke_remote_with_options(
      c_gz,
      echo_method(),
      big_payload,
      client.CallOptions(
        ..client.default_call_options(),
        request_compression: Some("deflate"),
      ),
    )
  res2 |> should.equal(big_payload)

  // Zip-bomb / max_receive_message_bytes protection on client
  let assert Ok(c_small) =
    client.new_with_options(
      server.url(running),
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        max_receive_message_bytes: 200,
      ),
    )
  let assert Error(bomb_err) =
    client.invoke_remote(c_small, echo_method(), big_payload)
  bomb_err.code |> should.equal(rpc_error.ResourceExhausted)

  client.close(c_small)
  client.close(c_gz)
  server.shutdown(running, 2000)
}

// =============================================================================
// 3. Deadlines, Cancellation & parent_context Cascading
// =============================================================================

pub fn deadline_cancellation_and_parent_context_test() {
  let backend_cancelled = sys.cell_new(False)

  // Backend Server B
  let srv_b =
    server.new()
    |> server.add_method(echo_method(), fn(req, ctx) {
      case req {
        "slow" -> {
          server.on_cancel(ctx, fn() { sys.cell_set(backend_cancelled, True) })
          wait_until_cancelled(ctx, 2000)
          case server.is_cancelled(ctx) {
            True ->
              Error(rpc_error.new(rpc_error.Cancelled, "backend cancelled"))
            False -> Ok("finished")
          }
        }
        _ -> Ok("b:" <> req)
      }
    })
    |> server.add_response_streaming_method(
      count_stream_method(),
      fn(_n, writer, ctx) {
        server.flush_response_headers(ctx)
        let _ = stream.write(writer, 1)
        wait_until_cancelled(ctx, 2000)
        sys.cell_set(backend_cancelled, server.is_cancelled(ctx))
        Ok(Nil)
      },
    )
  let assert Ok(run_b) = server.listen(srv_b)
  let assert Ok(client_to_b) = client.new(server.url(run_b))

  // Frontend Server A calls Server B with parent_context
  let srv_a =
    server.new()
    |> server.add_method(echo_method(), fn(req, ctx) {
      client.invoke_remote_with_options(
        client_to_b,
        echo_method(),
        req,
        client.CallOptions(
          ..client.default_call_options(),
          parent_context: Some(server.as_parent_context(ctx)),
        ),
      )
    })
  let assert Ok(run_a) = server.listen(srv_a)
  let assert Ok(client_to_a) = client.new(server.url(run_a))

  // Cascading deadline: short timeout on A -> cascades to B -> DeadlineExceeded
  let assert Error(dl_err) =
    client.invoke_remote_with_options(
      client_to_a,
      echo_method(),
      "slow",
      client.CallOptions(..client.default_call_options(), timeout_ms: Some(150)),
    )
  dl_err.code |> should.equal(rpc_error.DeadlineExceeded)
  sys.sleep_ms(100)
  sys.cell_get(backend_cancelled) |> should.be_true()

  // Client stream cancellation via cancel_server_stream
  sys.cell_set(backend_cancelled, False)
  let assert Ok(s_call) =
    client.invoke_response_stream(client_to_b, count_stream_method(), 100)
  stream.next_response(s_call) |> should.equal(Ok(Some(1)))
  stream.cancel_server_stream(s_call)
  sys.sleep_ms(150)
  sys.cell_get(backend_cancelled) |> should.be_true()

  client.close(client_to_a)
  client.close(client_to_b)
  server.shutdown(run_a, 2000)
  server.shutdown(run_b, 2000)
}

// =============================================================================
// 4. Interceptors & Unary RetryPolicy
// =============================================================================

pub fn interceptors_and_retries_test() {
  let attempts = sys.cell_new(0)
  let log = sys.cell_new([])

  let srv_interceptor = fn(
    call: server.ServerInterceptCall(Nil),
    next: fn() -> Result(Nil, rpc_error.RpcError),
  ) {
    let _ =
      sys.cell_update(log, fn(xs) {
        list.append(xs, ["srv:" <> call.method.name])
      })
    server.set_response_header(call.context, "x-srv-intercept", "1")
    next()
  }

  let srv =
    server.new_with_options(
      server.RpcServerOptions(..server.default_options(), interceptors: [
        srv_interceptor,
      ]),
    )
    |> server.add_method(echo_method(), fn(req, ctx) {
      let n = sys.cell_update(attempts, fn(x) { x + 1 })
      let ci =
        headers.get_first(server.request_headers(ctx), "x-client-intercept")
        |> result.unwrap("")
      case n < 3 {
        True -> Error(rpc_error.new(rpc_error.Unavailable, "try again"))
        False -> Ok(req <> ":" <> ci <> ":" <> int.to_string(n))
      }
    })
  let assert Ok(running) = server.listen(srv)

  let client_interceptor = fn(
    call: client.ClientInterceptCall,
    next: fn(client.ClientInterceptCall) -> Result(Nil, rpc_error.RpcError),
  ) {
    let modified =
      client.intercept_with_header(call, "x-client-intercept", "ok")
    next(modified)
  }

  let assert Ok(c) =
    client.new_with_options(
      server.url(running),
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        interceptors: [client_interceptor],
        retry_policy: Some(
          client.RetryPolicy(
            ..client.default_retry_policy(),
            max_attempts: 3,
            initial_backoff_ms: 10,
            max_backoff_ms: 50,
          ),
        ),
      ),
    )

  let assert Ok(reply) = client.invoke_remote(c, echo_method(), "retry-me")
  reply |> should.equal("retry-me:ok:3")
  list.length(sys.cell_get(log)) |> should.equal(3)

  client.close(c)
  server.shutdown(running, 2000)
}

// =============================================================================
// 5. DNS Load Balancing (RoundRobin & PickFirst) + wait_for_ready
// =============================================================================

pub fn dns_load_balancing_and_wait_for_ready_test() {
  let srv1 =
    server.new()
    |> server.add_method(echo_method(), fn(_req, _ctx) { Ok("s1") })
  let srv2 =
    server.new()
    |> server.add_method(echo_method(), fn(_req, _ctx) { Ok("s2") })
  let assert Ok(r1) = server.listen(srv1)
  let assert Ok(r2) = server.listen(srv2)

  // Static multi-URL RoundRobin
  let assert Ok(c_rr) =
    client.new_multi(
      [server.url(r1), server.url(r2)],
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        load_balancing_policy: client.RoundRobin,
      ),
    )
  let assert Ok(a1) = client.invoke_remote(c_rr, echo_method(), "")
  let assert Ok(a2) = client.invoke_remote(c_rr, echo_method(), "")
  let assert Ok(a3) = client.invoke_remote(c_rr, echo_method(), "")
  a1 |> should.equal("s1")
  a2 |> should.equal("s2")
  a3 |> should.equal("s1")
  client.close(c_rr)

  // Static multi-URL PickFirst
  let assert Ok(c_pf) =
    client.new_multi(
      [server.url(r1), server.url(r2)],
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        load_balancing_policy: client.PickFirst,
      ),
    )
  client.invoke_remote(c_pf, echo_method(), "") |> should.equal(Ok("s1"))
  client.invoke_remote(c_pf, echo_method(), "") |> should.equal(Ok("s1"))
  client.close(c_pf)

  // dns:/// with custom dns_resolver
  let dns_target = "dns:///fake.internal:" <> int.to_string(server.port(r1))
  let assert Ok(c_dns) =
    client.new_with_options(
      dns_target,
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        dns_resolver: Some(fn(_host) { Ok(["127.0.0.1"]) }),
      ),
    )
  client.invoke_remote(c_dns, echo_method(), "") |> should.equal(Ok("s1"))
  client.close(c_dns)

  server.shutdown(r1, 1000)
  server.shutdown(r2, 1000)

  // wait_for_ready: pick an unused port, start server 100ms later
  let delayed_srv =
    server.new()
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok("ready:" <> req) })
  // Grab a free ephemeral port by listening and shutting down briefly
  let assert Ok(tmp) = server.listen(server.new())
  let free_port = server.port(tmp)
  server.shutdown(tmp, 500)

  let delayed_running_cell = sys.cell_new(None)
  sys.spawn_fn(fn() {
    sys.sleep_ms(120)
    case server.listen_on(delayed_srv, "127.0.0.1", free_port) {
      Ok(r) -> sys.cell_set(delayed_running_cell, Some(r))
      Error(_) -> Nil
    }
  })

  let assert Ok(c_wfr) =
    client.new_with_options(
      "http://127.0.0.1:" <> int.to_string(free_port),
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        wait_for_ready: True,
        default_timeout_ms: Some(3000),
      ),
    )
  let assert Ok(wfr_reply) = client.invoke_remote(c_wfr, echo_method(), "go")
  wfr_reply |> should.equal("ready:go")
  client.close(c_wfr)
  case sys.cell_get(delayed_running_cell) {
    Some(r) -> server.shutdown(r, 1000)
    None -> Nil
  }
}

// =============================================================================
// 6. Health Check / Watch / /healthz + ?list + ?studio + OPTIONS CORS + GET Unary
// =============================================================================

pub fn health_discovery_studio_cors_and_http1_get_test() {
  let srv =
    server.new_with_options(
      server.RpcServerOptions(..server.default_options(), base_path: "/rpc"),
    )
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok("hi:" <> req) })
    |> server.set_health_status("payments", health.Serving)

  let assert Ok(running) = server.listen(srv)
  let base_url = server.url(running)

  // HTTP GET /healthz
  let assert Ok(#(200, _, <<"SERVING">>)) =
    ffi_http_request("GET", base_url <> "/healthz", [], <<>>)
  let assert Ok(#(200, _, <<"SERVING">>)) =
    ffi_http_request("GET", base_url <> "/healthz?service=payments", [], <<>>)
  let assert Ok(#(404, _, _)) =
    ffi_http_request("GET", base_url <> "/healthz?service=unknown", [], <<>>)

  // HTTP ?list
  let assert Ok(#(200, _, list_bytes)) =
    ffi_http_request("GET", base_url <> "?list", [], <<>>)
  let assert Ok(list_str) = bit_array.to_string(list_bytes)
  string.contains(list_str, "\"Echo\"") |> should.be_true()
  string.contains(list_str, "\"requestStream\": false") |> should.be_true()
  string.contains(list_str, "skir.health.Check") |> should.be_false()

  // HTTP ?studio
  let assert Ok(#(200, _, studio_bytes)) =
    ffi_http_request("GET", base_url <> "?studio", [], <<>>)
  let assert Ok(studio_str) = bit_array.to_string(studio_bytes)
  string.contains(studio_str, "skir-studio-app") |> should.be_true()

  // HTTP empty query (default expose_schema = True)
  let assert Ok(#(200, _, empty_bytes)) =
    ffi_http_request("GET", base_url, [], <<>>)
  let assert Ok(empty_str) = bit_array.to_string(empty_bytes)
  string.contains(empty_str, "skir-studio-app") |> should.be_true()

  // HTTP OPTIONS CORS
  let assert Ok(#(204, cors_hdrs, _)) =
    ffi_http_request("OPTIONS", base_url, [], <<>>)
  let cors_map = headers.from_list(cors_hdrs)
  headers.get_first(cors_map, "access-control-allow-origin")
  |> should.equal(Ok("*"))

  // HTTP GET query-string unary RPC
  let assert Ok(#(200, _, get_body)) =
    ffi_http_request(
      "GET",
      base_url <> "?" <> sys.url_encode("Echo:101::\"browser\""),
      [],
      <<>>,
    )
  bit_array.to_string(get_body) |> should.equal(Ok("\"hi:browser\""))

  // StreamingRpcClient check_health & watch_health
  let assert Ok(c) = client.new(base_url)
  client.check_health(c, "") |> should.equal(Ok(health.Serving))
  client.check_health(c, "payments") |> should.equal(Ok(health.Serving))
  let assert Error(nf) = client.check_health(c, "missing")
  nf.code |> should.equal(rpc_error.NotFound)

  let assert Ok(watch_call) = client.watch_health(c, "payments")
  stream.next_response(watch_call) |> should.equal(Ok(Some(health.Serving)))
  server.set_running_health_status(running, "payments", health.NotServing)
  stream.next_response(watch_call) |> should.equal(Ok(Some(health.NotServing)))
  stream.cancel_server_stream(watch_call)

  client.close(c)
  server.shutdown(running, 2000)
}

pub fn expose_schema_false_test() {
  let srv =
    server.new_with_options(
      server.RpcServerOptions(
        ..server.default_options(),
        base_path: "/rpc",
        expose_schema: False,
      ),
    )
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok("hi:" <> req) })

  let assert Ok(running) = server.listen(srv)
  let base_url = server.url(running)

  // ?list, ?studio, and empty query return 404 "not found"
  let assert Ok(#(404, _, <<"not found">>)) =
    ffi_http_request("GET", base_url <> "?list", [], <<>>)
  let assert Ok(#(404, _, <<"not found">>)) =
    ffi_http_request("GET", base_url <> "?studio", [], <<>>)
  let assert Ok(#(404, _, <<"not found">>)) =
    ffi_http_request("GET", base_url, [], <<>>)

  // Normal HTTP GET query-string unary RPC still returns 200
  let assert Ok(#(200, _, get_body)) =
    ffi_http_request(
      "GET",
      base_url <> "?" <> sys.url_encode("Echo:101::\"browser\""),
      [],
      <<>>,
    )
  bit_array.to_string(get_body) |> should.equal(Ok("\"hi:browser\""))

  // Normal framed RPC call still succeeds
  let assert Ok(c) = client.new(base_url)
  client.invoke_remote(c, echo_method(), "world")
  |> should.equal(Ok("hi:world"))

  client.close(c)
  server.shutdown(running, 2000)
}

// =============================================================================
// 7. TLS (h2) & Mutual TLS (mTLS)
// =============================================================================

pub fn tls_and_mtls_test() {
  let #(ca_pem, server_cert, server_key, client_cert, client_key) =
    ffi_generate_test_certs()

  let saw_peer_cert = sys.cell_new(False)

  let srv =
    server.new_with_options(
      server.RpcServerOptions(
        ..server.default_options(),
        tls: Some(tls.TlsServerOptions(
          cert_pem: server_cert,
          key_pem: server_key,
          ca_pem: Some(ca_pem),
          require_client_cert: True,
        )),
      ),
    )
    |> server.add_method(echo_method(), fn(req, ctx) {
      case server.peer_cert_der(ctx) {
        Some(_) -> sys.cell_set(saw_peer_cert, True)
        None -> Nil
      }
      Ok("mtls:" <> req)
    })

  let assert Ok(running) = server.listen(srv)
  string.starts_with(server.url(running), "https://") |> should.be_true()

  // Client with valid mTLS cert succeeds
  let assert Ok(c_ok) =
    client.new_with_options(
      server.url(running),
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        tls: Some(tls.TlsClientOptions(
          ca_pem: Some(ca_pem),
          cert_pem: Some(client_cert),
          key_pem: Some(client_key),
          server_name: Some("localhost"),
          reject_unauthorized: True,
        )),
      ),
    )
  client.invoke_remote(c_ok, echo_method(), "secure")
  |> should.equal(Ok("mtls:secure"))
  sys.cell_get(saw_peer_cert) |> should.be_true()
  client.close(c_ok)

  // Client WITHOUT client cert is rejected by mTLS server
  let assert Ok(c_no_cert) =
    client.new_with_options(
      server.url(running),
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        tls: Some(tls.TlsClientOptions(
          ca_pem: Some(ca_pem),
          cert_pem: None,
          key_pem: None,
          server_name: Some("localhost"),
          reject_unauthorized: True,
        )),
      ),
    )
  let assert Error(mtls_err) =
    client.invoke_remote(c_no_cert, echo_method(), "nope")
  mtls_err.code |> should.equal(rpc_error.Unavailable)
  client.close(c_no_cert)

  server.shutdown(running, 2000)
}

pub fn framed_binary_serialization_and_json_compat_test() {
  let assert Ok(running) =
    server.new()
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok("echo:" <> req) })
    |> server.listen()

  // 1. Send a UTF-8 JSON framed request; server must accept it transparently
  //    and respond with Skir binary (starting with "skir").
  let json_frame = framing.wrap_raw_frame(0, <<"\"from-json\"":utf8>>)
  let assert Ok(#(status, _hdrs, body)) =
    ffi_http_request(
      "POST",
      server.url(running) <> "/Echo:101",
      [#("content-type", "application/skir")],
      json_frame,
    )
  status |> should.equal(200)
  let decoder = framing.new_decoder(4_194_304, None)
  let assert Ok(#(frames, _)) = framing.decode_chunk(decoder, body)
  let assert [framing.MessageFrame(payload), framing.EndStreamFrame(eos)] =
    frames
  eos.code |> should.equal(0)
  let assert <<"skir", _:bits>> = payload
  serializer.from_bytes(skir_client.string_serializer(), payload)
  |> should.equal(Ok("echo:from-json"))

  // 2. Send a Skir binary framed request; server responds with Skir binary.
  let bin_req = serializer.to_bytes(skir_client.string_serializer(), "from-bin")
  let bin_frame = framing.wrap_raw_frame(0, bin_req)
  let assert Ok(#(status2, _hdrs2, body2)) =
    ffi_http_request(
      "POST",
      server.url(running) <> "/Echo:101",
      [#("content-type", "application/skir")],
      bin_frame,
    )
  status2 |> should.equal(200)
  let assert Ok(#(frames2, _)) =
    framing.decode_chunk(framing.new_decoder(4_194_304, None), body2)
  let assert [framing.MessageFrame(payload2), framing.EndStreamFrame(eos2)] =
    frames2
  eos2.code |> should.equal(0)
  let assert <<"skir", _:bits>> = payload2
  serializer.from_bytes(skir_client.string_serializer(), payload2)
  |> should.equal(Ok("echo:from-bin"))

  server.shutdown(running, 2000)
}

pub fn rpc_server_max_nesting_depth_test() {
  let nested_ser =
    skir_client.list_serializer(
      skir_client.list_serializer(skir_client.int32_serializer()),
    )
  let nested_method =
    method.Method(
      name: "Nested",
      number: 111,
      doc: "Echoes nested list",
      request_serializer: nested_ser,
      response_serializer: nested_ser,
    )
  let deep_ser = skir_client.list_serializer(nested_ser)

  let opts =
    server.RpcServerOptions(..server.default_options(), max_nesting_depth: 2)
  let assert Ok(running) =
    server.new_with_options(opts)
    |> server.add_method(nested_method, fn(req, _ctx) { Ok(req) })
    |> server.listen()

  // Framed: depth 2 accepted via StreamingRpcClient
  let assert Ok(c) = client.new(server.url(running))
  client.invoke_remote(c, nested_method, [[1, 2]])
  |> should.equal(Ok([[1, 2]]))

  // Framed: depth 3 Skir binary rejected with InvalidArgument (code 3)
  let deep_bin = serializer.to_bytes(deep_ser, [[[1]]])
  let assert Ok(#(200, _, body_bin)) =
    ffi_http_request(
      "POST",
      server.url(running) <> "/Nested:111",
      [#("content-type", "application/skir")],
      framing.wrap_raw_frame(0, deep_bin),
    )
  let assert Ok(#([framing.EndStreamFrame(eos_bin)], _)) =
    framing.decode_chunk(framing.new_decoder(4_194_304, None), body_bin)
  eos_bin.code |> should.equal(3)

  // Framed: depth 3 JSON rejected with InvalidArgument (code 3)
  let assert Ok(#(200, _, body_json)) =
    ffi_http_request(
      "POST",
      server.url(running) <> "/Nested:111",
      [#("content-type", "application/skir")],
      framing.wrap_raw_frame(0, <<"[[[1]]]":utf8>>),
    )
  let assert Ok(#([framing.EndStreamFrame(eos_json)], _)) =
    framing.decode_chunk(framing.new_decoder(4_194_304, None), body_json)
  eos_json.code |> should.equal(3)

  // HTTP/1.1 unary fallback colon format: depth 2 accepted, depth 3 rejected (400)
  let assert Ok(#(s_ok_colon, _, _)) =
    ffi_http_request(
      "POST",
      server.url(running),
      [#("content-type", "text/plain")],
      <<"Nested:111::[[1,2]]":utf8>>,
    )
  s_ok_colon |> should.equal(200)

  let assert Ok(#(s_err_colon, _, _)) =
    ffi_http_request(
      "POST",
      server.url(running),
      [#("content-type", "text/plain")],
      <<"Nested:111::[[[1]]]":utf8>>,
    )
  s_err_colon |> should.equal(400)

  // HTTP/1.1 unary fallback JSON object format: depth 2 accepted, depth 3 rejected (400)
  let assert Ok(#(s_ok_obj, _, _)) =
    ffi_http_request(
      "POST",
      server.url(running),
      [#("content-type", "application/json")],
      <<"{\"method\":\"Nested\",\"request\":[[1,2]]}":utf8>>,
    )
  s_ok_obj |> should.equal(200)

  let assert Ok(#(s_err_obj, _, _)) =
    ffi_http_request(
      "POST",
      server.url(running),
      [#("content-type", "application/json")],
      <<"{\"method\":\"Nested\",\"request\":[[[1]]]}":utf8>>,
    )
  s_err_obj |> should.equal(400)

  client.close(c)
  server.shutdown(running, 2000)
}

// =============================================================================
// Helpers & Test FFI
// =============================================================================

fn emit_range(
  cur: Int,
  max: Int,
  writer: stream.StreamWriter(Int),
) -> Result(Nil, rpc_error.RpcError) {
  case cur > max {
    True -> Ok(Nil)
    False ->
      case stream.write(writer, cur) {
        Ok(Nil) -> emit_range(cur + 1, max, writer)
        Error(e) -> Error(e)
      }
  }
}

fn bidi_echo_loop(
  reader: stream.StreamReader(String),
  writer: stream.StreamWriter(String),
  prefix: String,
) -> Result(Nil, rpc_error.RpcError) {
  case stream.next(reader) {
    Ok(None) -> Ok(Nil)
    Error(e) -> Error(e)
    Ok(Some(msg)) ->
      case stream.write(writer, prefix <> ":" <> msg) {
        Ok(Nil) -> bidi_echo_loop(reader, writer, prefix)
        Error(e) -> Error(e)
      }
  }
}

fn wait_until_cancelled(ctx: server.ServerCallContext(a), max_ms: Int) -> Nil {
  case max_ms <= 0 || server.is_cancelled(ctx) {
    True -> Nil
    False -> {
      sys.sleep_ms(20)
      wait_until_cancelled(ctx, max_ms - 20)
    }
  }
}

@external(erlang, "skir_rpc_test_ffi", "http_request")
fn ffi_http_request(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> Result(#(Int, List(#(String, String)), BitArray), String)

@external(erlang, "skir_rpc_test_ffi", "generate_test_certs")
fn ffi_generate_test_certs() -> #(String, String, String, String, String)
