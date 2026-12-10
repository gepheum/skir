import gleam/bit_array
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import skir_client
import skir_client/method
import skir_rpc/internal/sys
import skir_rpc/server
import skir_rpc/stream

const h2_preface = <<"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n">>

const frame_data = 0

const frame_headers = 1

const frame_rst_stream = 3

const frame_settings = 4

const frame_goaway = 7

const flag_end_stream = 1

const flag_end_headers = 4

fn echo_method() -> method.Method(String, String) {
  method.Method(
    name: "Echo",
    number: 201,
    doc: "Echoes a string",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}

fn hold_bidi_method() -> method.BidiStreamingMethod(String, String) {
  method.BidiStreamingMethod(
    name: "Hold",
    number: 202,
    doc: "Holds the stream open until cancelled or closed",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}

// =============================================================================
// 1. HTTP/1.1 Unary Fallback Body Size Cap (Content-Length & Chunked)
// =============================================================================

pub fn h1_unary_body_size_cap_test() {
  let opts =
    server.RpcServerOptions(
      ..server.default_options(),
      max_receive_message_bytes: 256,
    )
  let srv =
    server.new_with_options(opts)
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok("ok:" <> req) })
  let assert Ok(running) = server.listen(srv)
  let host = server.host(running)
  let port = server.port(running)

  // (a) Valid HTTP/1.1 POST within max_receive_message_bytes -> 200
  let small_body = "Echo:201:dense:\"hi\""
  let req_ok =
    "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: "
    <> int.to_string(bit_array.byte_size(bit_array.from_string(small_body)))
    <> "\r\n\r\n"
    <> small_body
  let assert Ok(s1) = tcp_connect(host, port)
  let assert Ok(Nil) = tcp_send(s1, bit_array.from_string(req_ok))
  let assert Ok(resp1_bin) = tcp_recv_all(s1, 3000)
  let assert Ok(resp1) = bit_array.to_string(resp1_bin)
  string.starts_with(resp1, "HTTP/1.1 200 OK") |> should.equal(True)
  string.contains(resp1, "\"ok:hi\"") |> should.equal(True)

  // (b) Oversized Content-Length (upfront rejection without sending body!) -> 413
  let req_big_cl =
    "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: 1000000\r\n\r\n"
  let assert Ok(s2) = tcp_connect(host, port)
  let assert Ok(Nil) = tcp_send(s2, bit_array.from_string(req_big_cl))
  let assert Ok(resp2_bin) = tcp_recv_all(s2, 3000)
  let assert Ok(resp2) = bit_array.to_string(resp2_bin)
  string.starts_with(resp2, "HTTP/1.1 413 Payload Too Large")
  |> should.equal(True)
  string.contains(string.lowercase(resp2), "connection: close")
  |> should.equal(True)
  string.contains(
    string.lowercase(resp2),
    "content-type: text/plain; charset=utf-8",
  )
  |> should.equal(True)

  // (c) Oversized chunked POST: single chunk size header > 256 without even
  // sending chunk payload -> 413 immediately without buffering or hanging
  let req_big_chunk =
    "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n10000\r\n"
  let assert Ok(s3) = tcp_connect(host, port)
  let assert Ok(Nil) = tcp_send(s3, bit_array.from_string(req_big_chunk))
  let assert Ok(resp3_bin) = tcp_recv_all(s3, 3000)
  let assert Ok(resp3) = bit_array.to_string(resp3_bin)
  string.starts_with(resp3, "HTTP/1.1 413 Payload Too Large")
  |> should.equal(True)
  string.contains(string.lowercase(resp3), "connection: close")
  |> should.equal(True)

  // (d) Oversized chunked POST: multiple small chunks whose sum exceeds 256 -> 413
  let chunk100 = string.repeat("a", 100)
  let req_multi_chunk =
    "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n\r\n"
    <> "64\r\n"
    <> chunk100
    <> "\r\n"
    <> "64\r\n"
    <> chunk100
    <> "\r\n"
    <> "64\r\n"
    <> chunk100
    <> "\r\n0\r\n\r\n"
  let assert Ok(s4) = tcp_connect(host, port)
  let assert Ok(Nil) = tcp_send(s4, bit_array.from_string(req_multi_chunk))
  let assert Ok(resp4_bin) = tcp_recv_all(s4, 3000)
  let assert Ok(resp4) = bit_array.to_string(resp4_bin)
  string.starts_with(resp4, "HTTP/1.1 413 Payload Too Large")
  |> should.equal(True)

  server.shutdown(running, 1000)
}

// =============================================================================
// 2. HTTP/2 Simple Unary POST Body Size Cap (Upfront Content-Length & Streaming)
// =============================================================================

pub fn h2_simple_unary_body_size_cap_test() {
  let opts =
    server.RpcServerOptions(
      ..server.default_options(),
      max_receive_message_bytes: 128,
    )
  let srv =
    server.new_with_options(opts)
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok("ok:" <> req) })
  let assert Ok(running) = server.listen(srv)
  let host = server.host(running)
  let port = server.port(running)

  // (a) Upfront Content-Length > 128 on HTTP/2 simple unary POST -> 413
  let assert Ok(s1) = tcp_connect(host, port)
  let client_settings = h2_make_frame(frame_settings, 0, 0, <<>>)
  let hdr_block_cl =
    h2_encode_headers([
      #(":method", "POST"),
      #(":scheme", "http"),
      #(":authority", "127.0.0.1"),
      #(":path", "/"),
      #("content-type", "text/plain"),
      #("content-length", "10000"),
    ])
  let hdr_frame_cl =
    h2_make_frame(frame_headers, flag_end_headers, 1, hdr_block_cl)
  let assert Ok(Nil) =
    tcp_send(s1, bit_array.concat([h2_preface, client_settings, hdr_frame_cl]))
  let #(frames1, _closed1) = h2_read_frames(s1, 300)
  tcp_close(s1)
  has_data_containing(frames1, <<"Payload Too Large">>) |> should.equal(True)

  // (b) Streaming DATA frames > 128 without Content-Length -> 413
  let assert Ok(s2) = tcp_connect(host, port)
  let hdr_block_stream =
    h2_encode_headers([
      #(":method", "POST"),
      #(":scheme", "http"),
      #(":authority", "127.0.0.1"),
      #(":path", "/"),
      #("content-type", "text/plain"),
    ])
  let hdr_frame_stream =
    h2_make_frame(frame_headers, flag_end_headers, 1, hdr_block_stream)
  let chunk80 = bit_array.from_string(string.repeat("x", 80))
  let data1 = h2_make_frame(frame_data, 0, 1, chunk80)
  let data2 = h2_make_frame(frame_data, flag_end_stream, 1, chunk80)
  let assert Ok(Nil) =
    tcp_send(
      s2,
      bit_array.concat([
        h2_preface,
        client_settings,
        hdr_frame_stream,
        data1,
        data2,
      ]),
    )
  let #(frames2, _closed2) = h2_read_frames(s2, 300)
  tcp_close(s2)
  has_data_containing(frames2, <<"Payload Too Large">>) |> should.equal(True)

  server.shutdown(running, 1000)
}

// =============================================================================
// 3. HTTP/2 MAX_CONCURRENT_STREAMS Enforcement (RFC 9113 §5.1.2)
// =============================================================================

pub fn h2_max_concurrent_streams_test() {
  let started_count = sys.cell_new(0)
  let opts =
    server.RpcServerOptions(
      ..server.default_options(),
      max_concurrent_streams: 2,
    )
  let srv =
    server.new_with_options(opts)
    |> server.add_bidi_streaming_method(
      hold_bidi_method(),
      fn(reader, _writer, ctx) {
        let _ = sys.cell_update(started_count, fn(n) { n + 1 })
        server.flush_response_headers(ctx)
        // Block reading from client stream until client closes or cancels
        let _ = stream.to_list(reader)
        Ok(Nil)
      },
    )
  let assert Ok(running) = server.listen(srv)
  let host = server.host(running)
  let port = server.port(running)

  let assert Ok(sock) = tcp_connect(host, port)
  let client_settings = h2_make_frame(frame_settings, 0, 0, <<>>)
  let hdr_block =
    h2_encode_headers([
      #(":method", "POST"),
      #(":scheme", "http"),
      #(":authority", "127.0.0.1"),
      #(":path", "/Hold:202"),
      #("content-type", "application/skir"),
    ])

  // Open stream 1, stream 3 (both held open without END_STREAM), and stream 5 (exceeds limit 2!)
  let f1 = h2_make_frame(frame_headers, flag_end_headers, 1, hdr_block)
  let f3 = h2_make_frame(frame_headers, flag_end_headers, 3, hdr_block)
  let f5 = h2_make_frame(frame_headers, flag_end_headers, 5, hdr_block)

  let assert Ok(Nil) =
    tcp_send(sock, bit_array.concat([h2_preface, client_settings, f1, f3, f5]))

  let #(frames, _closed) = h2_read_frames(sock, 300)
  tcp_close(sock)

  // Verify server advertised SETTINGS_MAX_CONCURRENT_STREAMS (id=3) == 2
  find_setting(frames, 3) |> should.equal(Ok(2))

  // Verify stream 5 received RST_STREAM with REFUSED_STREAM (0x07)
  has_rst_stream(frames, 5, 7) |> should.equal(True)

  // Verify handler was only spawned for the 2 allowed streams (never for stream 5)
  sys.cell_get(started_count) |> should.equal(2)

  server.shutdown(running, 1000)
}

// =============================================================================
// 4. HTTP/2 Rapid Reset (RST_STREAM Flood / CVE-2023-44487) Guard
// =============================================================================

pub fn h2_rapid_reset_guard_test() {
  let opts =
    server.RpcServerOptions(
      ..server.default_options(),
      max_concurrent_streams: 4,
      max_rapid_resets: 10,
    )
  let srv =
    server.new_with_options(opts)
    |> server.add_bidi_streaming_method(
      hold_bidi_method(),
      fn(reader, _writer, _ctx) {
        let _ = stream.to_list(reader)
        Ok(Nil)
      },
    )
  let assert Ok(running) = server.listen(srv)
  let host = server.host(running)
  let port = server.port(running)

  let assert Ok(sock) = tcp_connect(host, port)
  let client_settings = h2_make_frame(frame_settings, 0, 0, <<>>)
  let hdr_block =
    h2_encode_headers([
      #(":method", "POST"),
      #(":scheme", "http"),
      #(":authority", "127.0.0.1"),
      #(":path", "/Hold:202"),
      #("content-type", "application/skir"),
    ])

  // Send 15 rapid HEADERS + RST_STREAM(CANCEL=8) pairs (threshold is 10)
  let flood_frames =
    int.range(from: 0, to: 15, with: [], run: fn(acc, i) {
      let sid = i * 2 + 1
      list.append(acc, [
        h2_make_frame(frame_headers, flag_end_headers, sid, hdr_block),
        h2_make_frame(frame_rst_stream, 0, sid, <<8:32>>),
      ])
    })

  let assert Ok(Nil) =
    tcp_send(
      sock,
      bit_array.concat([h2_preface, client_settings, ..flood_frames]),
    )

  let #(frames, closed) = h2_read_frames(sock, 1000)
  tcp_close(sock)

  // Server must have sent GOAWAY with ENHANCE_YOUR_CALM (0x0B = 11) and closed the connection
  has_goaway(frames, 11) |> should.equal(True)
  closed |> should.equal(True)

  server.shutdown(running, 1000)
}

// =============================================================================
// 5. Slowloris Header-Read Timeout, Header Block Size Cap & H2 Idle Timeout
// =============================================================================

pub fn slowloris_timeouts_and_header_cap_test() {
  let opts =
    server.RpcServerOptions(
      ..server.default_options(),
      header_read_timeout_ms: 200,
      idle_timeout_ms: 250,
    )
  let srv =
    server.new_with_options(opts)
    |> server.add_method(echo_method(), fn(req, _ctx) { Ok(req) })
  let assert Ok(running) = server.listen(srv)
  let host = server.host(running)
  let port = server.port(running)

  // (a) HTTP/1.1 slowloris: send incomplete header without \r\n\r\n -> closed cleanly
  let assert Ok(s1) = tcp_connect(host, port)
  let assert Ok(Nil) = tcp_send(s1, <<"POST / HTTP/1.1\r\nHost: slowloris">>)
  let assert Ok(_) = tcp_recv_all(s1, 1500)

  // (b) HTTP/1.1 oversized header block (> 64 KiB without \r\n\r\n) -> 431 & close
  let assert Ok(s2) = tcp_connect(host, port)
  let huge_hdr =
    "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: " <> string.repeat("A", 70_000)
  let assert Ok(Nil) = tcp_send(s2, bit_array.from_string(huge_hdr))
  let assert Ok(resp2_bin) = tcp_recv_all(s2, 2000)
  let assert Ok(resp2) = bit_array.to_string(resp2_bin)
  string.starts_with(resp2, "HTTP/1.1 431") |> should.equal(True)
  string.contains(string.lowercase(resp2), "connection: close")
  |> should.equal(True)

  // (c) HTTP/2 incomplete preface slowloris -> closed cleanly within timeout
  let assert Ok(s3) = tcp_connect(host, port)
  let assert Ok(Nil) = tcp_send(s3, <<"PRI * HTTP/2.0">>)
  let #(_frames3, closed3) = h2_read_frames(s3, 1500)
  tcp_close(s3)
  closed3 |> should.equal(True)

  // (d) HTTP/2 idle timeout: send full preface + SETTINGS, open no streams ->
  // server sends GOAWAY(NO_ERROR=0) and closes cleanly after idle_timeout_ms
  let assert Ok(s4) = tcp_connect(host, port)
  let client_settings = h2_make_frame(frame_settings, 0, 0, <<>>)
  let assert Ok(Nil) =
    tcp_send(s4, bit_array.concat([h2_preface, client_settings]))
  let #(frames4, closed4) = h2_read_frames(s4, 1500)
  tcp_close(s4)
  has_goaway(frames4, 0) |> should.equal(True)
  closed4 |> should.equal(True)

  server.shutdown(running, 1000)
}

// =============================================================================
// Frame Inspection Helpers
// =============================================================================

fn find_setting(
  frames: List(#(Int, Int, Int, BitArray)),
  target_id: Int,
) -> Result(Int, Nil) {
  list.find_map(frames, fn(f) {
    let #(ftype, flags, sid, payload) = f
    case ftype == frame_settings && flags == 0 && sid == 0 {
      True -> parse_setting_val(payload, target_id)
      False -> Error(Nil)
    }
  })
}

fn parse_setting_val(payload: BitArray, target_id: Int) -> Result(Int, Nil) {
  case payload {
    <<id:16, val:32, rest:bits>> ->
      case id == target_id {
        True -> Ok(val)
        False -> parse_setting_val(rest, target_id)
      }
    _ -> Error(Nil)
  }
}

fn has_rst_stream(
  frames: List(#(Int, Int, Int, BitArray)),
  target_sid: Int,
  target_err: Int,
) -> Bool {
  list.any(frames, fn(f) {
    let #(ftype, _flags, sid, payload) = f
    case ftype == frame_rst_stream && sid == target_sid, payload {
      True, <<err:32>> -> err == target_err
      _, _ -> False
    }
  })
}

fn has_goaway(frames: List(#(Int, Int, Int, BitArray)), target_err: Int) -> Bool {
  list.any(frames, fn(f) {
    let #(ftype, _flags, sid, payload) = f
    case ftype == frame_goaway && sid == 0, payload {
      True, <<_r:1, _last_sid:31, err:32, _rest:bits>> -> err == target_err
      _, _ -> False
    }
  })
}

fn has_data_containing(
  frames: List(#(Int, Int, Int, BitArray)),
  needle: BitArray,
) -> Bool {
  let assert Ok(needle_str) = bit_array.to_string(needle)
  list.any(frames, fn(f) {
    let #(ftype, _flags, _sid, payload) = f
    case ftype == frame_data {
      True ->
        case bit_array.to_string(payload) {
          Ok(s) -> string.contains(s, needle_str)
          Error(_) -> False
        }
      False -> False
    }
  })
}

// =============================================================================
// Test FFI Bindings
// =============================================================================

type TcpSocket

@external(erlang, "skir_rpc_test_ffi", "tcp_connect")
fn tcp_connect(host: String, port: Int) -> Result(TcpSocket, String)

@external(erlang, "skir_rpc_test_ffi", "tcp_send")
fn tcp_send(sock: TcpSocket, data: BitArray) -> Result(Nil, String)

@external(erlang, "skir_rpc_test_ffi", "tcp_recv_all")
fn tcp_recv_all(
  sock: TcpSocket,
  timeout_ms: Int,
) -> Result(BitArray, #(String, BitArray))

@external(erlang, "skir_rpc_test_ffi", "tcp_close")
fn tcp_close(sock: TcpSocket) -> Nil

@external(erlang, "skir_rpc_test_ffi", "h2_encode_headers")
fn h2_encode_headers(headers: List(#(String, String))) -> BitArray

@external(erlang, "skir_rpc_test_ffi", "h2_make_frame")
fn h2_make_frame(
  frame_type: Int,
  flags: Int,
  stream_id: Int,
  payload: BitArray,
) -> BitArray

@external(erlang, "skir_rpc_test_ffi", "h2_read_frames")
fn h2_read_frames(
  sock: TcpSocket,
  timeout_ms: Int,
) -> #(List(#(Int, Int, Int, BitArray)), Bool)
