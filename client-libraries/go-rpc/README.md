[![Go Reference](https://pkg.go.dev/badge/github.com/gepheum/skir-go-rpc.svg)](https://pkg.go.dev/github.com/gepheum/skir-go-rpc)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# SkirRPC for Go (`github.com/gepheum/skir-go-rpc`)

HTTP/2 streaming RPC server and client for Go — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Go, TypeScript, Python, Rust, Java, Kotlin, Dart, Swift, C++, and 11 more), built directly on Go's standard `net/http` HTTP/2 stack with **zero extra third-party networking dependencies**.

Define your data models and RPC methods once in `.skir` files, generate idiomatic Go code with `npx skir gen`, and talk between Go services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` calls, and backends in any supported language—with built-in interactive RPC Studio (`?studio`).

> New to Skir? See the [Go guide](https://skir.build/docs/go), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder:**
  - `SimpleRpcClient` (`github.com/gepheum/skir-go-client`) — zero-extra-dependency HTTP/1.1 unary client (`POST`) compatible with both HTTP/1.1 services (`skir.Service`) and HTTP/2 services (`skirrpc.RpcServer`).
  - `StreamingRpcClient` (`github.com/gepheum/skir-go-rpc`) — multiplexed HTTP/2 client (`h2` TLS & cleartext `h2c`) supporting all 4 RPC modes, connection pooling, `dns:///` & `dns+https:///` load balancing, `WaitForReady`, `PING` keepalives, unary retries, `gzip`/`deflate` compression, and mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer`):** Serves TLS/mTLS ALPN (`h2` + `http/1.1`) or cleartext (`h2c` prior knowledge + `http/1.1`) on a single TCP port with graceful `GOAWAY` draining and full backward compatibility with HTTP/1.1 clients (`SimpleRpcClient`, browser `GET` query calls, and `WebStreamingRpcClient`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding via `FromBytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical error codes (`skir.RpcErrorCode`: `"cancelled"`, `"not_found"`, `"invalid_argument"`, `"unauthenticated"`, …), initial & trailing `skir.Headers`, and optional string `err.Detail` (`err.WithDetail(...)`, e.g., for serialized Skir JSON or plain text).
- **Compression:** Built-in `gzip` and `deflate` with decompression-bomb protection (`MaxReceiveMessageBytes`), plus pluggable custom `CompressionCodec`s.
- **Built-in operational services:** Health checking (`CheckHealth`, streaming `WatchHealth`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```bash
go get github.com/gepheum/skir-go-rpc github.com/gepheum/skir-go-client
```

Requires **Go >= 1.24** (uses Go's native `net/http` `Protocols` and `HTTP2Config` for single-port `h2`, `h2c`, and `http/1.1`).

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`skir-go-client`) | `StreamingRpcClient` (`skir-go-rpc`) |
|---|---|---|
| Underlying transport | `net/http` (HTTP/1.1 `POST` JSON) | `net/http` HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `round_robin`, `pick_first`, periodic DNS refresh, `WaitForReady`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, plus custom codecs |

---

## Quick start

### 1. Start an `RpcServer`

```go
package main

import (
	"context"
	"crypto/x509"
	"fmt"
	"io"
	"strings"
	"time"

	skir "github.com/gepheum/skir-go-client"
	skirrpc "github.com/gepheum/skir-go-rpc"
)

type AuthContext struct {
	UserID string
}

func main() {
	server := skirrpc.NewRpcServerWithAuth(skirrpc.RpcServerOptions[AuthContext]{
		BasePath:            "/myapi",
		ResponseCompression: "gzip",
		AuthExtractor: func(ctx context.Context, headers skir.Headers, peerCert *x509.Certificate) (AuthContext, error) {
			token := headers.Get("authorization")
			if !strings.HasPrefix(token, "Bearer ") {
				return AuthContext{}, skir.NewRpcError(skir.RpcErrorCodeUnauthenticated, "Missing bearer token")
			}
			return AuthContext{UserID: strings.TrimPrefix(token, "Bearer ")}, nil
		},
	})

	// 1. Unary RPC (Request -> Response)
	_ = skirrpc.AddMethod(server, GetUserMethod, func(req GetUserRequest, ctx *skirrpc.ServerCallContext[AuthContext]) (User, error) {
		ctx.ResponseHeaders.Set("x-served-by", "go-1")
		ctx.ResponseTrailers.Set("x-caller", ctx.Auth.UserID)
		return findUser(req.UserId())
	})

	// 2. Response-Streaming RPC (Request -> stream Response)
	_ = skirrpc.AddResponseStreamingMethod(server, WatchUsersMethod, func(req WatchRequest, stream *skirrpc.ServerStreamWriter[UserEvent], ctx *skirrpc.ServerCallContext[AuthContext]) error {
		ctx.FlushResponseHeaders()
		for {
			select {
			case <-ctx.Context().Done():
				return nil
			case ev := <-events:
				if err := stream.Write(ev); err != nil {
					return err
				}
			}
		}
	})

	// 3. Request-Streaming RPC (stream Request -> Response)
	_ = skirrpc.AddRequestStreamingMethod(server, UploadLogsMethod, func(requests *skirrpc.StreamReader[LogEntry], ctx *skirrpc.ServerCallContext[AuthContext]) (UploadSummary, error) {
		var count int32
		for entry, err := range requests.All() {
			if err != nil {
				return UploadSummary{}, err
			}
			saveLog(entry)
			count++
		}
		return UploadSummary_builder().SetAcceptedCount(count).Build(), nil
	})

	// 4. Bidirectional-Streaming RPC (stream Request -> stream Response)
	_ = skirrpc.AddBidiStreamingMethod(server, ChatMethod, func(requests *skirrpc.StreamReader[ChatMessage], stream *skirrpc.ServerStreamWriter[ChatReply], ctx *skirrpc.ServerCallContext[AuthContext]) error {
		for {
			msg, err := requests.Recv()
			if err == io.EOF {
				return nil
			}
			if err != nil {
				return err
			}
			if err := stream.Write(makeReply(msg)); err != nil {
				return err
			}
		}
	})

	addr, err := server.Listen(skirrpc.ListenOptions{Port: 8787})
	if err != nil {
		panic(err)
	}
	fmt.Printf("Listening on %s\n", addr.URL)
	// Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

	// Graceful shutdown with HTTP/2 GOAWAY:
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = server.Shutdown(shutdownCtx)
}
```

> **Buffered push-writer helper:** Wrap a streaming handler with `skirrpc.UsingStreamWriter(handler, highWaterMark)` to decouple producer callbacks from network writes with bounded backpressure.

---

### 2. Call methods with `StreamingRpcClient`

```go
client, err := skirrpc.NewStreamingRpcClient("http://127.0.0.1:8787/myapi", skirrpc.StreamingRpcClientOptions{
	DefaultHeaders:     skir.HeadersFromMap(map[string]string{"authorization": "Bearer token"}),
	RequestCompression: "gzip",
	DefaultTimeout:     5 * time.Second,
	WaitForReady:       true,
	KeepaliveInterval:  30 * time.Second,
	RetryPolicy: &skirrpc.RetryPolicy{
		MaxAttempts:    3,
		InitialBackoff: 100 * time.Millisecond,
		RetryableCodes: []skir.RpcErrorCode{skir.RpcErrorCodeUnavailable},
	},
})
if err != nil {
	panic(err)
}
defer client.Close()

// 1. Unary call
user, err := skirrpc.InvokeRemote(ctx, client, GetUserMethod, req, skirrpc.CallOptions{
	OnHeaders:  func(h skir.Headers) { fmt.Println("Served by:", h.Get("x-served-by")) },
	OnTrailers: func(t skir.Headers) { fmt.Println("Caller:", t.Get("x-caller")) },
})

// 2. Response-streaming call (breaking out of All() automatically sends RST_STREAM(CANCEL))
stream, err := skirrpc.InvokeServerStream(ctx, client, WatchUsersMethod, watchReq)
for ev, err := range stream.All() {
	if err != nil {
		break
	}
	fmt.Println("Event:", ev)
}

// 3. Request-streaming call
writable, err := skirrpc.OpenClientStream(ctx, client, UploadLogsMethod)
_ = writable.Write(log1)
_ = writable.Write(log2)
summary, err := writable.CloseAndRecv()

// 4. Full-duplex bidirectional streaming
duplex, err := skirrpc.OpenBidiStream(ctx, client, ChatMethod)
_ = duplex.Write(msg1)
reply, err := duplex.Recv()
_ = duplex.End()
```

---

## Errors & error details

Return `*skir.RpcError` inside handlers or interceptors with any of the 16 canonical `skir.RpcErrorCode` values, optional trailing `skir.Headers`, and an optional string `Detail` payload (e.g., JSON serialized from a Skir type):

```go
// Server side:
return zero, skir.NewRpcError(skir.RpcErrorCodeResourceExhausted, "API quota exceeded").
	WithDetail(QuotaFailureSerializer().ToJson(quotaFailure)).
	WithHeaders(skir.HeadersFromMap(map[string]string{"x-retry-after-ms": "1000"}))

// Client side:
var rpcErr *skir.RpcError
if errors.As(err, &rpcErr) && rpcErr.Code == skir.RpcErrorCodeResourceExhausted {
	if rpcErr.Detail != "" {
		if quota, decErr := QuotaFailureSerializer().FromJson(rpcErr.Detail); decErr == nil {
			fmt.Println("Quota detail:", quota)
		}
	}
	fmt.Println("Retry after:", rpcErr.Headers.Get("x-retry-after-ms"))
}
```

---

## Request headers & trailing headers

All clients and `RpcServer` use case-insensitive, multi-value `skir.Headers`:

```go
h := skir.NewHeaders()
h.Set("x-request-id", "req-123")
h.Append("x-tag", "blue")
h.Append("x-tag", "green")

res, err := skirrpc.InvokeRemote(ctx, client, GetUserMethod, req, skirrpc.CallOptions{Headers: h})
```

---

## Deadlines & cascading cancellation

Set `Timeout`, `Deadline`, or pass a `context.Context` with a deadline. When calling downstream services from inside an `RpcServer` handler, pass `ParentContext: ctx` in `CallOptions` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation**:

```go
_ = skirrpc.AddMethod(server, GetDashboardMethod, func(req DashboardReq, ctx *skirrpc.ServerCallContext[struct{}]) (DashboardRes, error) {
	user, err := skirrpc.InvokeRemote(ctx.Context(), userClient, GetUserMethod, userReq, skirrpc.CallOptions{
		ParentContext: ctx,
	})
	if err != nil {
		return DashboardRes{}, err
	}
	return buildDashboard(user), nil
})
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

```go
// Static multi-endpoint pool:
client, err := skirrpc.NewStreamingRpcClientWithEndpoints(
	[]string{"http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"},
	skirrpc.StreamingRpcClientOptions{
		LoadBalancingPolicy: skirrpc.LoadBalancingPolicyRoundRobin, // or LoadBalancingPolicyPickFirst
	},
)

// Headless Kubernetes / DNS service discovery (dns:/// or dns+https:///):
dnsClient, err := skirrpc.NewStreamingRpcClient(
	"dns:///user-svc.prod.svc.cluster.local:8787/myapi",
	skirrpc.StreamingRpcClientOptions{
		LoadBalancingPolicy:    skirrpc.LoadBalancingPolicyRoundRobin,
		DnsRefreshInterval:     30 * time.Second,
		MaxSessionsPerEndpoint: 4,
		WaitForReady:           true,
	},
)
```

---

## TLS & mutual TLS (mTLS)

```go
server := skirrpc.NewRpcServer(skirrpc.RpcServerOptions[struct{}]{
	Tls: &skirrpc.TlsServerOptions{
		CertFile:          "server-cert.pem",
		KeyFile:           "server-key.pem",
		CAFile:            "client-ca.pem",
		RequireClientCert: true, // Inspect verified cert via ctx.TlsPeerCertificate
	},
})

client, err := skirrpc.NewStreamingRpcClient("https://rpc.example.com:8443", skirrpc.StreamingRpcClientOptions{
	Tls: &skirrpc.TlsClientOptions{
		CAFile:   "server-ca.pem",
		CertFile: "client-cert.pem",
		KeyFile:  "client-key.pem",
	},
})
```

---

## Interceptors

```go
// Server logging & timing interceptor
server.Use(func(
	call *skirrpc.ServerInterceptCall[struct{}],
	writer *skirrpc.ServerStreamWriter[any],
	next func(*skirrpc.StreamReader[any], *skirrpc.ServerStreamWriter[any]) error,
) error {
	start := time.Now()
	err := next(call.Requests, writer)
	fmt.Printf("%s took %v (err=%v)\n", call.Context.Method.Name(), time.Since(start), err)
	return err
})

// Client header-injection interceptor
client.Use(func(call *skirrpc.ClientInterceptCall, next func(*skirrpc.ClientInterceptCall) error) error {
	call.WithHeader("x-correlation-id", "corr-123")
	return next(call)
})
```

---

## Built-in health checking & server reflection

```go
// Update overall ("") or per-service health on the server:
server.SetHealthStatus("orders", skirrpc.ServingStatusServing)

// 1. Unary RPC health check:
status, err := client.CheckHealth(ctx, "orders")

// 2. Real-time streaming health watch:
watch, err := client.WatchHealth(ctx, "orders")
for st, err := range watch.All() {
	fmt.Println("Orders health:", st)
}

// 3. Plain HTTP probe for Kubernetes / ALB load balancers:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery & interactive Skir Studio UI:
// GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip` and `deflate` are built in. Implement `CompressionCodec` (`Name`, `Compress`, `Decompress`) and pass `CompressionCodecs: []skirrpc.CompressionCodec{myCodec}` to `RpcServerOptions` and `StreamingRpcClientOptions`.

---

## See also

- [Skir for Go guide](https://skir.build/docs/go)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Go example repository](https://github.com/gepheum/skir-go-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`github.com/gepheum/skir-go-client` on pkg.go.dev](https://pkg.go.dev/github.com/gepheum/skir-go-client)
