package skirrpc

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	skir "github.com/gepheum/skir-go-client"
)

var (
	mUnary      = skir.NewMethod("Echo", 101, skir.StringSerializer(), skir.StringSerializer(), "Unary echo")
	mServerStr  = skir.NewResponseStreamingMethod("Count", 102, skir.Int32Serializer(), skir.StringSerializer(), "Server streaming count")
	mClientStr  = skir.NewRequestStreamingMethod("Join", 103, skir.StringSerializer(), skir.StringSerializer(), "Client streaming join")
	mBidiStr    = skir.NewBidiStreamingMethod("Chat", 104, skir.StringSerializer(), skir.StringSerializer(), "Bidi echo chat")
	mFailDetail = skir.NewMethod("FailDetail", 105, skir.StringSerializer(), skir.StringSerializer(), "Returns RpcError with detail")
	mMidFail    = skir.NewResponseStreamingMethod("MidFail", 106, skir.Int32Serializer(), skir.StringSerializer(), "Fails mid-stream")
	mSlow       = skir.NewMethod("Slow", 107, skir.Int32Serializer(), skir.StringSerializer(), "Sleeps N ms")
	mPushWriter = skir.NewResponseStreamingMethod("PushWriter", 108, skir.Int32Serializer(), skir.StringSerializer(), "Uses UsingStreamWriter")
)

func startFullTestServer(t *testing.T, opts RpcServerOptions[struct{}]) (*RpcServer[struct{}], *ServerAddress) {
	t.Helper()
	if opts.ErrorLogger == nil {
		opts.ErrorLogger = func(ServerErrorInfo[struct{}]) {}
	}
	srv := NewRpcServer(opts)

	_ = AddMethod(srv, mUnary, func(req string, ctx *ServerCallContext[struct{}]) (string, error) {
		ctx.ResponseHeaders.Set("x-server-hdr", "from-server")
		ctx.ResponseTrailers.Set("x-server-trl", "done-"+req)
		if reqHdr := ctx.RequestHeaders.Get("x-req-id"); reqHdr != "" {
			ctx.ResponseHeaders.Set("x-echo-req-id", reqHdr)
		}
		return "echo:" + req, nil
	})

	_ = AddResponseStreamingMethod(srv, mServerStr, func(n int32, stream *ServerStreamWriter[string], ctx *ServerCallContext[struct{}]) error {
		ctx.ResponseHeaders.Set("x-stream-start", "yes")
		ctx.FlushResponseHeaders()
		for i := int32(0); i < n; i++ {
			if ctx.Context().Err() != nil {
				return ctx.Context().Err()
			}
			if err := stream.Write(fmt.Sprintf("item-%d", i)); err != nil {
				return err
			}
		}
		ctx.ResponseTrailers.Set("x-total", strconv.Itoa(int(n)))
		return nil
	})

	_ = AddResponseStreamingMethod(srv, mPushWriter, UsingStreamWriter(func(n int32, writer *ServerStreamWriter[string], ctx *ServerCallContext[struct{}]) error {
		for i := int32(0); i < n; i++ {
			if err := writer.Write(fmt.Sprintf("pushed-%d", i)); err != nil {
				return err
			}
		}
		return nil
	}))

	_ = AddRequestStreamingMethod(srv, mClientStr, func(reqs *StreamReader[string], ctx *ServerCallContext[struct{}]) (string, error) {
		var parts []string
		for msg, err := range reqs.All() {
			if err != nil {
				return "", err
			}
			parts = append(parts, msg)
		}
		ctx.ResponseTrailers.Set("x-count", strconv.Itoa(len(parts)))
		return strings.Join(parts, ","), nil
	})

	_ = AddBidiStreamingMethod(srv, mBidiStr, func(reqs *StreamReader[string], stream *ServerStreamWriter[string], ctx *ServerCallContext[struct{}]) error {
		ctx.ResponseHeaders.Set("x-bidi", "ok")
		ctx.FlushResponseHeaders()
		for {
			msg, err := reqs.Recv()
			if err == io.EOF {
				ctx.ResponseTrailers.Set("x-bidi-end", "clean")
				return nil
			}
			if err != nil {
				return err
			}
			if err := stream.Write("reply:" + msg); err != nil {
				return err
			}
		}
	})

	_ = AddMethod(srv, mFailDetail, func(req string, ctx *ServerCallContext[struct{}]) (string, error) {
		rpcErr := skir.NewRpcError(skir.RpcErrorCodeResourceExhausted, "quota exceeded: "+req).
			WithDetail("detail:" + req).
			WithHeaders(skir.HeadersFromMap(map[string]string{"x-retry-after": "500"}))
		return "", rpcErr
	})

	_ = AddResponseStreamingMethod(srv, mMidFail, func(n int32, stream *ServerStreamWriter[string], ctx *ServerCallContext[struct{}]) error {
		for i := int32(0); i < n; i++ {
			if err := stream.Write(fmt.Sprintf("ok-%d", i)); err != nil {
				return err
			}
		}
		return skir.NewRpcError(skir.RpcErrorCodeAborted, "mid-stream abort").
			WithDetail("abort-detail")
	})

	_ = AddMethod(srv, mSlow, func(ms int32, ctx *ServerCallContext[struct{}]) (string, error) {
		timer := time.NewTimer(time.Duration(ms) * time.Millisecond)
		defer timer.Stop()
		select {
		case <-ctx.Context().Done():
			return "", ctx.Context().Err()
		case <-timer.C:
			return "finished", nil
		}
	})

	addr, err := srv.Listen()
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	})
	return srv, addr
}

func TestE2E_AllFourModes_HeadersTrailersCompressionErrors(t *testing.T) {
	_, addr := startFullTestServer(t, RpcServerOptions[struct{}]{
		BasePath:            "/api",
		ResponseCompression: "gzip",
		MinCompressionBytes: 32,
		EnableCors:          true,
	})

	client, err := NewStreamingRpcClient(addr.URL, StreamingRpcClientOptions{
		DefaultHeaders:      skir.HeadersFromMap(map[string]string{"x-req-id": "default-id"}),
		RequestCompression:  "gzip",
		MinCompressionBytes: 32,
	})
	if err != nil {
		t.Fatalf("NewStreamingRpcClient: %v", err)
	}
	defer client.Close()

	ctx := context.Background()

	// 1. Unary + Headers + Trailers + large compressible payload
	largeMsg := strings.Repeat("hello-go-skirrpc-", 20)
	var gotHdrs, gotTrls skir.Headers
	res, err := InvokeRemote(ctx, client, mUnary, largeMsg, CallOptions{
		Headers:    skir.HeadersFromMap(map[string]string{"x-req-id": "call-42"}),
		OnHeaders:  func(h skir.Headers) { gotHdrs = h },
		OnTrailers: func(tr skir.Headers) { gotTrls = tr },
	})
	if err != nil {
		t.Fatalf("Unary failed: %v", err)
	}
	if res != "echo:"+largeMsg {
		t.Fatalf("Unary mismatch")
	}
	if gotHdrs.Get("x-server-hdr") != "from-server" || gotHdrs.Get("x-echo-req-id") != "call-42" {
		t.Errorf("unexpected headers: %v", gotHdrs.ToMultiMap())
	}
	if gotTrls.Get("x-server-trl") != "done-"+largeMsg {
		t.Errorf("unexpected trailers: %v", gotTrls.ToMultiMap())
	}

	// 2. Response streaming + UsingStreamWriter
	stream, err := InvokeServerStream(ctx, client, mServerStr, 4)
	if err != nil {
		t.Fatalf("InvokeServerStream: %v", err)
	}
	items, err := stream.Collect()
	if err != nil {
		t.Fatalf("Collect: %v", err)
	}
	if !reflect.DeepEqual(items, []string{"item-0", "item-1", "item-2", "item-3"}) {
		t.Errorf("items = %v", items)
	}
	if stream.Trailers().Get("x-total") != "4" {
		t.Errorf("stream trailer x-total = %q", stream.Trailers().Get("x-total"))
	}

	pwStream, err := InvokeServerStream(ctx, client, mPushWriter, 3)
	if err != nil {
		t.Fatalf("PushWriter: %v", err)
	}
	pwItems, err := pwStream.Collect()
	if err != nil || !reflect.DeepEqual(pwItems, []string{"pushed-0", "pushed-1", "pushed-2"}) {
		t.Fatalf("PushWriter items=%v err=%v", pwItems, err)
	}

	// 3. Request streaming (both InvokeClientStream and OpenClientStream)
	joined, err := InvokeClientStream(ctx, client, mClientStr, []string{"alpha", "beta", "gamma"})
	if err != nil || joined != "alpha,beta,gamma" {
		t.Fatalf("InvokeClientStream: got (%q, %v)", joined, err)
	}

	writable, err := OpenClientStream(ctx, client, mClientStr)
	if err != nil {
		t.Fatalf("OpenClientStream: %v", err)
	}
	_ = writable.Write("one")
	_ = writable.Write("two")
	joined2, err := writable.CloseAndRecv()
	if err != nil || joined2 != "one,two" {
		t.Fatalf("OpenClientStream: got (%q, %v)", joined2, err)
	}
	if writable.Trailers().Get("x-count") != "2" {
		t.Errorf("client-stream trailer x-count = %q", writable.Trailers().Get("x-count"))
	}

	// 4. Full-duplex bidirectional streaming
	bidi, err := OpenBidiStream(ctx, client, mBidiStr)
	if err != nil {
		t.Fatalf("OpenBidiStream: %v", err)
	}
	for _, msg := range []string{"ping1", "ping2", "ping3"} {
		if err := bidi.Write(msg); err != nil {
			t.Fatalf("bidi Write: %v", err)
		}
		reply, err := bidi.Recv()
		if err != nil {
			t.Fatalf("bidi Recv: %v", err)
		}
		if reply != "reply:"+msg {
			t.Errorf("bidi reply = %q, want reply:%s", reply, msg)
		}
	}
	_ = bidi.End()
	if _, err := bidi.Recv(); err != io.EOF {
		t.Errorf("expected io.EOF after bidi End, got %v", err)
	}
	if bidi.Trailers().Get("x-bidi-end") != "clean" {
		t.Errorf("bidi trailer = %q", bidi.Trailers().Get("x-bidi-end"))
	}

	// 5. Structured RpcError detail (unary)
	_, err = InvokeRemote(ctx, client, mFailDetail, "u99")
	var rpcErr *skir.RpcError
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeResourceExhausted {
		t.Fatalf("expected RESOURCE_EXHAUSTED, got %v", err)
	}
	if rpcErr.Headers.Get("x-retry-after") != "500" {
		t.Errorf("error header x-retry-after = %q", rpcErr.Headers.Get("x-retry-after"))
	}
	if rpcErr.Detail != "detail:u99" {
		t.Errorf("detail = %q, want %q", rpcErr.Detail, "detail:u99")
	}

	// 6. Mid-stream 0x02 error
	midStream, err := InvokeServerStream(ctx, client, mMidFail, 2)
	if err != nil {
		t.Fatalf("MidFail start: %v", err)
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
	if !reflect.DeepEqual(gotMid, []string{"ok-0", "ok-1"}) {
		t.Errorf("gotMid = %v", gotMid)
	}
	if !errors.As(midErr, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeAborted {
		t.Fatalf("expected ABORTED mid-stream error, got %v", midErr)
	}
	if rpcErr.Detail != "abort-detail" {
		t.Errorf("mid-stream detail = %q, want %q", rpcErr.Detail, "abort-detail")
	}
}

func TestE2E_DeflateCompression(t *testing.T) {
	_, addr := startFullTestServer(t, RpcServerOptions[struct{}]{
		ResponseCompression: "deflate",
		MinCompressionBytes: 16,
	})
	client, err := NewStreamingRpcClient(addr.URL, StreamingRpcClientOptions{
		RequestCompression:  "deflate",
		MinCompressionBytes: 16,
	})
	if err != nil {
		t.Fatalf("NewStreamingRpcClient: %v", err)
	}
	defer client.Close()

	msg := strings.Repeat("deflate-test-", 20)
	res, err := InvokeRemote(context.Background(), client, mUnary, msg)
	if err != nil || res != "echo:"+msg {
		t.Fatalf("deflate unary failed: (%q, %v)", res, err)
	}
}

func TestE2E_DeadlinesCancellationAndParentContext(t *testing.T) {
	// Downstream server
	_, downstreamAddr := startFullTestServer(t, RpcServerOptions[struct{}]{})
	downstreamClient, err := NewStreamingRpcClient(downstreamAddr.URL)
	if err != nil {
		t.Fatalf("downstream client: %v", err)
	}
	defer downstreamClient.Close()

	// Gateway server forwarding with ParentContext
	mProxySlow := skir.NewMethod("ProxySlow", 201, skir.Int32Serializer(), skir.StringSerializer(), "")
	gateway := NewRpcServer(RpcServerOptions[struct{}]{
		ErrorLogger: func(ServerErrorInfo[struct{}]) {},
	})
	_ = AddMethod(gateway, mProxySlow, func(ms int32, ctx *ServerCallContext[struct{}]) (string, error) {
		return InvokeRemote(ctx.Context(), downstreamClient, mSlow, ms, CallOptions{
			ParentContext: ctx,
		})
	})
	gwAddr, err := gateway.Listen()
	if err != nil {
		t.Fatalf("gateway Listen: %v", err)
	}
	defer gateway.Shutdown(context.Background())

	gwClient, err := NewStreamingRpcClient(gwAddr.URL)
	if err != nil {
		t.Fatalf("gateway client: %v", err)
	}
	defer gwClient.Close()

	// 1. Cascading deadline exceeded across 2 hops
	_, err = InvokeRemote(context.Background(), gwClient, mProxySlow, 2000, CallOptions{
		Timeout: 80 * time.Millisecond,
	})
	var rpcErr *skir.RpcError
	if !errors.As(err, &rpcErr) || rpcErr.Code != skir.RpcErrorCodeDeadlineExceeded {
		t.Fatalf("expected DEADLINE_EXCEEDED via ParentContext, got %v", err)
	}

	// 2. Client breaking out of infinite response stream cancels server ctx immediately
	cancelledOnServer := make(chan struct{})
	mInf := skir.NewResponseStreamingMethod("Inf", 202, skir.StringSerializer(), skir.Int32Serializer(), "")
	_ = AddResponseStreamingMethod(gateway, mInf, func(_ string, stream *ServerStreamWriter[int32], ctx *ServerCallContext[struct{}]) error {
		defer close(cancelledOnServer)
		for i := int32(0); ; i++ {
			if err := stream.Write(i); err != nil {
				return err
			}
			select {
			case <-ctx.Context().Done():
				return nil
			case <-time.After(10 * time.Millisecond):
			}
		}
	})

	stream, err := InvokeServerStream(context.Background(), gwClient, mInf, "")
	if err != nil {
		t.Fatalf("Inf stream: %v", err)
	}
	count := 0
	for _, err := range stream.All() {
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		count++
		if count == 2 {
			break // Should trigger RST_STREAM(CANCEL)
		}
	}
	select {
	case <-cancelledOnServer:
	case <-time.After(2 * time.Second):
		t.Fatalf("server stream handler was not cancelled after client break")
	}
}

func TestE2E_InterceptorsAndRetries(t *testing.T) {
	var attempts atomic.Int32
	srv := NewRpcServer(RpcServerOptions[struct{}]{
		ErrorLogger: func(ServerErrorInfo[struct{}]) {},
	})
	srv.Use(func(call *ServerInterceptCall[struct{}], w *ServerStreamWriter[any], next func(*StreamReader[any], *ServerStreamWriter[any]) error) error {
		call.Context.ResponseHeaders.Set("x-srv-ic", call.Context.RequestHeaders.Get("x-cli-ic"))
		return next(call.Requests, w)
	})
	_ = AddMethod(srv, mUnary, func(req string, ctx *ServerCallContext[struct{}]) (string, error) {
		n := attempts.Add(1)
		if n < 3 {
			return "", skir.NewRpcError(skir.RpcErrorCodeUnavailable, "transient")
		}
		return "ok-" + req, nil
	})
	addr, err := srv.Listen()
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	defer srv.Shutdown(context.Background())

	client, err := NewStreamingRpcClient(addr.URL, StreamingRpcClientOptions{
		RetryPolicy: &RetryPolicy{
			MaxAttempts:    3,
			InitialBackoff: 10 * time.Millisecond,
			MaxBackoff:     50 * time.Millisecond,
		},
	})
	if err != nil {
		t.Fatalf("client: %v", err)
	}
	defer client.Close()
	client.Use(func(call *ClientInterceptCall, next func(*ClientInterceptCall) error) error {
		call.WithHeader("x-cli-ic", "injected")
		return next(call)
	})

	var hdrs skir.Headers
	res, err := InvokeRemote(context.Background(), client, mUnary, "retry", CallOptions{
		OnHeaders: func(h skir.Headers) { hdrs = h },
	})
	if err != nil {
		t.Fatalf("InvokeRemote with retry failed: %v", err)
	}
	if res != "ok-retry" || attempts.Load() != 3 {
		t.Errorf("res=%q attempts=%d, want (ok-retry, 3)", res, attempts.Load())
	}
	if hdrs.Get("x-srv-ic") != "injected" {
		t.Errorf("interceptor header = %q, want injected", hdrs.Get("x-srv-ic"))
	}
}

func TestE2E_DnsLoadBalancingAndWaitForReady(t *testing.T) {
	// Start two servers on the same host (127.0.0.1) with different ports via static LB,
	// plus test dns:/// custom resolver.
	var hits1, hits2 atomic.Int32
	s1 := NewRpcServer()
	_ = AddMethod(s1, mUnary, func(req string, _ *ServerCallContext[struct{}]) (string, error) {
		hits1.Add(1)
		return "s1:" + req, nil
	})
	a1, _ := s1.Listen()
	defer s1.Shutdown(context.Background())

	s2 := NewRpcServer()
	_ = AddMethod(s2, mUnary, func(req string, _ *ServerCallContext[struct{}]) (string, error) {
		hits2.Add(1)
		return "s2:" + req, nil
	})
	a2, _ := s2.Listen()
	defer s2.Shutdown(context.Background())

	// Round-robin static pool
	rrClient, err := NewStreamingRpcClientWithEndpoints([]string{a1.URL, a2.URL}, StreamingRpcClientOptions{
		LoadBalancingPolicy: LoadBalancingPolicyRoundRobin,
	})
	if err != nil {
		t.Fatalf("rrClient: %v", err)
	}
	defer rrClient.Close()
	for i := 0; i < 4; i++ {
		if _, err := InvokeRemote(context.Background(), rrClient, mUnary, "x"); err != nil {
			t.Fatalf("rr call %d: %v", i, err)
		}
	}
	if hits1.Load() != 2 || hits2.Load() != 2 {
		t.Errorf("round_robin hits = (%d, %d), want (2, 2)", hits1.Load(), hits2.Load())
	}

	// Custom DNS resolver with dns:///
	dnsClient, err := NewStreamingRpcClient(fmt.Sprintf("dns:///my-service.local:%d", a1.Port), StreamingRpcClientOptions{
		DnsResolver: func(ctx context.Context, host string) ([]string, error) {
			if host != "my-service.local" {
				return nil, fmt.Errorf("unexpected host %q", host)
			}
			return []string{"127.0.0.1"}, nil
		},
	})
	if err != nil {
		t.Fatalf("dnsClient: %v", err)
	}
	defer dnsClient.Close()
	if err := dnsClient.Connect(context.Background()); err != nil {
		t.Fatalf("dnsClient.Connect: %v", err)
	}
	res, err := InvokeRemote(context.Background(), dnsClient, mUnary, "dns")
	if err != nil || res != "s1:dns" {
		t.Fatalf("dns call: (%q, %v)", res, err)
	}

	// WaitForReady: reserve a port, close it, start call with WaitForReady, then start server on that port!
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("reserve port: %v", err)
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()

	wfrClient, err := NewStreamingRpcClient(fmt.Sprintf("http://127.0.0.1:%d", port), StreamingRpcClientOptions{
		WaitForReady: true,
	})
	if err != nil {
		t.Fatalf("wfrClient: %v", err)
	}
	defer wfrClient.Close()

	delayedSrv := NewRpcServer()
	_ = AddMethod(delayedSrv, mUnary, func(req string, _ *ServerCallContext[struct{}]) (string, error) {
		return "ready:" + req, nil
	})
	go func() {
		time.Sleep(120 * time.Millisecond)
		_, _ = delayedSrv.Listen(ListenOptions{Host: "127.0.0.1", Port: port})
	}()
	defer delayedSrv.Shutdown(context.Background())

	wfrRes, err := InvokeRemote(context.Background(), wfrClient, mUnary, "go", CallOptions{
		Timeout: 3 * time.Second,
	})
	if err != nil || wfrRes != "ready:go" {
		t.Fatalf("WaitForReady failed: (%q, %v)", wfrRes, err)
	}
}

func TestE2E_Health_Reflection_Studio_Cors_SimpleClient(t *testing.T) {
	srv, addr := startFullTestServer(t, RpcServerOptions[struct{}]{
		BasePath:   "/svc",
		EnableCors: true,
	})
	srv.SetHealthStatus("orders", ServingStatusServing)

	client, err := NewStreamingRpcClient(addr.URL)
	if err != nil {
		t.Fatalf("client: %v", err)
	}
	defer client.Close()

	// 1. CheckHealth
	st, err := client.CheckHealth(context.Background(), "")
	if err != nil || st != ServingStatusServing {
		t.Fatalf("CheckHealth('') = (%q, %v)", st, err)
	}
	st, err = client.CheckHealth(context.Background(), "orders")
	if err != nil || st != ServingStatusServing {
		t.Fatalf("CheckHealth('orders') = (%q, %v)", st, err)
	}
	if _, err := client.CheckHealth(context.Background(), "unknown"); err == nil {
		t.Fatalf("expected NOT_FOUND for unknown health service")
	}

	// 2. WatchHealth
	watch, err := client.WatchHealth(context.Background(), "orders")
	if err != nil {
		t.Fatalf("WatchHealth: %v", err)
	}
	first, err := watch.Recv()
	if err != nil || first != ServingStatusServing {
		t.Fatalf("WatchHealth #1 = (%q, %v)", first, err)
	}
	srv.SetHealthStatus("orders", ServingStatusNotServing)
	second, err := watch.Recv()
	if err != nil || second != ServingStatusNotServing {
		t.Fatalf("WatchHealth #2 = (%q, %v)", second, err)
	}
	watch.Cancel()

	// 3. HTTP /healthz
	resp, err := http.Get(addr.URL + "/healthz?service=orders")
	if err != nil {
		t.Fatalf("GET /healthz: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable || string(body) != "NOT_SERVING" {
		t.Errorf("/healthz = (%d, %q)", resp.StatusCode, string(body))
	}

	// 4. ?list reflection (must include requestStream/responseStream and exclude health -1/-2)
	resp, err = http.Get(addr.URL + "?list")
	if err != nil {
		t.Fatalf("GET ?list: %v", err)
	}
	listBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	var parsed struct {
		Methods []struct {
			Method         string `json:"method"`
			Number         int64  `json:"number"`
			RequestStream  bool   `json:"requestStream"`
			ResponseStream bool   `json:"responseStream"`
		} `json:"methods"`
	}
	if err := json.Unmarshal(listBytes, &parsed); err != nil {
		t.Fatalf("parse ?list: %v\n%s", err, string(listBytes))
	}
	for _, m := range parsed.Methods {
		if m.Number < 0 {
			t.Errorf("health method %q (%d) should be excluded from ?list", m.Method, m.Number)
		}
	}
	if len(parsed.Methods) < 4 {
		t.Errorf("expected >= 4 methods in ?list, got %d", len(parsed.Methods))
	}

	// 5. ?studio
	resp, err = http.Get(addr.URL + "?studio")
	if err != nil {
		t.Fatalf("GET ?studio: %v", err)
	}
	studioBytes, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !strings.Contains(string(studioBytes), "skir-studio-app") {
		t.Errorf("unexpected ?studio response: status=%d", resp.StatusCode)
	}

	// 6. OPTIONS CORS preflight
	optReq, _ := http.NewRequest(http.MethodOptions, addr.URL, nil)
	optReq.Header.Set("Origin", "https://studio.example.com")
	optResp, err := http.DefaultClient.Do(optReq)
	if err != nil {
		t.Fatalf("OPTIONS: %v", err)
	}
	optResp.Body.Close()
	if optResp.StatusCode != http.StatusNoContent || optResp.Header.Get("Access-Control-Allow-Origin") != "https://studio.example.com" {
		t.Errorf("unexpected CORS response: status=%d allow-origin=%q", optResp.StatusCode, optResp.Header.Get("Access-Control-Allow-Origin"))
	}

	// 7. SimpleRpcClient against RpcServer
	simpleClient, err := skir.NewSimpleRpcClient(addr.URL)
	if err != nil {
		t.Fatalf("NewSimpleRpcClient: %v", err)
	}
	defer simpleClient.Close()
	simpleRes, err := skir.InvokeSimple(context.Background(), simpleClient, mUnary, "simple-hi")
	if err != nil || simpleRes != "echo:simple-hi" {
		t.Fatalf("SimpleRpcClient against RpcServer: (%q, %v)", simpleRes, err)
	}
	_, err = skir.InvokeSimple(context.Background(), simpleClient, mFailDetail, "café % 100\nline2")
	var simpleRpcErr *skir.RpcError
	if !errors.As(err, &simpleRpcErr) || simpleRpcErr.Code != skir.RpcErrorCodeResourceExhausted {
		t.Fatalf("SimpleRpcClient FailDetail expected RESOURCE_EXHAUSTED, got %v", err)
	}
	if simpleRpcErr.Detail != "detail:café % 100\nline2" {
		t.Errorf("SimpleRpcClient detail = %q, want %q", simpleRpcErr.Detail, "detail:café % 100\nline2")
	}
}

func TestE2E_TLSAndMutualTLS(t *testing.T) {
	caCertPEM, caKey := generateSelfSignedCA(t)
	srvCertPEM, srvKeyPEM := generateSignedCert(t, caCertPEM, caKey, "localhost", true)
	cliCertPEM, cliKeyPEM := generateSignedCert(t, caCertPEM, caKey, "client-service", false)

	var seenCN string
	srv := NewRpcServerWithAuth(RpcServerOptions[string]{
		Tls: &TlsServerOptions{
			CertPEM:           srvCertPEM,
			KeyPEM:            srvKeyPEM,
			CAPEM:             caCertPEM,
			RequireClientCert: true,
		},
		AuthExtractor: func(ctx context.Context, headers skir.Headers, peerCert *x509.Certificate) (string, error) {
			if peerCert == nil {
				return "", skir.NewRpcError(skir.RpcErrorCodeUnauthenticated, "missing client cert")
			}
			return peerCert.Subject.CommonName, nil
		},
	})
	_ = AddMethod(srv, mUnary, func(req string, ctx *ServerCallContext[string]) (string, error) {
		seenCN = ctx.Auth
		return "mtls:" + ctx.Auth + ":" + req, nil
	})
	addr, err := srv.Listen()
	if err != nil {
		t.Fatalf("mTLS Listen: %v", err)
	}
	defer srv.Shutdown(context.Background())

	client, err := NewStreamingRpcClient(addr.URL, StreamingRpcClientOptions{
		Tls: &TlsClientOptions{
			CAPEM:      caCertPEM,
			CertPEM:    cliCertPEM,
			KeyPEM:     cliKeyPEM,
			ServerName: "localhost",
		},
	})
	if err != nil {
		t.Fatalf("mTLS client: %v", err)
	}
	defer client.Close()

	res, err := InvokeRemote(context.Background(), client, mUnary, "secret")
	if err != nil {
		t.Fatalf("mTLS InvokeRemote: %v", err)
	}
	if res != "mtls:client-service:secret" || seenCN != "client-service" {
		t.Errorf("mTLS result = %q, seenCN = %q", res, seenCN)
	}
}

func TestFramedBinaryWireFormatAndJsonCompat(t *testing.T) {
	srv := NewRpcServer()
	_ = AddMethod(srv, mUnary, func(req string, _ *ServerCallContext[struct{}]) (string, error) {
		return "echo:" + req, nil
	})
	addr, err := srv.Listen()
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	defer srv.Shutdown(context.Background())

	// 1. Send a framed request with UTF-8 JSON payload directly; server must accept it
	//    and respond with a Skir binary payload (prefixed with "skir").
	jsonFrame, err := EncodeMessageFrame([]byte(`"from-json"`), FrameEncodeOptions{})
	if err != nil {
		t.Fatalf("EncodeMessageFrame: %v", err)
	}
	httpReq, err := http.NewRequest(http.MethodPost, addr.URL+"/Echo:101", bytes.NewReader(jsonFrame))
	if err != nil {
		t.Fatalf("NewRequest: %v", err)
	}
	httpReq.Header.Set("Content-Type", ContentTypeSkir)
	httpResp, err := http.DefaultClient.Do(httpReq)
	if err != nil {
		t.Fatalf("Do: %v", err)
	}
	defer httpResp.Body.Close()

	fr := NewFrameReader(httpResp.Body, IdentityCodec, DefaultMaxMessageBytes)
	msgFrame, err := fr.Next()
	if err != nil {
		t.Fatalf("fr.Next: %v", err)
	}
	if !bytes.HasPrefix(msgFrame.Payload, []byte("skir")) {
		t.Fatalf("server framed response payload does not start with 'skir' binary prefix: %q", msgFrame.Payload)
	}
	decoded, err := skir.StringSerializer().FromBytes(msgFrame.Payload)
	if err != nil || decoded != "echo:from-json" {
		t.Fatalf("decoded = %q, err = %v", decoded, err)
	}

	// 2. Capture raw request bytes sent by StreamingRpcClient to verify it sends Skir binary.
	var capturedReqPayload []byte
	rawSrv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		reader := NewFrameReader(r.Body, IdentityCodec, DefaultMaxMessageBytes)
		f, fErr := reader.Next()
		if fErr != nil {
			t.Errorf("rawSrv reader.Next: %v", fErr)
			return
		}
		capturedReqPayload = f.Payload
		// Reply with JSON payload to verify client accepts JSON frames transparently too.
		respFrame, _ := EncodeMessageFrame([]byte(`"json-reply"`), FrameEncodeOptions{})
		eosFrame, _ := EncodeEndStreamFrame(EndStreamEnvelope{Code: 0}, FrameEncodeOptions{})
		w.Header().Set("Content-Type", ContentTypeSkir)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(respFrame)
		_, _ = w.Write(eosFrame)
	}))
	rawProtocols := new(http.Protocols)
	rawProtocols.SetHTTP1(true)
	rawProtocols.SetUnencryptedHTTP2(true)
	rawSrv.Config.Protocols = rawProtocols
	rawSrv.Start()
	defer rawSrv.Close()

	client, err := NewStreamingRpcClient(rawSrv.URL)
	if err != nil {
		t.Fatalf("NewStreamingRpcClient: %v", err)
	}
	defer client.Close()

	reply, err := InvokeRemote(context.Background(), client, mUnary, "hello-bin")
	if err != nil {
		t.Fatalf("InvokeRemote: %v", err)
	}
	if reply != "json-reply" {
		t.Fatalf("reply = %q, want %q", reply, "json-reply")
	}
	if !bytes.HasPrefix(capturedReqPayload, []byte("skir")) {
		t.Fatalf("client framed request payload does not start with 'skir' binary prefix: %q", capturedReqPayload)
	}
}

func TestRpcServer_MaxNestingDepth(t *testing.T) {
	nestedSer := skir.ArraySerializer(skir.ArraySerializer(skir.StringSerializer()))
	deepSer := skir.ArraySerializer(nestedSer)
	mNested := skir.NewMethod("Nested", 9101, nestedSer, nestedSer, "")
	mDeep := skir.NewMethod("Deep", 9102, deepSer, deepSer, "")

	srv := NewRpcServer(RpcServerOptions[struct{}]{
		MaxNestingDepth: 2,
		ErrorLogger:     func(ServerErrorInfo[struct{}]) {},
	})
	_ = AddMethod(srv, mNested, func(req skir.Array[skir.Array[string]], _ *ServerCallContext[struct{}]) (skir.Array[skir.Array[string]], error) {
		return req, nil
	})
	_ = AddMethod(srv, mDeep, func(req skir.Array[skir.Array[skir.Array[string]]], _ *ServerCallContext[struct{}]) (skir.Array[skir.Array[skir.Array[string]]], error) {
		return req, nil
	})
	addr, err := srv.Listen()
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	defer srv.Shutdown(context.Background())

	client, err := NewStreamingRpcClient(addr.URL)
	if err != nil {
		t.Fatalf("NewStreamingRpcClient: %v", err)
	}
	defer client.Close()

	// Framed: depth 2 succeeds
	okVal := skir.ArrayFromSlice([]skir.Array[string]{skir.ArrayFromSlice([]string{"ok"})})
	got, err := InvokeRemote(context.Background(), client, mNested, okVal)
	if err != nil {
		t.Fatalf("framed depth 2 failed: %v", err)
	}
	if got.Len() != 1 {
		t.Fatalf("unexpected len: %d", got.Len())
	}

	// Framed: depth 3 rejected with InvalidArgument
	deepVal := skir.ArrayFromSlice([]skir.Array[skir.Array[string]]{okVal})
	_, err = InvokeRemote(context.Background(), client, mDeep, deepVal)
	if err == nil {
		t.Fatalf("expected error for framed depth 3")
	}
	rpcErr, ok := errors.AsType[*skir.RpcError](err)
	if !ok || rpcErr.Code != skir.RpcErrorCodeInvalidArgument {
		t.Fatalf("expected InvalidArgument, got: %v", err)
	}

	// HTTP/1.1 unary: depth 2 succeeds, depth 3 rejected with 400
	resp, err := http.Post(addr.URL, "text/plain", strings.NewReader(`Nested:9101::[["ok"]]`))
	if err != nil {
		t.Fatalf("http.Post colon ok: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("simple colon depth 2 status = %d, want 200", resp.StatusCode)
	}

	resp, err = http.Post(addr.URL, "text/plain", strings.NewReader(`Deep:9102::[[["bad"]]]`))
	if err != nil {
		t.Fatalf("http.Post colon bad: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("simple colon depth 3 status = %d, want 400", resp.StatusCode)
	}

	resp, err = http.Post(addr.URL, "application/json", strings.NewReader(`{"method":"Deep","request":[[["bad"]]]}`))
	if err != nil {
		t.Fatalf("http.Post json bad: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("simple json depth 3 status = %d, want 400", resp.StatusCode)
	}
}

func TestSimpleUnaryBodySizeLimit(t *testing.T) {
	_, addr := startFullTestServer(t, RpcServerOptions[struct{}]{
		MaxReceiveMessageBytes: 64,
	})

	// Payload within the 64-byte limit returns 200.
	resp, err := http.Post(addr.URL, "text/plain", strings.NewReader(`Echo:101::"hi"`))
	if err != nil {
		t.Fatalf("http.Post within limit: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("within-limit status = %d, want 200", resp.StatusCode)
	}

	// Oversized payload with Content-Length returns 413.
	oversized := `Echo:101::"` + strings.Repeat("a", 80) + `"`
	resp, err = http.Post(addr.URL, "text/plain", strings.NewReader(oversized))
	if err != nil {
		t.Fatalf("http.Post oversized Content-Length: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized Content-Length status = %d, want 413", resp.StatusCode)
	}

	// Oversized chunked payload (ContentLength == -1) returns 413.
	pr, pw := io.Pipe()
	go func() {
		_, _ = pw.Write([]byte(oversized))
		_ = pw.Close()
	}()
	req, err := http.NewRequest(http.MethodPost, addr.URL, pr)
	if err != nil {
		t.Fatalf("http.NewRequest: %v", err)
	}
	req.Header.Set("Content-Type", "text/plain")
	resp, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("http.DefaultClient.Do oversized chunked: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized chunked status = %d, want 413", resp.StatusCode)
	}
}

func TestRpcServer_ExposeSchema(t *testing.T) {
	// Default (nil -> true): ?list, ?studio, and empty query return 200.
	defaultSrv, defaultAddr := startFullTestServer(t, RpcServerOptions[struct{}]{})
	defer defaultSrv.Shutdown(context.Background())

	for _, suffix := range []string{"?list", "?studio", ""} {
		resp, err := http.Get(defaultAddr.URL + suffix)
		if err != nil {
			t.Fatalf("default GET %q: %v", suffix, err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("default GET %q: status = %d, want 200", suffix, resp.StatusCode)
		}
	}

	// ExposeSchema = false: ?list, ?studio, and empty query return 404; RPC calls still return 200.
	exposeFalse := false
	hiddenSrv, hiddenAddr := startFullTestServer(t, RpcServerOptions[struct{}]{
		ExposeSchema: &exposeFalse,
	})
	defer hiddenSrv.Shutdown(context.Background())

	for _, suffix := range []string{"?list", "?studio", ""} {
		resp, err := http.Get(hiddenAddr.URL + suffix)
		if err != nil {
			t.Fatalf("hidden GET %q: %v", suffix, err)
		}
		bodyBytes, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound {
			t.Fatalf("hidden GET %q: status = %d, want 404", suffix, resp.StatusCode)
		}
		if ct := resp.Header.Get("Content-Type"); ct != "text/plain; charset=utf-8" {
			t.Errorf("hidden GET %q: content-type = %q, want %q", suffix, ct, "text/plain; charset=utf-8")
		}
		if string(bodyBytes) != "not found" {
			t.Errorf("hidden GET %q: body = %q, want %q", suffix, string(bodyBytes), "not found")
		}
	}

	// Normal RPC call still succeeds.
	simpleClient, err := skir.NewSimpleRpcClient(hiddenAddr.URL)
	if err != nil {
		t.Fatalf("NewSimpleRpcClient: %v", err)
	}
	got, err := skir.InvokeSimple(context.Background(), simpleClient, mUnary, "hello")
	if err != nil || got != "echo:hello" {
		t.Fatalf("simple RPC with ExposeSchema=false: got=%q err=%v", got, err)
	}
}

func generateSelfSignedCA(t *testing.T) ([]byte, *ecdsa.PrivateKey) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey CA: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Skir Test CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatalf("CreateCertificate CA: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), key
}

func generateSignedCert(t *testing.T, caPEM []byte, caKey *ecdsa.PrivateKey, cn string, isServer bool) ([]byte, []byte) {
	t.Helper()
	block, _ := pem.Decode(caPEM)
	caCert, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatalf("ParseCertificate CA: %v", err)
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()),
		Subject:      pkix.Name{CommonName: cn},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
	}
	if isServer {
		tmpl.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}
		tmpl.DNSNames = []string{"localhost"}
		tmpl.IPAddresses = []net.IP{net.ParseIP("127.0.0.1")}
	} else {
		tmpl.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &key.PublicKey, caKey)
	if err != nil {
		t.Fatalf("CreateCertificate: %v", err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatalf("MarshalECPrivateKey: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
}
