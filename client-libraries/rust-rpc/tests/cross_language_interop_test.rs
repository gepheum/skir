use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures_util::StreamExt;
use skir_client::{
    BidiStreamingMethod, Method, RequestStreamingMethod, ResponseStreamingMethod, RpcError,
    RpcErrorCode, Serializer, SimpleRpcClient,
};
use skir_rpc::{
    using_stream_writer, CallOptions, RequestStream, RpcServer, RpcServerOptions,
    StreamingRpcClient, StreamingRpcClientOptions,
};

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .to_path_buf()
}

fn file_url_literal(path: &Path) -> String {
    format!("\"file://{}\"", path.to_str().unwrap())
}

fn echo_method() -> Method<String, String> {
    Method::new("Echo", 500, Serializer::string(), Serializer::string(), "")
}

fn range_method() -> ResponseStreamingMethod<i32, i32> {
    ResponseStreamingMethod::new("Range", 501, Serializer::int32(), Serializer::int32(), "")
}

fn sum_method() -> RequestStreamingMethod<i32, i32> {
    RequestStreamingMethod::new("Sum", 502, Serializer::int32(), Serializer::int32(), "")
}

fn upper_method() -> BidiStreamingMethod<String, String> {
    BidiStreamingMethod::new("Upper", 503, Serializer::string(), Serializer::string(), "")
}

#[tokio::test]
async fn typescript_clients_interoperate_with_rust_rpc_server() {
    let root = repo_root();
    let ts_client_js = root.join("client-libraries/typescript/dist/esm/skir-client.js");
    let ts_rpc_js = root.join("client-libraries/typescript-rpc/dist/esm/index.js");
    let ts_web_js = root.join("client-libraries/typescript-rpc/dist/esm/web-client.js");
    assert!(
        ts_client_js.exists() && ts_rpc_js.exists() && ts_web_js.exists(),
        "Built TypeScript skir-client and skir-rpc dist files are required"
    );

    let mut server = RpcServer::with_auth_options(
        RpcServerOptions::<String>::new()
            .with_base_path("/interop")
            .with_response_compression("gzip")
            .with_min_compression_bytes(16)
            .with_sync_auth_extractor(|hdrs, _ctx| {
                Ok(hdrs.get_first("x-client").unwrap_or("anon").to_owned())
            }),
    );

    server.add_method(&echo_method(), |req, ctx| async move {
        if req == "fail" {
            return Err(
                RpcError::new(RpcErrorCode::InvalidArgument, "rust rejected")
                    .with_headers([("x-err-from", "rust")])
                    .with_detail(&Serializer::string(), &"detail:from-rust".to_owned()),
            );
        }
        ctx.response_headers().set("x-srv", "rust");
        ctx.response_trailers().set("x-trl", "ok");
        Ok(format!("{}:{req}", ctx.auth()))
    });

    server.add_method(
        &range_method(),
        using_stream_writer(|n, writer, _ctx| async move {
            for i in 1..=n {
                writer.write(i).await?;
            }
            Ok(())
        }),
    );

    server.add_method(&sum_method(), |mut reqs, _ctx| async move {
        let mut total = 0;
        while let Some(v) = reqs.next().await {
            total += v?;
        }
        Ok(total)
    });

    server.add_method(
        &upper_method(),
        using_stream_writer(|mut reqs: RequestStream<String>, writer, _ctx| async move {
            while let Some(s) = reqs.next().await {
                writer.write(s?.to_uppercase()).await?;
            }
            Ok(())
        }),
    );

    let addr = server.listen("127.0.0.1", 0).await.unwrap();

    let script = format!(
        r#"
import assert from "node:assert/strict";
import {{ primitiveSerializer, SimpleRpcClient }} from {};
import {{ RpcError, StreamingRpcClient }} from {};
import {{ WebStreamingRpcClient }} from {};

const strSer = primitiveSerializer("string");
const i32Ser = primitiveSerializer("int32");
const Echo = {{ name: "Echo", number: 500, requestSerializer: strSer, responseSerializer: strSer, doc: "" }};
const Range = {{ name: "Range", number: 501, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" }};
const Sum = {{ name: "Sum", number: 502, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" }};
const Upper = {{ name: "Upper", number: 503, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" }};

const url = {:?};

// 1. TypeScript SimpleRpcClient (POST & GET) -> Rust RpcServer
const simple = new SimpleRpcClient(url, {{ headers: {{ "x-client": "ts-simple" }} }});
assert.equal(await simple.invokeRemote(Echo, "hi-post"), "ts-simple:hi-post");
assert.equal(await simple.invokeRemote(Echo, "hi-get", {{ httpMethod: "GET" }}), "ts-simple:hi-get");

// 2. TypeScript WebStreamingRpcClient (HTTP/1.1 fetch + ReadableStream + gzip) -> Rust RpcServer
const web = new WebStreamingRpcClient(url, {{ headers: {{ "x-client": "ts-web" }}, requestCompression: "gzip", minCompressionBytes: 16 }});
const webBig = "fetch-data-".repeat(15);
assert.equal(await web.invokeRemote(Echo, webBig), "ts-web:" + webBig);
const webNums = [];
for await (const x of web.invokeRemote(Range, 4)) webNums.push(x);
assert.deepEqual(webNums, [1, 2, 3, 4]);

// 3. TypeScript StreamingRpcClient (HTTP/2 all 4 modes + gzip + headers/trailers + error details) -> Rust RpcServer
const h2 = new StreamingRpcClient(url, {{ headers: {{ "x-client": "ts-h2" }}, requestCompression: "gzip", minCompressionBytes: 16 }});
try {{
  let hdr = "", trl = "";
  const big = "hello-rust-".repeat(20);
  const out = await h2.invokeRemote(Echo, big, {{
    onHeaders: (h) => {{ hdr = h.get("x-srv") ?? ""; }},
    onTrailers: (t) => {{ trl = t.get("x-trl") ?? ""; }},
  }});
  assert.equal(out, "ts-h2:" + big);
  assert.equal(hdr, "rust");
  assert.equal(trl, "ok");

  await assert.rejects(
    () => h2.invokeRemote(Echo, "fail"),
    (err) => {{
      assert(err instanceof RpcError);
      assert.equal(err.code, "invalid_argument");
      assert.equal(err.getDetail(strSer), "detail:from-rust");
      assert.equal(err.headers.get("x-err-from"), "rust");
      return true;
    }},
  );

  const partial = [];
  for await (const v of h2.invokeRemote(Range, 20)) {{
    partial.push(v);
    if (partial.length === 3) break;
  }}
  assert.deepEqual(partial, [1, 2, 3]);

  assert.equal(await h2.invokeRemote(Sum, [10, 15, 17]), 42);

  const replies = [];
  for await (const r of h2.invokeRemote(Upper, ["rust", "tokio"])) replies.push(r);
  assert.deepEqual(replies, ["RUST", "TOKIO"]);
}} finally {{
  await h2.close();
}}
"#,
        file_url_literal(&ts_client_js),
        file_url_literal(&ts_rpc_js),
        file_url_literal(&ts_web_js),
        addr.url
    );

    let output = tokio::task::spawn_blocking(move || {
        Command::new("node")
            .args(["--input-type=module", "-e", &script])
            .output()
            .expect("failed to execute node")
    })
    .await
    .unwrap();

    server.shutdown(Duration::from_millis(100)).await;

    assert!(
        output.status.success(),
        "Node client interop script failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[tokio::test]
async fn rust_clients_interoperate_with_typescript_rpc_server() {
    let root = repo_root();
    let ts_client_js = root.join("client-libraries/typescript/dist/esm/skir-client.js");
    let ts_rpc_js = root.join("client-libraries/typescript-rpc/dist/esm/index.js");
    assert!(ts_client_js.exists() && ts_rpc_js.exists());

    let script = format!(
        r#"
import {{ primitiveSerializer, RpcError }} from {};
import {{ RpcServer }} from {};

const strSer = primitiveSerializer("string");
const i32Ser = primitiveSerializer("int32");
const Echo = {{ name: "Echo", number: 500, requestSerializer: strSer, responseSerializer: strSer, doc: "" }};
const Range = {{ name: "Range", number: 501, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" }};
const Sum = {{ name: "Sum", number: 502, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" }};
const Upper = {{ name: "Upper", number: 503, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" }};

const server = new RpcServer({{ basePath: "/ts", responseCompression: "gzip", minCompressionBytes: 16 }});
server.addMethod(Echo, async (req, ctx) => {{
  if (req === "fail") {{
    throw new RpcError("permission_denied", "ts denied", {{
      headers: {{ "x-ts-err": "denied" }},
    }}).withDetail(strSer, "detail:from-ts");
  }}
  ctx.responseHeaders.set("x-srv", "ts-node");
  ctx.responseTrailers.set("x-trl", "ts-done");
  return "ts:" + req;
}});
server.addMethod(Range, async function* (n) {{
  for (let i = 1; i <= n; i++) yield i;
}});
server.addMethod(Sum, async (reqs) => {{
  let s = 0;
  for await (const v of reqs) s += v;
  return s;
}});
server.addMethod(Upper, async function* (reqs) {{
  for await (const s of reqs) yield s.toUpperCase();
}});

const addr = await server.listen({{ port: 0, host: "127.0.0.1" }});
process.stdout.write(addr.url + "\n");
process.stdin.resume();
process.stdin.on("end", async () => {{
  await server.shutdown({{ gracePeriodMs: 100 }});
  process.exit(0);
}});
"#,
        file_url_literal(&ts_client_js),
        file_url_literal(&ts_rpc_js)
    );

    let mut child = Command::new("node")
        .args(["--input-type=module", "-e", &script])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("failed to spawn TS server");

    let mut stdout_reader = BufReader::new(child.stdout.take().unwrap());
    let mut url_line = String::new();
    stdout_reader.read_line(&mut url_line).unwrap();
    let url = url_line.trim().to_owned();
    assert!(!url.is_empty(), "TS server did not output URL");

    let echo = echo_method();
    let range = range_method();
    let sum = sum_method();
    let upper = upper_method();

    // 1. Rust SimpleRpcClient (POST) -> TS RpcServer
    let simple = SimpleRpcClient::new(&url).unwrap();
    assert_eq!(
        simple
            .invoke_remote(&echo, &"from-rust-simple".to_owned())
            .await
            .unwrap(),
        "ts:from-rust-simple"
    );

    // 2. Rust StreamingRpcClient (deflate & br compression, all 4 modes, typed error details) -> TS RpcServer
    let client = StreamingRpcClient::with_options(
        &url,
        StreamingRpcClientOptions::new()
            .with_request_compression("deflate")
            .with_min_compression_bytes(16),
    )
    .unwrap();

    let hdr = Arc::new(Mutex::new(String::new()));
    let trl = Arc::new(Mutex::new(String::new()));
    let h_c = Arc::clone(&hdr);
    let t_c = Arc::clone(&trl);
    let big = "rust-to-ts-".repeat(20);
    let res = client
        .invoke_remote_with_options(
            &echo,
            &big,
            CallOptions::new()
                .with_on_headers(move |h| {
                    *h_c.lock().unwrap() = h.get_first("x-srv").unwrap_or("").to_owned()
                })
                .with_on_trailers(move |t| {
                    *t_c.lock().unwrap() = t.get_first("x-trl").unwrap_or("").to_owned()
                }),
        )
        .await
        .unwrap();
    assert_eq!(res, format!("ts:{big}"));
    tokio::time::sleep(Duration::from_millis(10)).await;
    assert_eq!(*hdr.lock().unwrap(), "ts-node");
    assert_eq!(*trl.lock().unwrap(), "ts-done");

    let err = client
        .invoke_remote(&echo, "fail".to_owned())
        .await
        .unwrap_err();
    assert_eq!(err.code, RpcErrorCode::PermissionDenied);
    assert_eq!(
        err.get_detail(&Serializer::string()).as_deref(),
        Some("detail:from-ts")
    );
    assert_eq!(err.headers.get_first("x-ts-err"), Some("denied"));

    // Early Drop cancellation on response stream
    let mut r_stream = client.invoke_remote(&range, 10);
    let mut first_three = Vec::new();
    while let Some(v) = r_stream.next().await {
        first_three.push(v.unwrap());
        if first_three.len() == 3 {
            break;
        }
    }
    drop(r_stream);
    assert_eq!(first_three, vec![1, 2, 3]);

    assert_eq!(client.invoke_remote(&sum, vec![7, 8, 9]).await.unwrap(), 24);

    let mut u_stream = client.invoke_remote(&upper, vec!["hello".to_owned(), "world".to_owned()]);
    let mut u_out = Vec::new();
    while let Some(s) = u_stream.next().await {
        u_out.push(s.unwrap());
    }
    assert_eq!(u_out, vec!["HELLO".to_owned(), "WORLD".to_owned()]);

    client.close().await;
    drop(child.stdin.take());
    assert!(child.wait().unwrap().success());
}

#[tokio::test]
async fn rust_and_python_skir_rpc_interoperate_bidirectionally() {
    let root = repo_root();
    let py_bin = root.join("client-libraries/python-rpc/.venv/bin/python");
    assert!(py_bin.exists(), "Python RPC virtualenv required");
    let py_path = format!(
        "{}:{}",
        root.join("client-libraries/python").display(),
        root.join("client-libraries/python-rpc/src").display()
    );

    // -------------------------------------------------------------------------
    // Direction A: Python SimpleRpcClient & StreamingRpcClient -> Rust RpcServer
    // -------------------------------------------------------------------------
    let mut rust_server = RpcServer::with_options(
        RpcServerOptions::new()
            .with_base_path("/rs")
            .with_response_compression("gzip")
            .with_min_compression_bytes(16),
    );
    rust_server.add_method(&echo_method(), |req, _ctx| async move {
        if req == "fail" {
            return Err(RpcError::new(RpcErrorCode::NotFound, "missing in rust")
                .with_detail(&Serializer::string(), &"detail:rs-to-py".to_owned()));
        }
        Ok(format!("rs:{req}"))
    });
    rust_server.add_method(
        &range_method(),
        using_stream_writer(|n, writer, _ctx| async move {
            for i in 1..=n {
                writer.write(i).await?;
            }
            Ok(())
        }),
    );
    rust_server.add_method(&sum_method(), |mut reqs, _ctx| async move {
        let mut s = 0;
        while let Some(v) = reqs.next().await {
            s += v?;
        }
        Ok(s)
    });
    rust_server.add_method(
        &upper_method(),
        using_stream_writer(|mut reqs: RequestStream<String>, writer, _ctx| async move {
            while let Some(s) = reqs.next().await {
                writer.write(s?.to_uppercase()).await?;
            }
            Ok(())
        }),
    );

    let rs_addr = rust_server.listen("127.0.0.1", 0).await.unwrap();

    let py_client_script = format!(
        r#"
import asyncio
import skir
import skir_rpc

str_ser = skir.primitive_serializer("string")
i32_ser = skir.primitive_serializer("int32")
Echo = skir.Method("Echo", 500, str_ser, str_ser, "")
Range = skir.ResponseStreamingMethod("Range", 501, i32_ser, i32_ser, "")
Sum = skir.RequestStreamingMethod("Sum", 502, i32_ser, i32_ser, "")
Upper = skir.BidiStreamingMethod("Upper", 503, str_ser, str_ser, "")

async def main():
    url = {:?}
    simple = skir.SimpleRpcClient(url)
    assert await simple.invoke_remote_async(Echo, "py-simple") == "rs:py-simple"

    async with skir_rpc.StreamingRpcClient(url, request_compression="gzip", min_compression_bytes=16) as c:
        assert await c.invoke_remote(Echo, "py-h2-" * 10) == "rs:" + ("py-h2-" * 10)
        try:
            await c.invoke_remote(Echo, "fail")
            raise AssertionError("expected RpcError")
        except skir.RpcError as e:
            assert e.code == "not_found"
            assert e.get_detail(str_ser) == "detail:rs-to-py"

        nums = [x async for x in c.invoke_remote(Range, 4)]
        assert nums == [1, 2, 3, 4], nums
        assert await c.invoke_remote(Sum, [11, 13, 18]) == 42
        up = [s async for s in c.invoke_remote(Upper, ["py", "rs"])]
        assert up == ["PY", "RS"], up

asyncio.run(main())
"#,
        rs_addr.url
    );

    let py_bin_clone = py_bin.clone();
    let py_path_clone = py_path.clone();
    let py_client_out = tokio::task::spawn_blocking(move || {
        Command::new(&py_bin_clone)
            .args(["-c", &py_client_script])
            .env("PYTHONPATH", &py_path_clone)
            .output()
            .expect("failed to execute python client")
    })
    .await
    .unwrap();

    rust_server.shutdown(Duration::from_millis(100)).await;
    assert!(
        py_client_out.status.success(),
        "Python client -> Rust server failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&py_client_out.stdout),
        String::from_utf8_lossy(&py_client_out.stderr)
    );

    // -------------------------------------------------------------------------
    // Direction B: Rust SimpleRpcClient & StreamingRpcClient -> Python RpcServer
    // -------------------------------------------------------------------------
    let py_server_script = r#"
import asyncio
import sys
import skir
import skir_rpc

str_ser = skir.primitive_serializer("string")
i32_ser = skir.primitive_serializer("int32")
Echo = skir.Method("Echo", 500, str_ser, str_ser, "")
Range = skir.ResponseStreamingMethod("Range", 501, i32_ser, i32_ser, "")
Sum = skir.RequestStreamingMethod("Sum", 502, i32_ser, i32_ser, "")
Upper = skir.BidiStreamingMethod("Upper", 503, str_ser, str_ser, "")

async def main():
    server = skir_rpc.RpcServer(base_path="/py", response_compression="gzip", min_compression_bytes=16)

    async def handle_echo(req, ctx):
        if req == "fail":
            raise skir.RpcError("already_exists", "py duplicate").with_detail(str_ser, "detail:py-to-rs")
        ctx.response_headers.set("x-py", "yes")
        ctx.response_trailers.set("x-py-trl", "done")
        return "py:" + req

    async def handle_range(n, ctx):
        for i in range(1, n + 1):
            yield i

    async def handle_sum(reqs, ctx):
        total = 0
        async for v in reqs:
            total += v
        return total

    async def handle_upper(reqs, ctx):
        async for s in reqs:
            yield s.upper()

    server.add_method(Echo, handle_echo)
    server.add_method(Range, handle_range)
    server.add_method(Sum, handle_sum)
    server.add_method(Upper, handle_upper)

    addr = await server.listen(port=0, host="127.0.0.1")
    sys.stdout.write(addr.url + "\n")
    sys.stdout.flush()

    loop = asyncio.get_running_loop()
    await loop.run_in_executor(None, sys.stdin.read)
    await server.shutdown(grace_period_secs=0.1)

asyncio.run(main())
"#;

    let mut py_child = Command::new(&py_bin)
        .args(["-c", py_server_script])
        .env("PYTHONPATH", &py_path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("failed to spawn Python RpcServer");

    let mut py_reader = BufReader::new(py_child.stdout.take().unwrap());
    let mut py_url_line = String::new();
    py_reader.read_line(&mut py_url_line).unwrap();
    let py_url = py_url_line.trim().to_owned();
    assert!(!py_url.is_empty(), "Python server failed to print URL");

    let echo = echo_method();
    let range = range_method();
    let sum = sum_method();
    let upper = upper_method();

    let rs_simple = SimpleRpcClient::new(&py_url).unwrap();
    assert_eq!(
        rs_simple
            .invoke_remote(&echo, &"rust-simple".to_owned())
            .await
            .unwrap(),
        "py:rust-simple"
    );

    let rs_h2 = StreamingRpcClient::with_options(
        &py_url,
        StreamingRpcClientOptions::new()
            .with_request_compression("gzip")
            .with_min_compression_bytes(16),
    )
    .unwrap();

    let big_msg = "rust-h2-".repeat(15);
    assert_eq!(
        rs_h2.invoke_remote(&echo, &big_msg).await.unwrap(),
        format!("py:{big_msg}")
    );

    let py_err = rs_h2
        .invoke_remote(&echo, "fail".to_owned())
        .await
        .unwrap_err();
    assert_eq!(py_err.code, RpcErrorCode::AlreadyExists);
    assert_eq!(
        py_err.get_detail(&Serializer::string()).as_deref(),
        Some("detail:py-to-rs")
    );

    let mut r_call = rs_h2.invoke_remote(&range, 4);
    let mut r_vals = Vec::new();
    while let Some(v) = r_call.next().await {
        r_vals.push(v.unwrap());
    }
    assert_eq!(r_vals, vec![1, 2, 3, 4]);

    assert_eq!(
        rs_h2.invoke_remote(&sum, vec![14, 14, 14]).await.unwrap(),
        42
    );

    let mut u_call = rs_h2.invoke_remote(&upper, vec!["rust".to_owned(), "python".to_owned()]);
    let mut u_vals = Vec::new();
    while let Some(s) = u_call.next().await {
        u_vals.push(s.unwrap());
    }
    assert_eq!(u_vals, vec!["RUST".to_owned(), "PYTHON".to_owned()]);

    rs_h2.close().await;
    drop(py_child.stdin.take());
    assert!(py_child.wait().unwrap().success());
}
