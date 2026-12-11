package skirrpc

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	skir "github.com/gepheum/skir-go-client"
)

func findTypeScriptPaths(t *testing.T) (skirClientPath, skirRpcPath string) {
	t.Helper()
	if _, err := exec.LookPath("node"); err != nil {
		t.Skip("node not found in PATH; skipping TypeScript interop test")
	}
	wd, err := os.Getwd()
	if err != nil {
		t.Fatalf("Getwd: %v", err)
	}
	clientPath := filepath.Join(wd, "..", "typescript", "dist", "esm", "skir-client.js")
	rpcPath := filepath.Join(wd, "..", "typescript-rpc", "dist", "esm", "index.js")
	if _, err := os.Stat(clientPath); err != nil {
		t.Skipf("built typescript skir-client not found at %s; skipping interop test", clientPath)
	}
	if _, err := os.Stat(rpcPath); err != nil {
		t.Skipf("built typescript skir-rpc not found at %s; skipping interop test", rpcPath)
	}
	return clientPath, rpcPath
}

func TestInterop_GoClientsAgainstTypeScriptServer(t *testing.T) {
	tsClientPath, tsRpcPath := findTypeScriptPaths(t)

	script := fmt.Sprintf(`
import { primitiveSerializer, RpcError } from %q;
import { RpcServer } from %q;

const strSer = primitiveSerializer("string");
const intSer = primitiveSerializer("int32");

const Echo = { name: "Echo", number: 101, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: false };
const Count = { name: "Count", number: 102, requestSerializer: intSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: true };
const Join = { name: "Join", number: 103, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: true, responseStream: false };
const Chat = { name: "Chat", number: 104, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: true, responseStream: true };
const FailDetail = { name: "FailDetail", number: 105, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: false };
const MidFail = { name: "MidFail", number: 106, requestSerializer: intSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: true };

const server = new RpcServer({
  basePath: "/interop",
  responseCompression: "gzip",
  minCompressionBytes: 32,
  errorLogger: () => {},
});

server.addMethod(Echo, async (req, ctx) => {
  ctx.responseHeaders.set("x-from-ts", "yes");
  const reqId = ctx.requestHeaders.get("x-req-id");
  if (reqId) ctx.responseHeaders.set("x-echo-req-id", reqId);
  ctx.responseTrailers.set("x-ts-trailer", "done:" + req.slice(0, 10));
  return "ts-echo:" + req;
});

server.addMethod(Count, async function* (n, ctx) {
  ctx.responseHeaders.set("x-stream", "ts");
  ctx.flushResponseHeaders();
  for (let i = 0; i < n; i++) {
    if (ctx.signal.aborted) return;
    yield "ts-item-" + i;
  }
  ctx.responseTrailers.set("x-count", String(n));
});

server.addMethod(Join, async (reqs, ctx) => {
  const items = [];
  for await (const r of reqs) items.push(r);
  ctx.responseTrailers.set("x-joined", String(items.length));
  return items.join("|");
});

server.addMethod(Chat, async function* (reqs, ctx) {
  ctx.flushResponseHeaders();
  for await (const msg of reqs) {
    yield "ts-reply:" + msg;
  }
  ctx.responseTrailers.set("x-chat", "eof");
});

server.addMethod(FailDetail, async (req) => {
  throw new RpcError("resource_exhausted", "ts quota: " + req, {
    detail: "ts-detail:" + req,
    headers: { "x-retry-after": "250" },
  });
});

server.addMethod(MidFail, async function* (n) {
  for (let i = 0; i < n; i++) yield "ts-ok-" + i;
  throw new RpcError("aborted", "ts mid-stream abort", { detail: "ts-abort-detail" });
});

const addr = await server.listen({ host: "127.0.0.1", port: 0 });
console.log("READY " + addr.url);

process.stdin.resume();
process.stdin.on("end", async () => {
  await server.shutdown({ gracePeriodMs: 1000 });
  process.exit(0);
});
`, tsClientPath, tsRpcPath)

	cmd := exec.Command("node", "--input-type=module", "-e", script)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatalf("StdinPipe: %v", err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatalf("StdoutPipe: %v", err)
	}
	var stderrBuf strings.Builder
	cmd.Stderr = &stderrBuf

	if err := cmd.Start(); err != nil {
		t.Fatalf("start node TS server: %v", err)
	}
	t.Cleanup(func() {
		_ = stdin.Close()
		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			_ = cmd.Process.Kill()
		}
	})

	reader := bufio.NewReader(stdout)
	line, err := reader.ReadString('\n')
	if err != nil {
		t.Fatalf("failed reading TS server READY line: %v (stderr: %s)", err, stderrBuf.String())
	}
	line = strings.TrimSpace(line)
	if !strings.HasPrefix(line, "READY ") {
		t.Fatalf("unexpected TS server output: %q (stderr: %s)", line, stderrBuf.String())
	}
	tsURL := strings.TrimPrefix(line, "READY ")

	ctx := context.Background()

	// 1. Go StreamingRpcClient -> TypeScript RpcServer
	client, err := NewStreamingRpcClient(tsURL, StreamingRpcClientOptions{
		RequestCompression:  "gzip",
		MinCompressionBytes: 32,
	})
	if err != nil {
		t.Fatalf("NewStreamingRpcClient: %v", err)
	}
	defer client.Close()

	// Unary + gzip + headers + trailers
	bigReq := strings.Repeat("go-to-ts-", 16)
	var hdrs, trls skir.Headers
	res, err := InvokeRemote(ctx, client, mUnary, bigReq, CallOptions{
		Headers:    skir.HeadersFromMap(map[string]string{"x-req-id": "interop-1"}),
		OnHeaders:  func(h skir.Headers) { hdrs = h },
		OnTrailers: func(tr skir.Headers) { trls = tr },
	})
	if err != nil || res != "ts-echo:"+bigReq {
		t.Fatalf("Go->TS unary failed: (%q, %v)", res, err)
	}
	if hdrs.Get("x-from-ts") != "yes" || hdrs.Get("x-echo-req-id") != "interop-1" {
		t.Errorf("Go->TS headers mismatch: %v", hdrs.ToMultiMap())
	}
	if trls.Get("x-ts-trailer") != "done:"+bigReq[:10] {
		t.Errorf("Go->TS trailer mismatch: %q", trls.Get("x-ts-trailer"))
	}

	// Response streaming
	sStream, err := InvokeServerStream(ctx, client, mServerStr, 3)
	if err != nil {
		t.Fatalf("Go->TS server stream: %v", err)
	}
	items, err := sStream.Collect()
	if err != nil || !reflect.DeepEqual(items, []string{"ts-item-0", "ts-item-1", "ts-item-2"}) {
		t.Fatalf("Go->TS server stream items=%v err=%v", items, err)
	}
	if sStream.Trailers().Get("x-count") != "3" {
		t.Errorf("Go->TS server stream trailer x-count=%q", sStream.Trailers().Get("x-count"))
	}

	// Request streaming
	joined, err := InvokeClientStream(ctx, client, mClientStr, []string{"a", "b", "c"})
	if err != nil || joined != "a|b|c" {
		t.Fatalf("Go->TS client stream: (%q, %v)", joined, err)
	}

	// Bidi streaming
	bidi, err := OpenBidiStream(ctx, client, mBidiStr)
	if err != nil {
		t.Fatalf("Go->TS bidi: %v", err)
	}
	for _, m := range []string{"hello", "world"} {
		if err := bidi.Write(m); err != nil {
			t.Fatalf("Go->TS bidi write: %v", err)
		}
		reply, err := bidi.Recv()
		if err != nil || reply != "ts-reply:"+m {
			t.Fatalf("Go->TS bidi recv: (%q, %v)", reply, err)
		}
	}
	_ = bidi.End()
	if _, err := bidi.Recv(); err != io.EOF {
		t.Errorf("Go->TS bidi expected EOF, got %v", err)
	}
	if bidi.Trailers().Get("x-chat") != "eof" {
		t.Errorf("Go->TS bidi trailer = %q", bidi.Trailers().Get("x-chat"))
	}

	// Structured RpcError detail
	_, err = InvokeRemote(ctx, client, mFailDetail, "alice")
	var rpcErr *skir.RpcError
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeResourceExhausted {
		t.Fatalf("Go->TS FailDetail expected RESOURCE_EXHAUSTED, got %v", err)
	}
	if rpcErr.Headers.Get("x-retry-after") != "250" {
		t.Errorf("Go->TS error header = %q", rpcErr.Headers.Get("x-retry-after"))
	}
	if rpcErr.Detail != "ts-detail:alice" {
		t.Errorf("Go->TS detail = %q, want %q", rpcErr.Detail, "ts-detail:alice")
	}

	// Mid-stream 0x02 error
	midStream, err := InvokeServerStream(ctx, client, mMidFail, 2)
	if err != nil {
		t.Fatalf("Go->TS MidFail: %v", err)
	}
	var gotMid []string
	var midErr error
	for v, e := range midStream.All() {
		if e != nil {
			midErr = e
			break
		}
		gotMid = append(gotMid, v)
	}
	if !reflect.DeepEqual(gotMid, []string{"ts-ok-0", "ts-ok-1"}) {
		t.Errorf("Go->TS mid items = %v", gotMid)
	}
	if !errors.As(midErr, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeAborted {
		t.Fatalf("Go->TS expected ABORTED mid-stream error, got %v", midErr)
	}
	if rpcErr.Detail != "ts-abort-detail" {
		t.Errorf("Go->TS mid-stream detail = %q, want %q", rpcErr.Detail, "ts-abort-detail")
	}

	// Health check
	st, err := client.CheckHealth(ctx, "")
	if err != nil || st != ServingStatusServing {
		t.Fatalf("Go->TS CheckHealth = (%q, %v)", st, err)
	}

	// 2. Go SimpleRpcClient -> TypeScript RpcServer
	simpleClient, err := skir.NewSimpleRpcClient(tsURL)
	if err != nil {
		t.Fatalf("NewSimpleRpcClient: %v", err)
	}
	defer simpleClient.Close()
	simpleRes, err := skir.InvokeSimple(ctx, simpleClient, mUnary, "simple-go-to-ts")
	if err != nil || simpleRes != "ts-echo:simple-go-to-ts" {
		t.Fatalf("Go SimpleRpcClient -> TS RpcServer: (%q, %v)", simpleRes, err)
	}
	_, err = skir.InvokeSimple(ctx, simpleClient, mFailDetail, "café % bob")
	var simpleErr *skir.RpcError
	if !errors.As(err, &simpleErr) || simpleErr.Code != skir.RpcErrorCodeResourceExhausted {
		t.Fatalf("Go SimpleRpcClient -> TS FailDetail: %v", err)
	}
	if simpleErr.Detail != "ts-detail:café % bob" {
		t.Errorf("Go SimpleRpcClient -> TS detail = %q, want %q", simpleErr.Detail, "ts-detail:café % bob")
	}
}

func TestInterop_TypeScriptClientsAgainstGoServer(t *testing.T) {
	tsClientPath, tsRpcPath := findTypeScriptPaths(t)

	_, addr := startFullTestServer(t, RpcServerOptions[struct{}]{
		BasePath:            "/go-interop",
		ResponseCompression: "gzip",
		MinCompressionBytes: 32,
		EnableCors:          true,
	})

	script := fmt.Sprintf(`
import assert from "node:assert/strict";
import { primitiveSerializer, RpcError, SimpleRpcClient } from %q;
import { StreamingRpcClient, WebStreamingRpcClient } from %q;

const strSer = primitiveSerializer("string");
const intSer = primitiveSerializer("int32");

const Echo = { name: "Echo", number: 101, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: false };
const Count = { name: "Count", number: 102, requestSerializer: intSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: true };
const Join = { name: "Join", number: 103, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: true, responseStream: false };
const Chat = { name: "Chat", number: 104, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: true, responseStream: true };
const FailDetail = { name: "FailDetail", number: 105, requestSerializer: strSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: false };
const MidFail = { name: "MidFail", number: 106, requestSerializer: intSer, responseSerializer: strSer, doc: "", requestStream: false, responseStream: true };

const url = %q;

// 1. StreamingRpcClient (HTTP/2 h2c) -> Go RpcServer
const client = new StreamingRpcClient(url, {
  requestCompression: "gzip",
  minCompressionBytes: 32,
});

try {
  // Unary + gzip + headers + trailers
  const bigMsg = "ts-to-go-".repeat(16);
  let seenHdrs, seenTrls;
  const unaryRes = await client.invokeRemote(Echo, bigMsg, {
    headers: { "x-req-id": "ts-id-1" },
    onHeaders: (h) => { seenHdrs = h; },
    onTrailers: (tr) => { seenTrls = tr; },
  });
  assert.equal(unaryRes, "echo:" + bigMsg);
  assert.equal(seenHdrs.get("x-server-hdr"), "from-server");
  assert.equal(seenHdrs.get("x-echo-req-id"), "ts-id-1");
  assert.equal(seenTrls.get("x-server-trl"), "done-" + bigMsg);

  // Response streaming
  const stream = client.invokeRemote(Count, 3);
  const items = [];
  for await (const it of stream) items.push(it);
  assert.deepEqual(items, ["item-0", "item-1", "item-2"]);

  // Request streaming
  const joined = await client.invokeRemote(Join, ["x", "y", "z"]);
  assert.equal(joined, "x,y,z");

  // Bidi streaming
  const duplex = client.openStream(Chat);
  await duplex.write("m1");
  await duplex.write("m2");
  duplex.end();
  const replies = [];
  for await (const r of duplex) replies.push(r);
  assert.deepEqual(replies, ["reply:m1", "reply:m2"]);

  // Structured RpcError detail
  await assert.rejects(
    () => client.invokeRemote(FailDetail, "bob"),
    (err) => {
      assert.ok(err instanceof RpcError);
      assert.equal(err.code, "resource_exhausted");
      assert.equal(err.headers.get("x-retry-after"), "500");
      assert.equal(err.detail, "detail:bob");
      return true;
    },
  );

  // Mid-stream 0x02 error
  const midItems = [];
  await assert.rejects(async () => {
    for await (const v of client.invokeRemote(MidFail, 2)) {
      midItems.push(v);
    }
  }, (err) => {
    assert.ok(err instanceof RpcError);
    assert.equal(err.code, "aborted");
    assert.equal(err.detail, "abort-detail");
    return true;
  });
  assert.deepEqual(midItems, ["ok-0", "ok-1"]);

  // Health check
  assert.equal(await client.checkHealth(""), "SERVING");
} finally {
  await client.close();
}

// 2. WebStreamingRpcClient (HTTP/1.1 chunked application/skir) -> Go RpcServer
const webClient = new WebStreamingRpcClient(url, {
  requestCompression: "gzip",
  minCompressionBytes: 32,
});
assert.equal(await webClient.invokeRemote(Echo, "web-hi"), "echo:web-hi");
const webItems = [];
for await (const v of webClient.invokeRemote(Count, 3)) webItems.push(v);
assert.deepEqual(webItems, ["item-0", "item-1", "item-2"]);
await webClient.close();

// 3. SimpleRpcClient (POST and GET) -> Go RpcServer
const simpleClient = new SimpleRpcClient(url);
assert.equal(await simpleClient.invokeRemote(Echo, "simple-post"), "echo:simple-post");
assert.equal(await simpleClient.invokeRemote(Echo, "simple-get", { httpMethod: "GET" }), "echo:simple-get");
await assert.rejects(
  () => simpleClient.invokeRemote(FailDetail, "café %% ts"),
  (err) => err instanceof RpcError && err.code === "resource_exhausted" && err.detail === "detail:café %% ts",
);
await simpleClient.close();

console.log("ALL_TS_TO_GO_INTEROP_OK");
`, tsClientPath, tsRpcPath, addr.URL)

	cmd := exec.Command("node", "--input-type=module", "-e", script)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("TS->Go interop failed: %v\nOutput:\n%s", err, string(out))
	}
	if !strings.Contains(string(out), "ALL_TS_TO_GO_INTEROP_OK") {
		t.Fatalf("unexpected output: %s", string(out))
	}
}
