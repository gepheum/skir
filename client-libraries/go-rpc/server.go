package skirrpc

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	skir "github.com/gepheum/skir-go-client"
	"github.com/valyala/fastjson"
)

const defaultStudioAppJsUrl = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js"

// ServerErrorInfo carries contextual information about an error that occurred
// while handling an RPC on [RpcServer]. It is passed to ErrorLogger and
// CanSendUnknownErrorMessage hooks.
type ServerErrorInfo[AuthMeta any] struct {
	Err     error
	Method  skir.AnyMethod
	Context *ServerCallContext[AuthMeta]
}

// ServerCallContext holds per-call metadata, headers, trailers, cancellation,
// deadline, TLS peer certificate, and extracted auth context for a server RPC.
type ServerCallContext[AuthMeta any] struct {
	ctx                context.Context
	Method             skir.AnyMethod
	RequestHeaders     skir.Headers
	ResponseHeaders    *skir.Headers
	ResponseTrailers   *skir.Headers
	Auth               AuthMeta
	Peer               string
	Authority          string
	Protocol           string // "framed" or "simple"
	TlsPeerCertificate *x509.Certificate

	deadline         time.Time
	hasDeadline      bool
	flushHeadersFunc func()
}

// Context returns the call's [context.Context], which is cancelled on client
// disconnect, HTTP/2 RST_STREAM(CANCEL), or deadline expiry.
func (c *ServerCallContext[AuthMeta]) Context() context.Context {
	return c.ctx
}

// Deadline returns the call's absolute deadline, if one was set via skir-timeout.
func (c *ServerCallContext[AuthMeta]) Deadline() (time.Time, bool) {
	return c.deadline, c.hasDeadline
}

// DeadlineEpochMs returns the call's deadline in Unix epoch milliseconds, if set.
func (c *ServerCallContext[AuthMeta]) DeadlineEpochMs() (int64, bool) {
	if !c.hasDeadline {
		return 0, false
	}
	return c.deadline.UnixMilli(), true
}

// RemainingTime returns the duration remaining before the call's deadline, or
// (0, false) if unbounded.
func (c *ServerCallContext[AuthMeta]) RemainingTime() (time.Duration, bool) {
	if !c.hasDeadline {
		return 0, false
	}
	rem := time.Until(c.deadline)
	if rem < 0 {
		return 0, true
	}
	return rem, true
}

// FlushResponseHeaders immediately flushes the HTTP 200 status line and
// ResponseHeaders to the client before the first response message is written.
func (c *ServerCallContext[AuthMeta]) FlushResponseHeaders() {
	if c.flushHeadersFunc != nil {
		c.flushHeadersFunc()
	}
}

// ServerInterceptCall is passed to each [ServerInterceptor] in the server
// interceptor chain.
type ServerInterceptCall[AuthMeta any] struct {
	Context  *ServerCallContext[AuthMeta]
	Requests *StreamReader[any]
}

// ServerInterceptor wraps unary and streaming RPC handlers uniformly on [RpcServer].
type ServerInterceptor[AuthMeta any] func(
	call *ServerInterceptCall[AuthMeta],
	writer *ServerStreamWriter[any],
	next func(requests *StreamReader[any], writer *ServerStreamWriter[any]) error,
) error

// RpcServerOptions configures an [RpcServer].
type RpcServerOptions[AuthMeta any] struct {
	// BasePath is the URL path prefix for the service (e.g. "/myapi"). Defaults to "".
	BasePath string

	// AuthExtractor extracts custom authentication/application metadata from
	// incoming request headers and optional mTLS client certificate.
	// Returning an *skir.RpcError rejects the call with that status code.
	AuthExtractor func(ctx context.Context, headers skir.Headers, peerCert *x509.Certificate) (AuthMeta, error)

	// KeepUnrecognizedValues controls whether unrecognized schema fields and
	// enum variants are retained when deserializing requests. Defaults to false.
	//
	// **WARNING:** Only enable this for data from trusted sources. Malicious
	// actors could inject fields with IDs not yet defined in your schema. If
	// you preserve this data and later define those IDs in a future schema
	// version, the injected data could be deserialized as valid fields, leading
	// to security vulnerabilities or data corruption.
	KeepUnrecognizedValues bool

	// MaxNestingDepth limits the maximum container nesting depth when
	// deserializing incoming request payloads (both Skir binary and JSON).
	//
	// Setting a positive limit protects the server from denial-of-service
	// attacks caused by maliciously crafted, deeply nested payloads. Requests
	// exceeding this limit are rejected with INVALID_ARGUMENT (framed) or HTTP
	// 400 (HTTP/1.1 unary) before recursive parsing occurs.
	//
	// Negative values disable the check. Defaults to 128 when zero/unset.
	MaxNestingDepth int

	// ResponseCompression sets the preferred outbound compression codec for
	// framed responses (e.g. "gzip", "deflate"). Explicit opt-in; defaults to
	// "identity" (uncompressed).
	ResponseCompression string

	// MinCompressionBytes is the minimum uncompressed frame size before
	// compression is applied. Defaults to 256.
	MinCompressionBytes int

	// MaxReceiveMessageBytes is the maximum uncompressed inbound message size
	// in bytes. Defaults to 4 MiB.
	MaxReceiveMessageBytes int

	// MaxSendMessageBytes is the maximum uncompressed outbound message size
	// in bytes. Defaults to 4 MiB.
	MaxSendMessageBytes int

	// CompressionCodecs registers additional custom compression codecs.
	CompressionCodecs []CompressionCodec

	// CanSendUnknownErrorMessage controls whether unexpected non-RpcError
	// error messages are sent to clients. Defaults to always false.
	CanSendUnknownErrorMessage func(ServerErrorInfo[AuthMeta]) bool

	// ErrorLogger is invoked for every error returned by a handler.
	// Defaults to logging to stderr.
	ErrorLogger func(ServerErrorInfo[AuthMeta])

	// StudioAppJsUrl overrides the Skir Studio standalone JS URL served at ?studio.
	//
	// Only used when ExposeSchema is true (the default).
	StudioAppJsUrl string

	// ExposeSchema controls whether to expose the service's method signatures
	// and schema via the ?list reflection endpoint and the ?studio (or empty
	// query) Skir Studio web UI.
	//
	// Set to false in production if you do not want clients to inspect your
	// service's schema or access Skir Studio. When false, requests to ?list,
	// ?studio, or an empty query return HTTP 404.
	//
	// Defaults to true (when nil).
	ExposeSchema *bool

	// EnableCors enables permissive CORS preflight (OPTIONS -> 204) and
	// response headers for browser clients (e.g. WebStreamingRpcClient).
	EnableCors bool

	// DisableHealthService disables the built-in health checking endpoints
	// (skir.health.Check, skir.health.Watch, and GET /healthz).
	// Health checking is enabled by default.
	DisableHealthService bool

	// Tls enables HTTPS / HTTP/2 ALPN ("h2", "http/1.1") and optional mTLS.
	Tls *TlsServerOptions

	// MaxConcurrentStreams sets HTTP/2 SETTINGS_MAX_CONCURRENT_STREAMS.
	MaxConcurrentStreams int

	// KeepaliveInterval sets HTTP/2 server PING keepalive interval if > 0.
	KeepaliveInterval time.Duration

	// KeepaliveTimeout sets HTTP/2 PING response timeout. Defaults to 5s.
	KeepaliveTimeout time.Duration
}

// ListenOptions configures the bind address for [RpcServer.Listen].
type ListenOptions struct {
	// Host is the interface/IP to bind. Defaults to "127.0.0.1".
	Host string
	// Port is the TCP port to bind. Defaults to 0 (ephemeral port).
	Port int
}

// ServerAddress describes the bound address of a listening [RpcServer].
type ServerAddress struct {
	Host     string
	Port     int
	URL      string
	BasePath string
	TLS      bool
}

type registeredMethod[AuthMeta any] struct {
	method        skir.AnyMethod
	isBuiltin     bool
	decodeReq     func(payload []byte, keepUnrecognized bool, maxNestingDepth int) (any, error)
	encodeResBin  func(val any) ([]byte, error)
	encodeResJson func(val any, readable bool) ([]byte, error)
	invokeTyped   func(requests *StreamReader[any], writer *ServerStreamWriter[any], ctx *ServerCallContext[AuthMeta]) error
}

func buildDeserializeOpts(keepUnrecognized bool, maxNestingDepth int) []skir.DeserializeOption {
	var opts []skir.DeserializeOption
	if keepUnrecognized {
		opts = append(opts, skir.KeepUnrecognizedValues{})
	}
	if maxNestingDepth > 0 {
		opts = append(opts, skir.WithMaxNestingDepth(maxNestingDepth))
	}
	return opts
}

// RpcServer is a standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server.
//
// It is an unconditional wire superset of [skir.Service]:
//   - Serves HTTP/2 (h2 with TLS/mTLS ALPN, or cleartext h2c prior knowledge)
//     and HTTP/1.1 on the same TCP port.
//   - Supports all 4 RPC modes (unary, response-streaming, request-streaming,
//     and full-duplex bidirectional streaming) over framed application/skir.
//   - Also serves HTTP/1.1 SimpleRpcClient POST/GET unary requests, HTTP/1.1
//     chunked application/skir for browser WebStreamingRpcClient, ?list schema
//     reflection, ?studio interactive Skir Studio UI, OPTIONS CORS, and
//     built-in health checking (skir.health.Check, skir.health.Watch, /healthz).
type RpcServer[AuthMeta any] struct {
	opts         RpcServerOptions[AuthMeta]
	exposeSchema bool
	basePath     string
	codecs       *codecRegistry
	methodsMu    sync.RWMutex
	byNumber     map[int64]*registeredMethod[AuthMeta]
	byName       map[string][]*registeredMethod[AuthMeta]
	methodOrder  []*registeredMethod[AuthMeta]
	interceptors []ServerInterceptor[AuthMeta]

	healthMu       sync.RWMutex
	healthStatuses map[string]ServingStatus
	healthWatchers map[string]map[chan ServingStatus]struct{}

	serverMu   sync.Mutex
	httpServer *http.Server
	listener   net.Listener
	address    *ServerAddress
}

// NewRpcServerWithAuth creates an [RpcServer] with custom AuthMeta extracted
// per request via opts.AuthExtractor.
func NewRpcServerWithAuth[AuthMeta any](opts RpcServerOptions[AuthMeta]) *RpcServer[AuthMeta] {
	if opts.MaxNestingDepth == 0 {
		opts.MaxNestingDepth = 128
	}
	if opts.MinCompressionBytes <= 0 {
		opts.MinCompressionBytes = DefaultMinCompressionBytes
	}
	if opts.MaxReceiveMessageBytes <= 0 {
		opts.MaxReceiveMessageBytes = DefaultMaxMessageBytes
	}
	if opts.MaxSendMessageBytes <= 0 {
		opts.MaxSendMessageBytes = DefaultMaxMessageBytes
	}
	if opts.StudioAppJsUrl == "" {
		opts.StudioAppJsUrl = defaultStudioAppJsUrl
	}
	if opts.ErrorLogger == nil {
		opts.ErrorLogger = func(info ServerErrorInfo[AuthMeta]) {
			name := ""
			if info.Method != nil {
				name = info.Method.Name()
			}
			fmt.Fprintf(os.Stderr, "skirrpc: error in method %q: %v\n", name, info.Err)
		}
	}
	if opts.CanSendUnknownErrorMessage == nil {
		opts.CanSendUnknownErrorMessage = func(ServerErrorInfo[AuthMeta]) bool { return false }
	}
	if opts.KeepaliveTimeout <= 0 {
		opts.KeepaliveTimeout = 5 * time.Second
	}
	if opts.MaxConcurrentStreams <= 0 {
		opts.MaxConcurrentStreams = 256
	}

	bp := strings.TrimSpace(opts.BasePath)
	bp = strings.TrimRight(bp, "/")
	if bp != "" && !strings.HasPrefix(bp, "/") {
		bp = "/" + bp
	}

	exposeSchema := true
	if opts.ExposeSchema != nil {
		exposeSchema = *opts.ExposeSchema
	}

	s := &RpcServer[AuthMeta]{
		opts:           opts,
		exposeSchema:   exposeSchema,
		basePath:       bp,
		codecs:         newCodecRegistry(opts.CompressionCodecs),
		byNumber:       make(map[int64]*registeredMethod[AuthMeta]),
		byName:         make(map[string][]*registeredMethod[AuthMeta]),
		healthStatuses: map[string]ServingStatus{"": ServingStatusServing},
		healthWatchers: make(map[string]map[chan ServingStatus]struct{}),
	}

	if !opts.DisableHealthService {
		s.registerHealthMethods()
	}

	return s
}

// NewRpcServer creates an [RpcServer] with no custom auth metadata (struct{}).
func NewRpcServer(opts ...RpcServerOptions[struct{}]) *RpcServer[struct{}] {
	var o RpcServerOptions[struct{}]
	if len(opts) > 0 {
		o = opts[0]
	}
	return NewRpcServerWithAuth(o)
}

// Use registers a [ServerInterceptor] on the server. Interceptors execute in
// registration order around every RPC call.
func (s *RpcServer[AuthMeta]) Use(interceptor ServerInterceptor[AuthMeta]) *RpcServer[AuthMeta] {
	if interceptor != nil {
		s.methodsMu.Lock()
		s.interceptors = append(s.interceptors, interceptor)
		s.methodsMu.Unlock()
	}
	return s
}

// SetHealthStatus updates the serving status for service ("" for overall
// server health) and notifies active HealthWatchMethod subscribers if the
// status changed. Returns s for fluent chaining.
func (s *RpcServer[AuthMeta]) SetHealthStatus(service string, status ServingStatus) *RpcServer[AuthMeta] {
	s.healthMu.Lock()
	prev, existed := s.healthStatuses[service]
	s.healthStatuses[service] = status
	var watchers []chan ServingStatus
	if !existed || prev != status {
		for ch := range s.healthWatchers[service] {
			watchers = append(watchers, ch)
		}
	}
	s.healthMu.Unlock()

	for _, ch := range watchers {
		select {
		case ch <- status:
		default:
			// Drop stale value and replace with latest status.
			select {
			case <-ch:
			default:
			}
			select {
			case ch <- status:
			default:
			}
		}
	}
	return s
}

func (s *RpcServer[AuthMeta]) getHealthStatus(service string) (ServingStatus, bool) {
	s.healthMu.RLock()
	defer s.healthMu.RUnlock()
	st, ok := s.healthStatuses[service]
	return st, ok
}

func (s *RpcServer[AuthMeta]) registerHealthMethods() {
	_ = s.registerEntry(&registeredMethod[AuthMeta]{
		method:    HealthCheckMethod,
		isBuiltin: true,
		decodeReq: func(payload []byte, keep bool, maxDepth int) (any, error) {
			return skir.StringSerializer().FromBytes(payload, buildDeserializeOpts(keep, maxDepth)...)
		},
		encodeResBin: func(val any) ([]byte, error) {
			str, _ := val.(string)
			return skir.StringSerializer().ToBytes(str), nil
		},
		encodeResJson: func(val any, readable bool) ([]byte, error) {
			str, _ := val.(string)
			if readable {
				return []byte(skir.StringSerializer().ToJson(str, skir.Readable{})), nil
			}
			return []byte(skir.StringSerializer().ToJson(str)), nil
		},
		invokeTyped: func(requests *StreamReader[any], writer *ServerStreamWriter[any], ctx *ServerCallContext[AuthMeta]) error {
			reqAny, err := requests.Recv()
			if err != nil {
				return skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "missing health check request")
			}
			service, _ := reqAny.(string)
			status, ok := s.getHealthStatus(service)
			if !ok {
				return skir.NewRpcError(skir.RpcErrorCodeNotFound, fmt.Sprintf("unknown service: %q", service))
			}
			return writer.Write(string(status))
		},
	})

	_ = s.registerEntry(&registeredMethod[AuthMeta]{
		method:    HealthWatchMethod,
		isBuiltin: true,
		decodeReq: func(payload []byte, keep bool, maxDepth int) (any, error) {
			return skir.StringSerializer().FromBytes(payload, buildDeserializeOpts(keep, maxDepth)...)
		},
		encodeResBin: func(val any) ([]byte, error) {
			str, _ := val.(string)
			return skir.StringSerializer().ToBytes(str), nil
		},
		encodeResJson: func(val any, readable bool) ([]byte, error) {
			str, _ := val.(string)
			if readable {
				return []byte(skir.StringSerializer().ToJson(str, skir.Readable{})), nil
			}
			return []byte(skir.StringSerializer().ToJson(str)), nil
		},
		invokeTyped: func(requests *StreamReader[any], writer *ServerStreamWriter[any], ctx *ServerCallContext[AuthMeta]) error {
			reqAny, err := requests.Recv()
			if err != nil {
				return skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "missing health watch request")
			}
			service, _ := reqAny.(string)

			ch := make(chan ServingStatus, 8)
			s.healthMu.Lock()
			if s.healthWatchers[service] == nil {
				s.healthWatchers[service] = make(map[chan ServingStatus]struct{})
			}
			s.healthWatchers[service][ch] = struct{}{}
			initial, exists := s.healthStatuses[service]
			s.healthMu.Unlock()

			defer func() {
				s.healthMu.Lock()
				delete(s.healthWatchers[service], ch)
				if len(s.healthWatchers[service]) == 0 {
					delete(s.healthWatchers, service)
				}
				s.healthMu.Unlock()
			}()

			if !exists {
				initial = ServingStatusServiceUnknown
			}
			ctx.FlushResponseHeaders()
			if err := writer.Write(string(initial)); err != nil {
				return err
			}
			lastSent := initial

			for {
				select {
				case <-ctx.Context().Done():
					return nil
				case next := <-ch:
					if next == lastSent {
						continue
					}
					lastSent = next
					if err := writer.Write(string(next)); err != nil {
						return err
					}
				}
			}
		},
	})
}

func (s *RpcServer[AuthMeta]) registerEntry(entry *registeredMethod[AuthMeta]) error {
	s.methodsMu.Lock()
	defer s.methodsMu.Unlock()
	num := entry.method.Number()
	if _, exists := s.byNumber[num]; exists {
		return fmt.Errorf("skirrpc: method number %d already registered", num)
	}
	s.byNumber[num] = entry
	s.byName[entry.method.Name()] = append(s.byName[entry.method.Name()], entry)
	if !entry.isBuiltin {
		s.methodOrder = append(s.methodOrder, entry)
	}
	return nil
}

// ─────────────────────────────────────────────────────────────────────────────
// Method Registration (All 4 RPC Modes)
// ─────────────────────────────────────────────────────────────────────────────

// AddMethod registers a unary RPC handler on s.
func AddMethod[Req, Res, AuthMeta any](
	s *RpcServer[AuthMeta],
	method skir.Method[Req, Res],
	handler func(req Req, ctx *ServerCallContext[AuthMeta]) (Res, error),
) error {
	return s.registerEntry(&registeredMethod[AuthMeta]{
		method: method,
		decodeReq: func(payload []byte, keep bool, maxDepth int) (any, error) {
			return method.RequestSerializer().FromBytes(payload, buildDeserializeOpts(keep, maxDepth)...)
		},
		encodeResBin: func(val any) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			return method.ResponseSerializer().ToBytes(res), nil
		},
		encodeResJson: func(val any, readable bool) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			if readable {
				return []byte(method.ResponseSerializer().ToJson(res, skir.Readable{})), nil
			}
			return []byte(method.ResponseSerializer().ToJson(res)), nil
		},
		invokeTyped: func(requests *StreamReader[any], writer *ServerStreamWriter[any], ctx *ServerCallContext[AuthMeta]) error {
			reqAny, err := requests.Recv()
			if err != nil {
				if err == io.EOF {
					return skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "missing unary request message")
				}
				return err
			}
			req, ok := reqAny.(Req)
			if !ok {
				return skir.NewRpcError(skir.RpcErrorCodeInternal, "request type mismatch")
			}
			res, err := handler(req, ctx)
			if err != nil {
				return err
			}
			return writer.Write(res)
		},
	})
}

// AddResponseStreamingMethod registers a response-streaming (server-streaming)
// RPC handler on s.
func AddResponseStreamingMethod[Req, Res, AuthMeta any](
	s *RpcServer[AuthMeta],
	method skir.ResponseStreamingMethod[Req, Res],
	handler func(req Req, stream *ServerStreamWriter[Res], ctx *ServerCallContext[AuthMeta]) error,
) error {
	return s.registerEntry(&registeredMethod[AuthMeta]{
		method: method,
		decodeReq: func(payload []byte, keep bool, maxDepth int) (any, error) {
			return method.RequestSerializer().FromBytes(payload, buildDeserializeOpts(keep, maxDepth)...)
		},
		encodeResBin: func(val any) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			return method.ResponseSerializer().ToBytes(res), nil
		},
		encodeResJson: func(val any, readable bool) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			if readable {
				return []byte(method.ResponseSerializer().ToJson(res, skir.Readable{})), nil
			}
			return []byte(method.ResponseSerializer().ToJson(res)), nil
		},
		invokeTyped: func(requests *StreamReader[any], writer *ServerStreamWriter[any], ctx *ServerCallContext[AuthMeta]) error {
			reqAny, err := requests.Recv()
			if err != nil {
				if err == io.EOF {
					return skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "missing request message")
				}
				return err
			}
			req, ok := reqAny.(Req)
			if !ok {
				return skir.NewRpcError(skir.RpcErrorCodeInternal, "request type mismatch")
			}
			typedWriter := &ServerStreamWriter[Res]{
				send: func(msg Res) error {
					return writer.Write(msg)
				},
			}
			return handler(req, typedWriter, ctx)
		},
	})
}

// AddRequestStreamingMethod registers a request-streaming (client-streaming)
// RPC handler on s.
func AddRequestStreamingMethod[Req, Res, AuthMeta any](
	s *RpcServer[AuthMeta],
	method skir.RequestStreamingMethod[Req, Res],
	handler func(requests *StreamReader[Req], ctx *ServerCallContext[AuthMeta]) (Res, error),
) error {
	return s.registerEntry(&registeredMethod[AuthMeta]{
		method: method,
		decodeReq: func(payload []byte, keep bool, maxDepth int) (any, error) {
			return method.RequestSerializer().FromBytes(payload, buildDeserializeOpts(keep, maxDepth)...)
		},
		encodeResBin: func(val any) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			return method.ResponseSerializer().ToBytes(res), nil
		},
		encodeResJson: func(val any, readable bool) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			if readable {
				return []byte(method.ResponseSerializer().ToJson(res, skir.Readable{})), nil
			}
			return []byte(method.ResponseSerializer().ToJson(res)), nil
		},
		invokeTyped: func(requests *StreamReader[any], writer *ServerStreamWriter[any], ctx *ServerCallContext[AuthMeta]) error {
			typedReader := &StreamReader[Req]{
				recv: func() (Req, error) {
					var zero Req
					v, err := requests.Recv()
					if err != nil {
						return zero, err
					}
					req, ok := v.(Req)
					if !ok {
						return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "request type mismatch")
					}
					return req, nil
				},
			}
			res, err := handler(typedReader, ctx)
			if err != nil {
				return err
			}
			return writer.Write(res)
		},
	})
}

// AddBidiStreamingMethod registers a bidirectional-streaming RPC handler on s.
func AddBidiStreamingMethod[Req, Res, AuthMeta any](
	s *RpcServer[AuthMeta],
	method skir.BidiStreamingMethod[Req, Res],
	handler func(requests *StreamReader[Req], stream *ServerStreamWriter[Res], ctx *ServerCallContext[AuthMeta]) error,
) error {
	return s.registerEntry(&registeredMethod[AuthMeta]{
		method: method,
		decodeReq: func(payload []byte, keep bool, maxDepth int) (any, error) {
			return method.RequestSerializer().FromBytes(payload, buildDeserializeOpts(keep, maxDepth)...)
		},
		encodeResBin: func(val any) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			return method.ResponseSerializer().ToBytes(res), nil
		},
		encodeResJson: func(val any, readable bool) ([]byte, error) {
			res, ok := val.(Res)
			if !ok {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "response type mismatch")
			}
			if readable {
				return []byte(method.ResponseSerializer().ToJson(res, skir.Readable{})), nil
			}
			return []byte(method.ResponseSerializer().ToJson(res)), nil
		},
		invokeTyped: func(requests *StreamReader[any], writer *ServerStreamWriter[any], ctx *ServerCallContext[AuthMeta]) error {
			typedReader := &StreamReader[Req]{
				recv: func() (Req, error) {
					var zero Req
					v, err := requests.Recv()
					if err != nil {
						return zero, err
					}
					req, ok := v.(Req)
					if !ok {
						return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "request type mismatch")
					}
					return req, nil
				},
			}
			typedWriter := &ServerStreamWriter[Res]{
				send: func(msg Res) error {
					return writer.Write(msg)
				},
			}
			return handler(typedReader, typedWriter, ctx)
		},
	})
}

// ─────────────────────────────────────────────────────────────────────────────
// Lifecycle: Listen & Graceful GOAWAY Shutdown
// ─────────────────────────────────────────────────────────────────────────────

// Listen binds the server on the configured host/port (defaulting to 127.0.0.1:0)
// and starts serving HTTP/2 (h2 or cleartext h2c) and HTTP/1.1 concurrently.
func (s *RpcServer[AuthMeta]) Listen(opts ...ListenOptions) (*ServerAddress, error) {
	host := "127.0.0.1"
	port := 0
	if len(opts) > 0 {
		if opts[0].Host != "" {
			host = opts[0].Host
		}
		if opts[0].Port != 0 {
			port = opts[0].Port
		}
	}

	tlsCfg, err := buildServerTLSConfig(s.opts.Tls)
	if err != nil {
		return nil, err
	}

	ln, err := net.Listen("tcp", net.JoinHostPort(host, strconv.Itoa(port)))
	if err != nil {
		return nil, err
	}
	if tlsCfg != nil {
		ln = tls.NewListener(ln, tlsCfg)
	}

	protocols := new(http.Protocols)
	protocols.SetHTTP1(true)
	if tlsCfg != nil {
		protocols.SetHTTP2(true)
	} else {
		protocols.SetUnencryptedHTTP2(true)
	}

	h2Cfg := &http.HTTP2Config{
		MaxConcurrentStreams: s.opts.MaxConcurrentStreams,
		SendPingTimeout:      s.opts.KeepaliveInterval,
		PingTimeout:          s.opts.KeepaliveTimeout,
	}

	srv := &http.Server{
		Handler:           http.HandlerFunc(s.serveHTTP),
		Protocols:         protocols,
		HTTP2:             h2Cfg,
		TLSConfig:         tlsCfg,
		ReadHeaderTimeout: 30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	tcpAddr := ln.Addr().(*net.TCPAddr)
	actualPort := tcpAddr.Port
	scheme := "http"
	if tlsCfg != nil {
		scheme = "https"
	}
	urlHost := host
	if strings.Contains(urlHost, ":") {
		urlHost = "[" + urlHost + "]"
	}
	addr := &ServerAddress{
		Host:     host,
		Port:     actualPort,
		URL:      fmt.Sprintf("%s://%s:%d%s", scheme, urlHost, actualPort, s.basePath),
		BasePath: s.basePath,
		TLS:      tlsCfg != nil,
	}

	s.serverMu.Lock()
	s.listener = ln
	s.httpServer = srv
	s.address = addr
	s.serverMu.Unlock()

	go func() {
		_ = srv.Serve(ln)
	}()

	return addr, nil
}

// Address returns the bound [ServerAddress] if listening, or nil.
func (s *RpcServer[AuthMeta]) Address() *ServerAddress {
	s.serverMu.Lock()
	defer s.serverMu.Unlock()
	return s.address
}

// Shutdown gracefully stops the server:
//  1. Marks overall ("") health status as NOT_SERVING.
//  2. Stops accepting new connections and sends HTTP/2 GOAWAY(NO_ERROR) on active sessions.
//  3. Waits up to ctx's deadline for in-flight RPCs to complete, then closes remaining sockets.
func (s *RpcServer[AuthMeta]) Shutdown(ctx context.Context) error {
	s.SetHealthStatus("", ServingStatusNotServing)
	s.serverMu.Lock()
	srv := s.httpServer
	s.serverMu.Unlock()
	if srv == nil {
		return nil
	}
	if ctx == nil {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
	}
	err := srv.Shutdown(ctx)
	if err != nil {
		_ = srv.Close()
	}
	return err
}

// ─────────────────────────────────────────────────────────────────────────────
// HTTP/2 & HTTP/1.1 Request Dispatcher
// ─────────────────────────────────────────────────────────────────────────────

func (s *RpcServer[AuthMeta]) serveHTTP(w http.ResponseWriter, r *http.Request) {
	if s.opts.EnableCors {
		s.writeCorsHeaders(w, r)
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
	}

	reqPath := r.URL.Path
	// Strip BasePath prefix.
	relPath := reqPath
	if s.basePath != "" {
		if reqPath == s.basePath {
			relPath = ""
		} else if strings.HasPrefix(reqPath, s.basePath+"/") {
			relPath = reqPath[len(s.basePath):]
		} else {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
	}

	// Healthz HTTP probe: GET {basePath}/healthz?service=<name>
	if !s.opts.DisableHealthService && r.Method == http.MethodGet && relPath == "/healthz" {
		s.serveHealthz(w, r)
		return
	}

	// Framed SkirRPC stream: POST {basePath}/{MethodName}:{MethodNumber} with content-type: application/skir
	if r.Method == http.MethodPost && IsFramedContentType(r.Header.Get("Content-Type")) {
		s.serveFramedRPC(w, r, relPath)
		return
	}

	// Simple HTTP/1.1 unary protocol: GET or POST to {basePath} or {basePath}/
	if (relPath == "" || relPath == "/") && (r.Method == http.MethodGet || r.Method == http.MethodPost) {
		s.serveSimpleUnary(w, r)
		return
	}

	http.Error(w, "not found", http.StatusNotFound)
}

func (s *RpcServer[AuthMeta]) writeCorsHeaders(w http.ResponseWriter, r *http.Request) {
	origin := r.Header.Get("Origin")
	if origin == "" {
		origin = "*"
	}
	w.Header().Set("Access-Control-Allow-Origin", origin)
	w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
	allowHeaders := "content-type, skir-encoding, skir-accept-encoding, skir-timeout, authorization"
	if reqHeaders := r.Header.Get("Access-Control-Request-Headers"); reqHeaders != "" {
		allowHeaders = reqHeaders
	}
	w.Header().Set("Access-Control-Allow-Headers", allowHeaders)
	w.Header().Set("Access-Control-Expose-Headers", "content-type, skir-encoding, skir-accept-encoding, skir-timeout, skir-status, skir-message, skir-error-details-bin, skir-status-details-bin")
}

func (s *RpcServer[AuthMeta]) serveHealthz(w http.ResponseWriter, r *http.Request) {
	service := r.URL.Query().Get("service")
	status, ok := s.getHealthStatus(service)
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	if !ok {
		w.WriteHeader(http.StatusNotFound)
		fmt.Fprint(w, string(ServingStatusServiceUnknown))
		return
	}
	if status == ServingStatusServing {
		w.WriteHeader(http.StatusOK)
	} else {
		w.WriteHeader(http.StatusServiceUnavailable)
	}
	fmt.Fprint(w, string(status))
}

// ─────────────────────────────────────────────────────────────────────────────
// Framed SkirRPC Handler (All 4 Modes, HTTP/2 & HTTP/1.1 Chunked)
// ─────────────────────────────────────────────────────────────────────────────

func (s *RpcServer[AuthMeta]) serveFramedRPC(w http.ResponseWriter, r *http.Request, relPath string) {
	rc := http.NewResponseController(w)
	reqHeaders := skir.HeadersFromHttpHeader(r.Header)
	respHeaders := skir.NewHeaders()
	respTrailers := skir.NewHeaders()

	// Negotiate inbound & outbound compression.
	reqEncName := strings.TrimSpace(r.Header.Get("skir-encoding"))
	reqCodec, ok := s.codecs.get(reqEncName)
	if !ok {
		s.writePreStreamError(w, skir.NewRpcError(
			skir.RpcErrorCodeUnimplemented,
			fmt.Sprintf("unsupported request compression encoding: %q", reqEncName),
		), respHeaders)
		return
	}
	respCodec := s.codecs.negotiateResponseCodec(s.opts.ResponseCompression, r.Header.Get("skir-accept-encoding"))

	// Parse method route: /{urlEncodedMethodName}:{methodNumber}
	trimmed := strings.TrimPrefix(relPath, "/")
	entry, routeErr := s.resolveFramedMethod(trimmed)
	if routeErr != nil {
		s.writePreStreamError(w, routeErr, respHeaders)
		return
	}

	// Parse skir-timeout deadline.
	callCtx := r.Context()
	var cancel context.CancelFunc
	var deadline time.Time
	hasDeadline := false
	if rawTimeout := r.Header.Get("skir-timeout"); rawTimeout != "" {
		if d, ok := ParseTimeoutHeader(rawTimeout); ok {
			deadline = time.Now().Add(d)
			hasDeadline = true
			callCtx, cancel = context.WithDeadline(callCtx, deadline)
			defer cancel()
		}
	}

	var peerCert *x509.Certificate
	if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 {
		peerCert = r.TLS.PeerCertificates[0]
	}

	var headersFlushed bool
	var writeMu sync.Mutex
	flushHeadersLocked := func() {
		if headersFlushed {
			return
		}
		headersFlushed = true
		for _, e := range filterUserHeaders(respHeaders).Entries() {
			w.Header().Add(e.Key, e.Value)
		}
		w.Header().Set("Content-Type", ContentTypeSkir)
		if respCodec.Name() != "identity" {
			w.Header().Set("skir-encoding", respCodec.Name())
		}
		if acceptEnc := s.codecs.acceptEncodingHeader(); acceptEnc != "" {
			w.Header().Set("skir-accept-encoding", acceptEnc)
		}
		w.WriteHeader(http.StatusOK)
		_ = rc.Flush()
	}

	callContext := &ServerCallContext[AuthMeta]{
		ctx:                callCtx,
		Method:             entry.method,
		RequestHeaders:     filterUserHeaders(reqHeaders),
		ResponseHeaders:    &respHeaders,
		ResponseTrailers:   &respTrailers,
		Peer:               r.RemoteAddr,
		Authority:          r.Host,
		Protocol:           "framed",
		TlsPeerCertificate: peerCert,
		deadline:           deadline,
		hasDeadline:        hasDeadline,
		flushHeadersFunc: func() {
			writeMu.Lock()
			defer writeMu.Unlock()
			flushHeadersLocked()
		},
	}

	// Extract auth metadata if configured.
	if s.opts.AuthExtractor != nil {
		auth, err := s.opts.AuthExtractor(callCtx, callContext.RequestHeaders.Clone(), peerCert)
		if err != nil {
			rpcErr := s.normalizeHandlerError(err, entry.method, callContext)
			s.writeFramedError(w, rc, &writeMu, flushHeadersLocked, respCodec, rpcErr, &respTrailers)
			return
		}
		callContext.Auth = auth
	}

	// Build inbound request reader backed by FrameReader over r.Body.
	fr := NewFrameReader(r.Body, reqCodec, s.opts.MaxReceiveMessageBytes)
	reqReader := &StreamReader[any]{
		recv: func() (any, error) {
			for {
				if err := callCtx.Err(); err != nil {
					return nil, contextToRpcError(err)
				}
				frame, err := fr.Next()
				if err == io.EOF {
					return nil, io.EOF
				}
				if err != nil {
					if callCtx.Err() != nil {
						return nil, contextToRpcError(callCtx.Err())
					}
					return nil, err
				}
				if frame.IsEndStream {
					return nil, io.EOF
				}
				msg, decErr := entry.decodeReq(frame.Payload, s.opts.KeepUnrecognizedValues, s.opts.MaxNestingDepth)
				if decErr != nil {
					return nil, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "failed to decode request: "+decErr.Error()).WithCause(decErr)
				}
				return msg, nil
			}
		},
	}

	// Build outbound response writer.
	respWriter := &ServerStreamWriter[any]{
		send: func(val any) error {
			if err := callCtx.Err(); err != nil {
				return contextToRpcError(err)
			}
			payload, err := entry.encodeResBin(val)
			if err != nil {
				return err
			}
			frame, err := EncodeMessageFrame(payload, FrameEncodeOptions{
				Codec:               respCodec,
				MinCompressionBytes: s.opts.MinCompressionBytes,
				MaxSendMessageBytes: s.opts.MaxSendMessageBytes,
			})
			if err != nil {
				return err
			}
			writeMu.Lock()
			defer writeMu.Unlock()
			flushHeadersLocked()
			if _, err := w.Write(frame); err != nil {
				return err
			}
			_ = rc.Flush()
			return nil
		},
	}

	// Execute interceptor chain + handler.
	s.methodsMu.RLock()
	interceptors := append([]ServerInterceptor[AuthMeta](nil), s.interceptors...)
	s.methodsMu.RUnlock()

	callErr := s.runInterceptorChain(interceptors, entry, callContext, reqReader, respWriter)

	// Write terminal 0x02 End-Of-Stream frame.
	if callErr != nil {
		rpcErr := s.normalizeHandlerError(callErr, entry.method, callContext)
		s.writeFramedError(w, rc, &writeMu, flushHeadersLocked, respCodec, rpcErr, &respTrailers)
		return
	}
	if err := callCtx.Err(); err != nil {
		rpcErr := contextToRpcError(err)
		s.writeFramedError(w, rc, &writeMu, flushHeadersLocked, respCodec, rpcErr, &respTrailers)
		return
	}

	eosFrame, err := EncodeEndStreamFrame(EndStreamEnvelope{
		Code:     0,
		Trailers: respTrailers,
	}, FrameEncodeOptions{
		Codec:               respCodec,
		MinCompressionBytes: s.opts.MinCompressionBytes,
		MaxSendMessageBytes: s.opts.MaxSendMessageBytes,
	})
	if err != nil {
		return
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	flushHeadersLocked()
	_, _ = w.Write(eosFrame)
	_ = rc.Flush()
}

func (s *RpcServer[AuthMeta]) writeFramedError(
	w http.ResponseWriter,
	rc *http.ResponseController,
	writeMu *sync.Mutex,
	flushHeadersLocked func(),
	respCodec CompressionCodec,
	rpcErr *skir.RpcError,
	respTrailers *skir.Headers,
) {
	mergedTrailers := respTrailers.MergedWith(rpcErr.Headers)
	eosFrame, err := EncodeEndStreamFrame(EndStreamEnvelope{
		Code:     rpcErr.Code.WireNumber(),
		Message:  rpcErr.Message,
		Details:  rpcErr.RawDetails(),
		Trailers: mergedTrailers,
	}, FrameEncodeOptions{
		Codec:               respCodec,
		MinCompressionBytes: s.opts.MinCompressionBytes,
		MaxSendMessageBytes: s.opts.MaxSendMessageBytes,
	})
	if err != nil {
		return
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	flushHeadersLocked()
	_, _ = w.Write(eosFrame)
	_ = rc.Flush()
}

func (s *RpcServer[AuthMeta]) writePreStreamError(w http.ResponseWriter, rpcErr *skir.RpcError, respHeaders skir.Headers) {
	for _, e := range filterUserHeaders(respHeaders).Entries() {
		w.Header().Add(e.Key, e.Value)
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("skir-status", strconv.Itoa(rpcErr.Code.WireNumber()))
	if rpcErr.Message != "" {
		w.Header().Set("skir-message", url.PathEscape(rpcErr.Message))
	}
	if raw := rpcErr.RawDetails(); len(raw) > 0 {
		w.Header().Set("skir-error-details-bin", skir.EncodeErrorDetailsBase64(raw))
	}
	w.WriteHeader(rpcErr.Code.HttpStatus())
	fmt.Fprint(w, rpcErr.Message)
}

func (s *RpcServer[AuthMeta]) resolveFramedMethod(segment string) (*registeredMethod[AuthMeta], *skir.RpcError) {
	if segment == "" {
		return nil, skir.NewRpcError(skir.RpcErrorCodeUnimplemented, "missing method route")
	}
	decoded, err := url.PathUnescape(segment)
	if err != nil {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "invalid URL-encoded method path")
	}
	idx := strings.LastIndex(decoded, ":")
	s.methodsMu.RLock()
	defer s.methodsMu.RUnlock()

	if idx >= 0 {
		numStr := decoded[idx+1:]
		if numStr != "" {
			num, convErr := strconv.ParseInt(numStr, 10, 64)
			if convErr != nil {
				return nil, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "invalid method number in path")
			}
			entry := s.byNumber[num]
			if entry == nil {
				return nil, skir.NewRpcError(skir.RpcErrorCodeUnimplemented, fmt.Sprintf("method not found: %s", decoded))
			}
			return entry, nil
		}
		name := decoded[:idx]
		return s.lookupByNameLocked(name)
	}
	return s.lookupByNameLocked(decoded)
}

func (s *RpcServer[AuthMeta]) lookupByNameLocked(name string) (*registeredMethod[AuthMeta], *skir.RpcError) {
	list := s.byName[name]
	if len(list) == 0 {
		return nil, skir.NewRpcError(skir.RpcErrorCodeUnimplemented, fmt.Sprintf("method not found: %s", name))
	}
	if len(list) > 1 {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, fmt.Sprintf("ambiguous method name: %s", name))
	}
	return list[0], nil
}

func (s *RpcServer[AuthMeta]) runInterceptorChain(
	interceptors []ServerInterceptor[AuthMeta],
	entry *registeredMethod[AuthMeta],
	ctx *ServerCallContext[AuthMeta],
	requests *StreamReader[any],
	writer *ServerStreamWriter[any],
) (retErr error) {
	defer func() {
		if r := recover(); r != nil {
			retErr = fmt.Errorf("panic in handler %s: %v", entry.method.Name(), r)
		}
	}()

	var dispatch func(idx int, reqs *StreamReader[any], w *ServerStreamWriter[any]) error
	dispatch = func(idx int, reqs *StreamReader[any], w *ServerStreamWriter[any]) error {
		if idx >= len(interceptors) {
			return entry.invokeTyped(reqs, w, ctx)
		}
		ic := interceptors[idx]
		return ic(
			&ServerInterceptCall[AuthMeta]{Context: ctx, Requests: reqs},
			w,
			func(nextReqs *StreamReader[any], nextW *ServerStreamWriter[any]) error {
				if nextReqs == nil {
					nextReqs = reqs
				}
				if nextW == nil {
					nextW = w
				}
				return dispatch(idx+1, nextReqs, nextW)
			},
		)
	}
	return dispatch(0, requests, writer)
}

func (s *RpcServer[AuthMeta]) normalizeHandlerError(err error, method skir.AnyMethod, ctx *ServerCallContext[AuthMeta]) *skir.RpcError {
	info := ServerErrorInfo[AuthMeta]{
		Err:     err,
		Method:  method,
		Context: ctx,
	}
	s.opts.ErrorLogger(info)

	var rpcErr *skir.RpcError
	if errors.As(err, &rpcErr) {
		if rpcErr.Code == "" {
			if rpcErr.StatusCode != 0 {
				rpcErr.Code = skir.RpcErrorCodeFromHttpStatus(rpcErr.StatusCode)
			} else {
				rpcErr.Code = skir.RpcErrorCodeInternal
			}
		}
		if rpcErr.StatusCode == 0 {
			rpcErr.StatusCode = rpcErr.Code.HttpStatus()
		}
		return rpcErr
	}

	var svcErr *skir.ServiceError
	if errors.As(err, &svcErr) {
		code := skir.RpcErrorCodeFromHttpStatus(int(svcErr.StatusCode))
		msg := svcErr.Message
		if msg == "" {
			msg = http.StatusText(int(svcErr.StatusCode))
		}
		return &skir.RpcError{
			Code:       code,
			StatusCode: int(svcErr.StatusCode),
			Message:    msg,
		}
	}

	if errors.Is(err, context.DeadlineExceeded) {
		return skir.NewRpcError(skir.RpcErrorCodeDeadlineExceeded, "deadline exceeded")
	}
	if errors.Is(err, context.Canceled) {
		return skir.NewRpcError(skir.RpcErrorCodeCancelled, "call cancelled")
	}

	msg := "server error"
	if s.opts.CanSendUnknownErrorMessage(info) {
		msg = "server error: " + err.Error()
	}
	return skir.NewRpcError(skir.RpcErrorCodeInternal, msg)
}

// ─────────────────────────────────────────────────────────────────────────────
// Simple HTTP/1.1 Unary Protocol (?studio, ?list, GET/POST colon & JSON)
// ─────────────────────────────────────────────────────────────────────────────

func (s *RpcServer[AuthMeta]) serveSimpleUnary(w http.ResponseWriter, r *http.Request) {
	var body string
	if r.Method == http.MethodGet {
		decoded, err := url.PathUnescape(r.URL.RawQuery)
		if err != nil {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, "bad request: invalid query string encoding")
			return
		}
		body = decoded
	} else {
		if r.ContentLength > int64(s.opts.MaxReceiveMessageBytes) {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(http.StatusRequestEntityTooLarge)
			fmt.Fprint(w, "request body exceeds maximum size")
			return
		}
		b, err := io.ReadAll(io.LimitReader(r.Body, int64(s.opts.MaxReceiveMessageBytes)+1))
		if err != nil {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(http.StatusInternalServerError)
			fmt.Fprint(w, "server error")
			return
		}
		if len(b) > s.opts.MaxReceiveMessageBytes {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(http.StatusRequestEntityTooLarge)
			fmt.Fprint(w, "request body exceeds maximum size")
			return
		}
		body = string(b)
	}

	switch body {
	case "", "studio":
		if !s.exposeSchema {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(http.StatusNotFound)
			fmt.Fprint(w, "not found")
			return
		}
		s.serveStudio(w)
		return
	case "list":
		if !s.exposeSchema {
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			w.WriteHeader(http.StatusNotFound)
			fmt.Fprint(w, "not found")
			return
		}
		s.serveList(w)
		return
	}

	trimmed := strings.TrimSpace(body)
	var entry *registeredMethod[AuthMeta]
	var reqJson string
	var readable bool
	var parseErr string

	if strings.HasPrefix(trimmed, "{") {
		entry, reqJson, parseErr = s.parseSimpleJsonRequest(trimmed)
		readable = true
	} else {
		entry, reqJson, readable, parseErr = s.parseSimpleColonRequest(body)
	}

	if parseErr != "" {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusBadRequest)
		fmt.Fprint(w, parseErr)
		return
	}
	if entry.method.RequestStream() || entry.method.ResponseStream() {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusBadRequest)
		fmt.Fprintf(w, "bad request: method %s requires framed streaming protocol", entry.method.Name())
		return
	}

	reqHeaders := skir.HeadersFromHttpHeader(r.Header)
	respHeaders := skir.NewHeaders()
	respTrailers := skir.NewHeaders()

	var peerCert *x509.Certificate
	if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 {
		peerCert = r.TLS.PeerCertificates[0]
	}

	callContext := &ServerCallContext[AuthMeta]{
		ctx:                r.Context(),
		Method:             entry.method,
		RequestHeaders:     filterUserHeaders(reqHeaders),
		ResponseHeaders:    &respHeaders,
		ResponseTrailers:   &respTrailers,
		Peer:               r.RemoteAddr,
		Authority:          r.Host,
		Protocol:           "simple",
		TlsPeerCertificate: peerCert,
	}

	if s.opts.AuthExtractor != nil {
		auth, err := s.opts.AuthExtractor(r.Context(), callContext.RequestHeaders.Clone(), peerCert)
		if err != nil {
			rpcErr := s.normalizeHandlerError(err, entry.method, callContext)
			s.writePreStreamError(w, rpcErr, respHeaders.MergedWith(rpcErr.Headers))
			return
		}
		callContext.Auth = auth
	}

	reqVal, decErr := entry.decodeReq([]byte(reqJson), s.opts.KeepUnrecognizedValues, s.opts.MaxNestingDepth)
	if decErr != nil {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusBadRequest)
		fmt.Fprint(w, "bad request: invalid request: "+decErr.Error())
		return
	}

	sent := false
	reqReader := &StreamReader[any]{
		recv: func() (any, error) {
			if sent {
				return nil, io.EOF
			}
			sent = true
			return reqVal, nil
		},
	}

	var responseVal any
	hasResponse := false
	respWriter := &ServerStreamWriter[any]{
		send: func(val any) error {
			responseVal = val
			hasResponse = true
			return nil
		},
	}

	s.methodsMu.RLock()
	interceptors := append([]ServerInterceptor[AuthMeta](nil), s.interceptors...)
	s.methodsMu.RUnlock()

	callErr := s.runInterceptorChain(interceptors, entry, callContext, reqReader, respWriter)
	if callErr != nil {
		rpcErr := s.normalizeHandlerError(callErr, entry.method, callContext)
		s.writePreStreamError(w, rpcErr, respHeaders.MergedWith(rpcErr.Headers))
		return
	}
	if !hasResponse {
		s.writePreStreamError(w, skir.NewRpcError(skir.RpcErrorCodeInternal, "handler produced no response"), respHeaders)
		return
	}

	outBytes, encErr := entry.encodeResJson(responseVal, readable)
	if encErr != nil {
		rpcErr := s.normalizeHandlerError(encErr, entry.method, callContext)
		s.writePreStreamError(w, rpcErr, respHeaders)
		return
	}

	for _, e := range filterUserHeaders(respHeaders).Entries() {
		w.Header().Add(e.Key, e.Value)
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(outBytes)
}

func (s *RpcServer[AuthMeta]) parseSimpleJsonRequest(body string) (*registeredMethod[AuthMeta], string, string) {
	if s.opts.MaxNestingDepth > 0 {
		if err := checkJsonDepth(body, s.opts.MaxNestingDepth+1); err != nil {
			return nil, "", "bad request: " + err.Error()
		}
	}
	v, err := fastjson.Parse(body)
	if err != nil {
		return nil, "", "bad request: invalid JSON"
	}
	methodVal := v.Get("method")
	if methodVal == nil {
		return nil, "", "bad request: missing 'method' field in JSON"
	}

	s.methodsMu.RLock()
	defer s.methodsMu.RUnlock()

	var entry *registeredMethod[AuthMeta]
	switch methodVal.Type() {
	case fastjson.TypeNumber:
		num, numErr := methodVal.Int64()
		if numErr != nil {
			return nil, "", "bad request: 'method' number is invalid"
		}
		entry = s.byNumber[num]
		if entry == nil {
			return nil, "", fmt.Sprintf("bad request: method not found: %d", num)
		}
	case fastjson.TypeString:
		mb, _ := methodVal.StringBytes()
		name := string(mb)
		list := s.byName[name]
		if len(list) == 0 {
			return nil, "", "bad request: method not found: " + name
		}
		if len(list) > 1 {
			return nil, "", "bad request: ambiguous method name: " + name
		}
		entry = list[0]
	default:
		return nil, "", "bad request: 'method' field must be a string or integer"
	}

	reqVal := v.Get("request")
	if reqVal == nil {
		return nil, "", "bad request: missing 'request' field in JSON"
	}
	return entry, string(reqVal.MarshalTo(nil)), ""
}

func (s *RpcServer[AuthMeta]) parseSimpleColonRequest(body string) (*registeredMethod[AuthMeta], string, bool, string) {
	parts := strings.SplitN(body, ":", 4)
	if len(parts) != 4 {
		return nil, "", false, "bad request: invalid request format"
	}
	nameStr, numberStr, format, requestJson := parts[0], parts[1], parts[2], parts[3]

	s.methodsMu.RLock()
	defer s.methodsMu.RUnlock()

	var entry *registeredMethod[AuthMeta]
	if numberStr == "" {
		list := s.byName[nameStr]
		if len(list) == 0 {
			return nil, "", false, "bad request: method not found: " + nameStr
		}
		if len(list) > 1 {
			return nil, "", false, "bad request: ambiguous method name: " + nameStr
		}
		entry = list[0]
	} else {
		num, convErr := strconv.ParseInt(numberStr, 10, 64)
		if convErr != nil {
			return nil, "", false, "bad request: can't parse method number"
		}
		entry = s.byNumber[num]
		if entry == nil {
			return nil, "", false, fmt.Sprintf("bad request: method not found: %s; number: %d", nameStr, num)
		}
	}

	if requestJson == "" {
		requestJson = "{}"
	}
	return entry, requestJson, format == "readable", ""
}

func (s *RpcServer[AuthMeta]) serveList(w http.ResponseWriter) {
	s.methodsMu.RLock()
	entries := append([]*registeredMethod[AuthMeta](nil), s.methodOrder...)
	s.methodsMu.RUnlock()

	var sb strings.Builder
	sb.WriteString(`{"methods": [`)
	for i, e := range entries {
		if i > 0 {
			sb.WriteByte(',')
		}
		sb.WriteString("\n  {\"method\":")
		sb.WriteString(strconv.Quote(e.method.Name()))
		sb.WriteString(",\"number\":")
		sb.WriteString(strconv.FormatInt(e.method.Number(), 10))
		sb.WriteString(",\"request\":")
		sb.WriteString(e.method.RequestTypeDescriptor().AsJson())
		sb.WriteString(",\"response\":")
		sb.WriteString(e.method.ResponseTypeDescriptor().AsJson())
		sb.WriteString(",\"requestStream\":")
		sb.WriteString(strconv.FormatBool(e.method.RequestStream()))
		sb.WriteString(",\"responseStream\":")
		sb.WriteString(strconv.FormatBool(e.method.ResponseStream()))
		if e.method.Doc() != "" {
			sb.WriteString(",\"doc\":")
			sb.WriteString(strconv.Quote(e.method.Doc()))
		}
		sb.WriteByte('}')
	}
	if len(entries) > 0 {
		sb.WriteByte('\n')
	}
	sb.WriteString("]}")

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	fmt.Fprint(w, sb.String())
}

const studioHtmlTemplate = `<!DOCTYPE html>
<html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="data:image/svg+xml,<svg xmlns=%%22http://www.w3.org/2000/svg%%22 viewBox=%%220 0 100 100%%22><text y=%%22.9em%%22 font-size=%%2290%%22>🐙</text></svg>">
    <script src="%s"></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>
`

func (s *RpcServer[AuthMeta]) serveStudio(w http.ResponseWriter) {
	escaped := strings.ReplaceAll(s.opts.StudioAppJsUrl, "&", "&amp;")
	escaped = strings.ReplaceAll(escaped, `"`, "&#34;")
	escaped = strings.ReplaceAll(escaped, "<", "&lt;")
	escaped = strings.ReplaceAll(escaped, ">", "&gt;")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	fmt.Fprintf(w, studioHtmlTemplate, escaped)
}

func checkJsonDepth(jsonCode string, maxNestingDepth int) error {
	depth := 0
	inString := false
	escaped := false
	for i := 0; i < len(jsonCode); i++ {
		ch := jsonCode[i]
		if inString {
			if escaped {
				escaped = false
			} else if ch == '\\' {
				escaped = true
			} else if ch == '"' {
				inString = false
			}
		} else {
			switch ch {
			case '"':
				inString = true
			case '[', '{':
				depth++
				if depth > maxNestingDepth {
					return fmt.Errorf("skir: maximum JSON nesting depth %d exceeded", maxNestingDepth)
				}
			case ']', '}':
				depth--
				if depth < 0 {
					return fmt.Errorf("skir: unmatched JSON closing delimiter")
				}
			}
		}
	}
	if inString || depth != 0 {
		return fmt.Errorf("skir: unterminated JSON string or container")
	}
	return nil
}
