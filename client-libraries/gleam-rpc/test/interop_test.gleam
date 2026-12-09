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
import skir_client/simple_rpc_client
import skir_rpc/client
import skir_rpc/internal/sys
import skir_rpc/server
import skir_rpc/stream

fn ts_rpc_esm() -> String {
  ffi_cwd() <> "/../typescript-rpc/dist/esm/index.js"
}

fn ts_client_esm() -> String {
  ffi_cwd() <> "/../typescript/dist/esm/skir-client.js"
}

fn echo_method() -> method.Method(String, String) {
  method.Method(
    name: "Echo",
    number: 101,
    doc: "Echo",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}

fn count_method() -> method.ResponseStreamingMethod(Int, Int) {
  method.ResponseStreamingMethod(
    name: "Count",
    number: 102,
    doc: "Count",
    request_serializer: skir_client.int32_serializer(),
    response_serializer: skir_client.int32_serializer(),
  )
}

fn sum_method() -> method.RequestStreamingMethod(Int, Int) {
  method.RequestStreamingMethod(
    name: "Sum",
    number: 103,
    doc: "Sum",
    request_serializer: skir_client.int32_serializer(),
    response_serializer: skir_client.int32_serializer(),
  )
}

fn chat_method() -> method.BidiStreamingMethod(String, String) {
  method.BidiStreamingMethod(
    name: "Chat",
    number: 104,
    doc: "Chat",
    request_serializer: skir_client.string_serializer(),
    response_serializer: skir_client.string_serializer(),
  )
}

fn watch_cancel_method() -> method.ResponseStreamingMethod(Int, Int) {
  method.ResponseStreamingMethod(
    name: "WatchCancel",
    number: 105,
    doc: "WatchCancel",
    request_serializer: skir_client.int32_serializer(),
    response_serializer: skir_client.int32_serializer(),
  )
}

// =============================================================================
// Direction 1: Gleam StreamingRpcClient & SimpleRpcClient -> TypeScript RpcServer
// =============================================================================

pub fn gleam_clients_against_typescript_server_test() {
  let ts_server_script = "
import { RpcServer, RpcError } from '" <> ts_rpc_esm() <> "';
import { primitiveSerializer } from '" <> ts_client_esm() <> "';

const strSer = primitiveSerializer('string');
const intSer = primitiveSerializer('int32');

const Echo = { name: 'Echo', number: 101, doc: '', requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: false };
const Count = { name: 'Count', number: 102, doc: '', requestSerializer: intSer, responseSerializer: intSer, requestStream: false, responseStream: true };
const Sum = { name: 'Sum', number: 103, doc: '', requestSerializer: intSer, responseSerializer: intSer, requestStream: true, responseStream: false };
const Chat = { name: 'Chat', number: 104, doc: '', requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true };
const WatchCancel = { name: 'WatchCancel', number: 105, doc: '', requestSerializer: intSer, responseSerializer: intSer, requestStream: false, responseStream: true };

const server = new RpcServer({
  basePath: '/interop',
  responseCompression: 'gzip',
  minCompressionBytes: 32,
});

server.addMethod(Echo, async (req, ctx) => {
  ctx.responseHeaders.set('x-ts-header', 'from-ts');
  ctx.responseTrailers.set('x-ts-trailer', ctx.requestHeaders.get('x-gleam-req') ?? 'none');
  if (req === 'fail') {
    throw new RpcError('invalid_argument', 'ts-bad-input')
      .withDetail(strSer, 'ts-detail-str')
      .withDetail(intSer, 777);
  }
  return 'ts:' + req;
});

server.addMethod(Count, async function* (n, ctx) {
  ctx.responseHeaders.set('x-ts-stream', 'ok');
  if (n < 0) {
    yield 1;
    throw new RpcError('aborted', 'mid-stream-ts').withDetail(strSer, 'mid-detail');
  }
  for (let i = 1; i <= n; i++) {
    yield i;
  }
  ctx.responseTrailers.set('x-ts-count', String(n));
});

server.addMethod(Sum, async (reqs, ctx) => {
  let total = 0;
  for await (const x of reqs) total += x;
  ctx.responseTrailers.set('x-ts-sum', String(total));
  return total;
});

server.addMethod(Chat, async function* (reqs, _ctx) {
  for await (const msg of reqs) {
    yield 'ts-chat:' + msg;
  }
});

server.addMethod(WatchCancel, async function* (_n, ctx) {
  ctx.flushResponseHeaders();
  yield 1;
  await new Promise((resolve) => {
    if (ctx.signal.aborted) return resolve();
    ctx.signal.addEventListener('abort', resolve, { once: true });
    setTimeout(resolve, 3000);
  });
});

const addr = await server.listen({ port: 0, host: '127.0.0.1' });
process.stdout.write('READY ' + addr.url + '\\n');
"

  let assert Ok(ts_srv) = ffi_start_node_server(ts_server_script, [])
  let #(_, _, ts_url) = ts_srv

  let assert Ok(c) =
    client.new_with_options(
      ts_url,
      client.StreamingRpcClientOptions(
        ..client.default_options(),
        request_compression: "gzip",
        min_compression_bytes: 32,
      ),
    )

  // 1. Unary + gzip + headers + trailers
  let big_msg = string.repeat("gleam-to-ts-", 10)
  let seen_h = sys.cell_new(headers.empty())
  let seen_t = sys.cell_new(headers.empty())
  let assert Ok(u_res) =
    client.invoke_remote_with_options(
      c,
      echo_method(),
      big_msg,
      client.CallOptions(
        ..client.default_call_options(),
        headers: headers.of([#("x-gleam-req", "hello-ts")]),
        on_headers: Some(fn(h) { sys.cell_set(seen_h, h) }),
        on_trailers: Some(fn(t) { sys.cell_set(seen_t, t) }),
      ),
    )
  u_res |> should.equal("ts:" <> big_msg)
  headers.get_first(sys.cell_get(seen_h), "x-ts-header")
  |> should.equal(Ok("from-ts"))
  headers.get_first(sys.cell_get(seen_t), "x-ts-trailer")
  |> should.equal(Ok("hello-ts"))

  // 1b. Typed error details from TS -> Gleam
  let assert Error(ts_err) = client.invoke_remote(c, echo_method(), "fail")
  ts_err.code |> should.equal(rpc_error.InvalidArgument)
  ts_err.message |> should.equal("ts-bad-input")
  rpc_error.get_detail(ts_err, skir_client.string_serializer())
  |> should.equal(Ok("ts-detail-str"))
  rpc_error.get_detail(ts_err, skir_client.int32_serializer())
  |> should.equal(Ok(777))

  // 2. Response streaming
  let assert Ok(s_call) = client.invoke_response_stream(c, count_method(), 4)
  stream.collect_responses(s_call) |> should.equal(Ok([1, 2, 3, 4]))
  headers.get_first(stream.server_stream_headers(s_call), "x-ts-stream")
  |> should.equal(Ok("ok"))
  headers.get_first(stream.server_stream_trailers(s_call), "x-ts-count")
  |> should.equal(Ok("4"))

  // 2b. Mid-stream 0x02 error from TS -> Gleam
  let assert Ok(mid_call) = client.invoke_response_stream(c, count_method(), -1)
  stream.next_response(mid_call) |> should.equal(Ok(Some(1)))
  let assert Error(mid_err) = stream.next_response(mid_call)
  mid_err.code |> should.equal(rpc_error.Aborted)
  mid_err.message |> should.equal("mid-stream-ts")
  rpc_error.get_detail(mid_err, skir_client.string_serializer())
  |> should.equal(Ok("mid-detail"))

  // 3. Request streaming
  let assert Ok(sum_val) =
    client.invoke_request_stream(c, sum_method(), [5, 10, 15])
  sum_val |> should.equal(30)

  // 4. Bidi streaming
  let assert Ok(b_call) = client.open_bidi_stream(c, chat_method())
  stream.bidi_write(b_call, "one") |> should.equal(Ok(Nil))
  stream.bidi_next(b_call) |> should.equal(Ok(Some("ts-chat:one")))
  stream.bidi_write(b_call, "two") |> should.equal(Ok(Nil))
  stream.bidi_next(b_call) |> should.equal(Ok(Some("ts-chat:two")))
  stream.bidi_end(b_call) |> should.equal(Ok(Nil))
  stream.bidi_next(b_call) |> should.equal(Ok(None))

  // 5. Client stream cancellation
  let assert Ok(c_call) =
    client.invoke_response_stream(c, watch_cancel_method(), 1)
  stream.next_response(c_call) |> should.equal(Ok(Some(1)))
  stream.cancel_server_stream(c_call)

  // 6. SimpleRpcClient (HTTP/1.1) -> TypeScript RpcServer
  let assert Ok(sc) = simple_rpc_client.new(ts_url)
  simple_rpc_client.invoke_remote(sc, echo_method(), "simple")
  |> should.equal(Ok("ts:simple"))
  let _ = simple_rpc_client.close(sc)

  client.close(c)
  ffi_stop_port(ts_srv)
}

// =============================================================================
// Direction 2: TypeScript StreamingRpcClient, WebStreamingRpcClient & SimpleRpcClient -> Gleam RpcServer
// =============================================================================

pub fn typescript_clients_against_gleam_server_test() {
  let gleam_saw_cancel = sys.cell_new(False)

  let srv =
    server.new_with_options(
      server.RpcServerOptions(
        ..server.default_options(),
        base_path: "/interop",
        response_compression: "gzip",
        min_compression_bytes: 32,
      ),
    )
    |> server.add_method(echo_method(), fn(req, ctx) {
      server.set_response_header(ctx, "x-gleam-header", "from-gleam")
      let tag =
        headers.get_first(server.request_headers(ctx), "x-ts-req")
        |> result.unwrap("none")
      server.set_response_trailer(ctx, "x-gleam-trailer", tag)
      case req {
        "fail" ->
          Error(
            rpc_error.new(rpc_error.InvalidArgument, "gleam-bad-input")
            |> rpc_error.with_detail(
              skir_client.string_serializer(),
              "gleam-detail-str",
            )
            |> rpc_error.with_detail(skir_client.int32_serializer(), 888),
          )
        _ -> Ok("gleam:" <> req)
      }
    })
    |> server.add_response_streaming_method(count_method(), fn(n, writer, ctx) {
      server.set_response_header(ctx, "x-gleam-stream", "ok")
      case n < 0 {
        True -> {
          let _ = stream.write(writer, 1)
          Error(
            rpc_error.new(rpc_error.Aborted, "mid-stream-gleam")
            |> rpc_error.with_detail(
              skir_client.string_serializer(),
              "gleam-mid-detail",
            ),
          )
        }
        False -> {
          let res = emit_range(1, n, writer)
          server.set_response_trailer(ctx, "x-gleam-count", int.to_string(n))
          res
        }
      }
    })
    |> server.add_request_streaming_method(sum_method(), fn(reader, ctx) {
      use items <- result.try(stream.to_list(reader))
      let total = list.fold(items, 0, fn(a, b) { a + b })
      server.set_response_trailer(ctx, "x-gleam-sum", int.to_string(total))
      Ok(total)
    })
    |> server.add_bidi_streaming_method(chat_method(), fn(reader, writer, ctx) {
      server.flush_response_headers(ctx)
      bidi_loop(reader, writer)
    })
    |> server.add_response_streaming_method(
      watch_cancel_method(),
      fn(_n, writer, ctx) {
        server.flush_response_headers(ctx)
        let _ = stream.write(writer, 1)
        wait_cancel(ctx, 2000)
        sys.cell_set(gleam_saw_cancel, server.is_cancelled(ctx))
        Ok(Nil)
      },
    )

  let assert Ok(running) = server.listen(srv)

  let ts_client_script = "
import assert from 'node:assert/strict';
import { StreamingRpcClient, WebStreamingRpcClient, SimpleRpcClient, RpcError } from '" <> ts_rpc_esm() <> "';
import { primitiveSerializer } from '" <> ts_client_esm() <> "';

const url = process.env.GLEAM_URL;
const strSer = primitiveSerializer('string');
const intSer = primitiveSerializer('int32');

const Echo = { name: 'Echo', number: 101, doc: '', requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: false };
const Count = { name: 'Count', number: 102, doc: '', requestSerializer: intSer, responseSerializer: intSer, requestStream: false, responseStream: true };
const Sum = { name: 'Sum', number: 103, doc: '', requestSerializer: intSer, responseSerializer: intSer, requestStream: true, responseStream: false };
const Chat = { name: 'Chat', number: 104, doc: '', requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true };
const WatchCancel = { name: 'WatchCancel', number: 105, doc: '', requestSerializer: intSer, responseSerializer: intSer, requestStream: false, responseStream: true };

// 1. StreamingRpcClient (HTTP/2 h2c + gzip)
const client = new StreamingRpcClient(url, {
  requestCompression: 'gzip',
  minCompressionBytes: 32,
});

const bigMsg = 'ts-to-gleam-'.repeat(10);
let gotH = '';
let gotT = '';
const uRes = await client.invokeRemote(Echo, bigMsg, {
  headers: { 'x-ts-req': 'from-ts-client' },
  onHeaders: (h) => { gotH = h.get('x-gleam-header') ?? ''; },
  onTrailers: (t) => { gotT = t.get('x-gleam-trailer') ?? ''; },
});
assert.equal(uRes, 'gleam:' + bigMsg);
assert.equal(gotH, 'from-gleam');
assert.equal(gotT, 'from-ts-client');

// 1b. Typed error details from Gleam -> TS
let caughtErr;
try {
  await client.invokeRemote(Echo, 'fail');
} catch (e) {
  caughtErr = e;
}
assert.ok(caughtErr instanceof RpcError);
assert.equal(caughtErr.code, 'invalid_argument');
assert.equal(caughtErr.message, 'gleam-bad-input');
assert.equal(caughtErr.getDetail(strSer), 'gleam-detail-str');
assert.equal(caughtErr.getDetail(intSer), 888);

// 2. Response streaming
const nums = [];
const sCall = client.invokeRemote(Count, 4);
for await (const x of sCall) nums.push(x);
assert.deepEqual(nums, [1, 2, 3, 4]);
assert.equal((await sCall.headers).get('x-gleam-stream'), 'ok');
assert.equal((await sCall.trailers).get('x-gleam-count'), '4');

// 2b. Mid-stream 0x02 error
const midNums = [];
let midErr;
try {
  for await (const x of client.invokeRemote(Count, -1)) midNums.push(x);
} catch (e) {
  midErr = e;
}
assert.deepEqual(midNums, [1]);
assert.ok(midErr instanceof RpcError);
assert.equal(midErr.code, 'aborted');
assert.equal(midErr.getDetail(strSer), 'gleam-mid-detail');

// 3. Request streaming
async function* genInts() { yield 10; yield 20; yield 30; }
const sumVal = await client.invokeRemote(Sum, genInts());
assert.equal(sumVal, 60);

// 4. Bidi streaming
const bCall = client.openStream(Chat);
await bCall.write('alpha');
await bCall.write('beta');
await bCall.end();
const chatOut = [];
for await (const r of bCall) chatOut.push(r);
assert.deepEqual(chatOut, ['gleam-chat:alpha', 'gleam-chat:beta']);

// 5. Client stream cancellation
for await (const x of client.invokeRemote(WatchCancel, 1)) {
  assert.equal(x, 1);
  break;
}

await client.close();

// 6. WebStreamingRpcClient (HTTP/1.1 chunked application/skir)
const webClient = new WebStreamingRpcClient(url);
assert.equal(await webClient.invokeRemote(Echo, 'web-hello'), 'gleam:web-hello');
const webNums = [];
for await (const x of webClient.invokeRemote(Count, 3)) webNums.push(x);
assert.deepEqual(webNums, [1, 2, 3]);

// 7. SimpleRpcClient (HTTP/1.1 POST + GET)
const simpleClient = new SimpleRpcClient(url);
assert.equal(await simpleClient.invokeRemote(Echo, 'simple-post'), 'gleam:simple-post');
assert.equal(await simpleClient.invokeRemote(Echo, 'simple-get', { httpMethod: 'GET' }), 'gleam:simple-get');

console.log('INTEROP_OK');
"

  let assert Ok(out) =
    ffi_run_node_script(ts_client_script, [#("GLEAM_URL", server.url(running))])
  string.contains(out, "INTEROP_OK") |> should.be_true()

  sys.sleep_ms(150)
  sys.cell_get(gleam_saw_cancel) |> should.be_true()

  server.shutdown(running, 2000)
}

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

fn bidi_loop(
  reader: stream.StreamReader(String),
  writer: stream.StreamWriter(String),
) -> Result(Nil, rpc_error.RpcError) {
  case stream.next(reader) {
    Ok(None) -> Ok(Nil)
    Error(e) -> Error(e)
    Ok(Some(msg)) ->
      case stream.write(writer, "gleam-chat:" <> msg) {
        Ok(Nil) -> bidi_loop(reader, writer)
        Error(e) -> Error(e)
      }
  }
}

fn wait_cancel(ctx: server.ServerCallContext(a), max_ms: Int) -> Nil {
  case max_ms <= 0 || server.is_cancelled(ctx) {
    True -> Nil
    False -> {
      sys.sleep_ms(20)
      wait_cancel(ctx, max_ms - 20)
    }
  }
}

type NodePort

@external(erlang, "skir_rpc_test_ffi", "run_node_script")
fn ffi_run_node_script(
  script: String,
  env: List(#(String, String)),
) -> Result(String, String)

@external(erlang, "skir_rpc_test_ffi", "start_node_server")
fn ffi_start_node_server(
  script: String,
  env: List(#(String, String)),
) -> Result(#(NodePort, String, String), String)

@external(erlang, "skir_rpc_test_ffi", "stop_port")
fn ffi_stop_port(srv: #(NodePort, String, String)) -> Nil

@external(erlang, "skir_rpc_test_ffi", "cwd")
fn ffi_cwd() -> String
