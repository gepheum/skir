package skirrpc

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"iter"
	"math/rand/v2"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	skir "github.com/gepheum/skir-go-client"
)

// ParentCallContext is implemented by [*ServerCallContext] so downstream calls
// made from inside a server handler automatically inherit both the remaining
// deadline budget and cooperative cancellation via [CallOptions.ParentContext].
type ParentCallContext interface {
	Context() context.Context
	Deadline() (time.Time, bool)
}

// RetryPolicy configures opt-in automatic retries for unary RPCs.
//
// When a non-nil *RetryPolicy is provided, zero-valued fields automatically
// take canonical defaults:
//   - MaxAttempts: 3
//   - InitialBackoff: 100ms
//   - MaxBackoff: 5s
//   - BackoffMultiplier: 2.0
//   - Jitter: 0.2 (+/-20%)
//   - RetryableCodes: [skir.RpcErrorCodeUnavailable]
type RetryPolicy struct {
	MaxAttempts       int
	InitialBackoff    time.Duration
	MaxBackoff        time.Duration
	BackoffMultiplier float64
	Jitter            float64
	RetryableCodes    []skir.RpcErrorCode
}

func (rp *RetryPolicy) normalized() RetryPolicy {
	out := *rp
	if out.MaxAttempts <= 0 {
		out.MaxAttempts = 3
	}
	if out.InitialBackoff <= 0 {
		out.InitialBackoff = 100 * time.Millisecond
	}
	if out.MaxBackoff <= 0 {
		out.MaxBackoff = 5 * time.Second
	}
	if out.BackoffMultiplier <= 0 {
		out.BackoffMultiplier = 2.0
	}
	if out.Jitter == 0 {
		out.Jitter = 0.2
	}
	if len(out.RetryableCodes) == 0 {
		out.RetryableCodes = []skir.RpcErrorCode{skir.RpcErrorCodeUnavailable}
	}
	return out
}

func (rp RetryPolicy) isRetryable(code skir.RpcErrorCode) bool {
	for _, c := range rp.RetryableCodes {
		if c == code {
			return true
		}
	}
	return false
}

// ClientInterceptCall carries metadata about an outgoing RPC passed to a
// [ClientInterceptor]. Interceptors may mutate Headers via Set/Append or
// WithHeader/WithHeaders before invoking next.
type ClientInterceptCall struct {
	Context context.Context
	Method  skir.AnyMethod
	Headers skir.Headers
}

// WithHeader sets a header on call and returns call for chaining.
func (c *ClientInterceptCall) WithHeader(key, value string) *ClientInterceptCall {
	c.Headers.Set(key, value)
	return c
}

// WithHeaders overrides matching headers on call and returns call for chaining.
func (c *ClientInterceptCall) WithHeaders(headers skir.Headers) *ClientInterceptCall {
	c.Headers = c.Headers.OverriddenWith(headers)
	return c
}

// ClientInterceptor wraps outgoing RPCs on [StreamingRpcClient].
// It executes before the transport call and can inspect/modify headers, log
// timing, or wrap errors.
type ClientInterceptor func(
	call *ClientInterceptCall,
	next func(call *ClientInterceptCall) error,
) error

// StreamingRpcClientOptions configures a [StreamingRpcClient].
type StreamingRpcClientOptions struct {
	// DefaultHeaders are sent on every outgoing RPC. Per-call headers override
	// matching keys.
	DefaultHeaders skir.Headers

	// DefaultTimeout is applied when a call does not specify a stricter timeout
	// or deadline.
	DefaultTimeout time.Duration

	// KeepUnrecognizedValues controls whether to keep unrecognized values when
	// deserializing responses. Defaults to true.
	KeepUnrecognizedValues *bool

	// RequestCompression sets the default outbound compression codec (e.g.
	// "gzip", "deflate"). Defaults to "identity".
	RequestCompression string

	// MinCompressionBytes is the minimum uncompressed frame size before
	// compression is applied. Defaults to 256.
	MinCompressionBytes int

	// MaxReceiveMessageBytes is the maximum uncompressed inbound message size
	// in bytes. Defaults to 4 MiB.
	MaxReceiveMessageBytes int

	// MaxSendMessageBytes is the maximum uncompressed outbound message size in
	// bytes. Defaults to 4 MiB.
	MaxSendMessageBytes int

	// CompressionCodecs registers custom compression codecs in addition to the
	// built-in gzip and deflate codecs.
	CompressionCodecs []CompressionCodec

	// LoadBalancingPolicy selects "round_robin" (default) or "pick_first".
	LoadBalancingPolicy LoadBalancingPolicy

	// DnsResolver overrides DNS resolution for dns:/// and dns+https:/// targets.
	DnsResolver DnsResolver

	// DnsRefreshInterval controls periodic background DNS re-resolution.
	// Defaults to 30s.
	DnsRefreshInterval time.Duration

	// MaxSessionsPerEndpoint controls HTTP/2 session scaling per endpoint.
	// Defaults to 4.
	MaxSessionsPerEndpoint int

	// WaitForReady waits with exponential backoff if the backend is temporarily
	// unreachable until connected, deadline expiry, or cancellation.
	WaitForReady bool

	// KeepaliveInterval sets HTTP/2 PING keepalive interval if > 0.
	KeepaliveInterval time.Duration

	// KeepaliveTimeout sets HTTP/2 PING response timeout. Defaults to 5s.
	KeepaliveTimeout time.Duration

	// RetryPolicy enables opt-in automatic retries for unary RPCs.
	RetryPolicy *RetryPolicy

	// Tls configures TLS and optional mutual TLS (mTLS).
	Tls *TlsClientOptions
}

// CallOptions configures a single outgoing RPC on [StreamingRpcClient].
type CallOptions struct {
	// Headers overrides matching DefaultHeaders for this call.
	Headers skir.Headers
	// Timeout sets a relative timeout for this call.
	Timeout time.Duration
	// Deadline sets an absolute deadline for this call.
	Deadline time.Time
	// ParentContext links this outgoing call to an incoming server call,
	// propagating min(callDeadline, parentDeadline) and cancellation.
	ParentContext ParentCallContext
	// RequestCompression overrides the client's RequestCompression for this call.
	RequestCompression string
	// WaitForReady overrides the client's WaitForReady setting for this call.
	WaitForReady *bool
	// RetryPolicy overrides the client's unary RetryPolicy for this call.
	RetryPolicy *RetryPolicy
	// OnHeaders is called with the server's initial response headers as soon as
	// they arrive.
	OnHeaders func(skir.Headers)
	// OnTrailers is called with the server's trailing headers when the stream ends.
	OnTrailers func(skir.Headers)
}

// StreamingRpcClient is a multiplexed HTTP/2 (h2 & cleartext h2c) SkirRPC
// client supporting all 4 RPC modes (unary, response-streaming,
// request-streaming, bidirectional-streaming), connection pooling, dns:///
// load balancing, waitForReady, PING keepalives, unary retries, per-message
// compression, TLS/mTLS, and interceptors.
type StreamingRpcClient struct {
	opts                   StreamingRpcClientOptions
	keepUnrecognizedValues bool
	codecs                 *codecRegistry
	pool                   *endpointPool

	icMu         sync.RWMutex
	interceptors []ClientInterceptor
}

// NewStreamingRpcClient creates a [StreamingRpcClient] targeting a single URL
// or DNS URI (e.g. "http://127.0.0.1:8787/myapi", "https://api.example.com",
// "dns:///svc.default.svc.cluster.local:8787/myapi", or "dns+https:///...").
func NewStreamingRpcClient(target string, opts ...StreamingRpcClientOptions) (*StreamingRpcClient, error) {
	var o StreamingRpcClientOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	return NewStreamingRpcClientWithEndpoints([]string{target}, o)
}

// NewStreamingRpcClientWithEndpoints creates a [StreamingRpcClient] load-balancing
// across multiple static endpoint URLs or DNS targets.
func NewStreamingRpcClientWithEndpoints(targets []string, opts StreamingRpcClientOptions) (*StreamingRpcClient, error) {
	if opts.MinCompressionBytes <= 0 {
		opts.MinCompressionBytes = DefaultMinCompressionBytes
	}
	if opts.MaxReceiveMessageBytes <= 0 {
		opts.MaxReceiveMessageBytes = DefaultMaxMessageBytes
	}
	if opts.MaxSendMessageBytes <= 0 {
		opts.MaxSendMessageBytes = DefaultMaxMessageBytes
	}
	if opts.KeepaliveTimeout <= 0 {
		opts.KeepaliveTimeout = 5 * time.Second
	}
	keepUnrecognized := true
	if opts.KeepUnrecognizedValues != nil {
		keepUnrecognized = *opts.KeepUnrecognizedValues
	}

	pool, err := newEndpointPool(
		targets,
		opts.LoadBalancingPolicy,
		opts.DnsResolver,
		opts.DnsRefreshInterval,
		opts.MaxSessionsPerEndpoint,
		opts.Tls,
		opts.KeepaliveInterval,
		opts.KeepaliveTimeout,
	)
	if err != nil {
		return nil, err
	}

	return &StreamingRpcClient{
		opts:                   opts,
		keepUnrecognizedValues: keepUnrecognized,
		codecs:                 newCodecRegistry(opts.CompressionCodecs),
		pool:                   pool,
	}, nil
}

// Use registers a [ClientInterceptor] on the client. Interceptors execute in
// registration order.
func (c *StreamingRpcClient) Use(interceptor ClientInterceptor) *StreamingRpcClient {
	if interceptor != nil {
		c.icMu.Lock()
		c.interceptors = append(c.interceptors, interceptor)
		c.icMu.Unlock()
	}
	return c
}

// Connect pre-warms TCP connectivity (and triggers initial DNS resolution for
// dns:/// targets).
func (c *StreamingRpcClient) Connect(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	return c.pool.connect(ctx)
}

// Close closes all pooled connections and stops background DNS refresh.
func (c *StreamingRpcClient) Close() error {
	c.pool.close()
	return nil
}

// CheckHealth invokes the built-in unary health check (skir.health.Check, -1)
// for service ("" for overall server health).
func (c *StreamingRpcClient) CheckHealth(ctx context.Context, service string, opts ...CallOptions) (ServingStatus, error) {
	res, err := InvokeRemote(ctx, c, HealthCheckMethod, service, opts...)
	if err != nil {
		return "", err
	}
	return ServingStatus(res), nil
}

// WatchHealth invokes the built-in streaming health watch (skir.health.Watch, -2)
// for service and returns a [ServerStreamingCall] emitting [ServingStatus] updates.
func (c *StreamingRpcClient) WatchHealth(ctx context.Context, service string, opts ...CallOptions) (*ServerStreamingCall[ServingStatus], error) {
	rawStream, err := InvokeServerStream(ctx, c, HealthWatchMethod, service, opts...)
	if err != nil {
		return nil, err
	}
	return &ServerStreamingCall[ServingStatus]{
		base: rawStream.base,
		decode: func(payload []byte) (ServingStatus, error) {
			s, decErr := skir.StringSerializer().FromBytes(payload)
			return ServingStatus(s), decErr
		},
	}, nil
}

// ─────────────────────────────────────────────────────────────────────────────
// Call Context & Deadline Resolution
// ─────────────────────────────────────────────────────────────────────────────

func (c *StreamingRpcClient) resolveCallContext(
	ctx context.Context,
	co CallOptions,
) (context.Context, context.CancelFunc, time.Time, bool, error) {
	if ctx == nil {
		ctx = context.Background()
	}

	var effectiveDeadline time.Time
	hasDeadline := false

	// Inherit parent context deadline & cancellation.
	var parentCtx context.Context
	if co.ParentContext != nil {
		parentCtx = co.ParentContext.Context()
		if pd, ok := co.ParentContext.Deadline(); ok {
			effectiveDeadline = pd
			hasDeadline = true
		}
	}
	if cd, ok := ctx.Deadline(); ok {
		if !hasDeadline || cd.Before(effectiveDeadline) {
			effectiveDeadline = cd
			hasDeadline = true
		}
	}
	if !co.Deadline.IsZero() {
		if !hasDeadline || co.Deadline.Before(effectiveDeadline) {
			effectiveDeadline = co.Deadline
			hasDeadline = true
		}
	}
	if co.Timeout > 0 {
		d := time.Now().Add(co.Timeout)
		if !hasDeadline || d.Before(effectiveDeadline) {
			effectiveDeadline = d
			hasDeadline = true
		}
	} else if !hasDeadline && c.opts.DefaultTimeout > 0 {
		effectiveDeadline = time.Now().Add(c.opts.DefaultTimeout)
		hasDeadline = true
	}

	if hasDeadline && !effectiveDeadline.After(time.Now()) {
		return nil, nil, effectiveDeadline, true, skir.NewRpcError(skir.RpcErrorCodeDeadlineExceeded, "deadline exceeded before call started")
	}

	var callCtx context.Context
	var cancel context.CancelFunc
	if hasDeadline {
		callCtx, cancel = context.WithDeadline(ctx, effectiveDeadline)
	} else {
		callCtx, cancel = context.WithCancel(ctx)
	}

	// Link parentCtx cancellation to callCtx.
	if parentCtx != nil {
		if err := parentCtx.Err(); err != nil {
			cancel()
			return nil, nil, effectiveDeadline, hasDeadline, contextToRpcError(err)
		}
		stop := context.AfterFunc(parentCtx, func() {
			cancel()
		})
		origCancel := cancel
		cancel = func() {
			stop()
			origCancel()
		}
	}

	if err := callCtx.Err(); err != nil {
		cancel()
		return nil, nil, effectiveDeadline, hasDeadline, contextToRpcError(err)
	}

	return callCtx, cancel, effectiveDeadline, hasDeadline, nil
}

func (c *StreamingRpcClient) runClientInterceptors(
	call *ClientInterceptCall,
	final func(call *ClientInterceptCall) error,
) error {
	c.icMu.RLock()
	ics := append([]ClientInterceptor(nil), c.interceptors...)
	c.icMu.RUnlock()

	var dispatch func(idx int, icCall *ClientInterceptCall) error
	dispatch = func(idx int, icCall *ClientInterceptCall) error {
		if idx >= len(ics) {
			return final(icCall)
		}
		return ics[idx](icCall, func(nextCall *ClientInterceptCall) error {
			if nextCall == nil {
				nextCall = icCall
			}
			return dispatch(idx+1, nextCall)
		})
	}
	return dispatch(0, call)
}

func (c *StreamingRpcClient) resolveRequestCodec(co CallOptions) (CompressionCodec, error) {
	name := co.RequestCompression
	if name == "" {
		name = c.opts.RequestCompression
	}
	codec, ok := c.codecs.get(name)
	if !ok {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, fmt.Sprintf("unknown request compression codec: %q", name))
	}
	return codec, nil
}

func (c *StreamingRpcClient) resolveWaitForReady(co CallOptions) bool {
	if co.WaitForReady != nil {
		return *co.WaitForReady
	}
	return c.opts.WaitForReady
}

// ─────────────────────────────────────────────────────────────────────────────
// Mode 1: Unary RPC (with opt-in RetryPolicy)
// ─────────────────────────────────────────────────────────────────────────────

// InvokeRemote executes a unary SkirRPC call over HTTP/2 framed streaming.
// If a [RetryPolicy] is configured on the client or in opts, transient errors
// matching RetryableCodes are retried automatically with exponential backoff
// and jitter.
func InvokeRemote[Req, Res any](
	ctx context.Context,
	client *StreamingRpcClient,
	method skir.Method[Req, Res],
	req Req,
	opts ...CallOptions,
) (Res, error) {
	var zero Res
	if client == nil {
		return zero, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "StreamingRpcClient must not be nil")
	}
	var co CallOptions
	if len(opts) > 0 {
		co = opts[0]
	}

	reqCodec, err := client.resolveRequestCodec(co)
	if err != nil {
		return zero, err
	}

	callCtx, cancel, deadline, hasDeadline, err := client.resolveCallContext(ctx, co)
	if err != nil {
		return zero, err
	}
	defer cancel()

	// Pre-encode request frame once (reusable across retries).
	reqPayload := method.RequestSerializer().ToBytes(req)
	reqFrame, err := EncodeMessageFrame(reqPayload, FrameEncodeOptions{
		Codec:               reqCodec,
		MinCompressionBytes: client.opts.MinCompressionBytes,
		MaxSendMessageBytes: client.opts.MaxSendMessageBytes,
	})
	if err != nil {
		return zero, err
	}

	var rp *RetryPolicy
	if co.RetryPolicy != nil {
		rp = co.RetryPolicy
	} else {
		rp = client.opts.RetryPolicy
	}

	maxAttempts := 1
	var normPolicy RetryPolicy
	if rp != nil {
		normPolicy = rp.normalized()
		maxAttempts = normPolicy.MaxAttempts
	}

	var result Res
	icCall := &ClientInterceptCall{
		Context: callCtx,
		Method:  method,
		Headers: client.opts.DefaultHeaders.OverriddenWith(co.Headers),
	}

	callErr := client.runClientInterceptors(icCall, func(finalCall *ClientInterceptCall) error {
		var lastErr error
		backoff := normPolicy.InitialBackoff

		for attempt := 1; attempt <= maxAttempts; attempt++ {
			res, attemptErr := doUnaryAttemptGeneric(
				client,
				finalCall.Context,
				method,
				reqFrame,
				reqCodec,
				finalCall.Headers,
				deadline,
				hasDeadline,
				co,
				func(payload []byte) (Res, error) {
					if client.keepUnrecognizedValues {
						return method.ResponseSerializer().FromBytes(payload, skir.KeepUnrecognizedValues{})
					}
					return method.ResponseSerializer().FromBytes(payload)
				},
			)
			if attemptErr == nil {
				result = res
				return nil
			}
			lastErr = attemptErr

			if attempt >= maxAttempts || rp == nil {
				return lastErr
			}
			var rpcErr *skir.RpcError
			if !errors.As(lastErr, &rpcErr) || !normPolicy.isRetryable(rpcErr.Code) {
				return lastErr
			}

			// Sleep with jittered exponential backoff respecting callCtx.
			wait := applyJitter(backoff, normPolicy.Jitter)
			timer := time.NewTimer(wait)
			select {
			case <-finalCall.Context.Done():
				timer.Stop()
				return contextToRpcError(finalCall.Context.Err())
			case <-timer.C:
			}
			backoff = time.Duration(float64(backoff) * normPolicy.BackoffMultiplier)
			if backoff > normPolicy.MaxBackoff {
				backoff = normPolicy.MaxBackoff
			}
		}
		return lastErr
	})

	if callErr != nil {
		return zero, callErr
	}
	return result, nil
}

func applyJitter(d time.Duration, jitter float64) time.Duration {
	if jitter <= 0 {
		return d
	}
	factor := 1.0 + (rand.Float64()*2.0-1.0)*jitter
	if factor < 0 {
		factor = 0
	}
	return time.Duration(float64(d) * factor)
}

func doUnaryAttemptGeneric[Res any](
	c *StreamingRpcClient,
	ctx context.Context,
	method skir.AnyMethod,
	reqFrame []byte,
	reqCodec CompressionCodec,
	headers skir.Headers,
	deadline time.Time,
	hasDeadline bool,
	co CallOptions,
	decode func([]byte) (Res, error),
) (Res, error) {
	var zero Res
	httpResp, err := c.doHTTPWithWaitForReady(ctx, method, headers, reqCodec, deadline, hasDeadline, c.resolveWaitForReady(co), func() io.Reader {
		return bytes.NewReader(reqFrame)
	})
	if err != nil {
		return zero, err
	}
	defer httpResp.Body.Close()

	respHeaders := filterUserHeaders(skir.HeadersFromHttpHeader(httpResp.Header))
	if co.OnHeaders != nil {
		co.OnHeaders(respHeaders.Clone())
	}

	if httpResp.StatusCode != http.StatusOK || !IsFramedContentType(httpResp.Header.Get("Content-Type")) {
		bodyBytes, _ := io.ReadAll(io.LimitReader(httpResp.Body, int64(c.opts.MaxReceiveMessageBytes)))
		return zero, decodeNonFramedError(httpResp, bodyBytes, respHeaders)
	}

	respCodec, ok := c.codecs.get(httpResp.Header.Get("skir-encoding"))
	if !ok {
		return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, fmt.Sprintf("unsupported response compression: %q", httpResp.Header.Get("skir-encoding")))
	}

	fr := NewFrameReader(httpResp.Body, respCodec, c.opts.MaxReceiveMessageBytes)
	var gotMsg bool
	var result Res
	var endEnv *EndStreamEnvelope

	for {
		frame, fErr := fr.Next()
		if fErr == io.EOF {
			break
		}
		if fErr != nil {
			if ctx.Err() != nil {
				return zero, contextToRpcError(ctx.Err())
			}
			return zero, fErr
		}
		if frame.IsEndStream {
			env := frame.EndStream
			endEnv = &env
			if co.OnTrailers != nil {
				co.OnTrailers(env.Trailers.Clone())
			}
			break
		}
		val, decErr := decode(frame.Payload)
		if decErr != nil {
			return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "failed to decode response: "+decErr.Error()).WithCause(decErr)
		}
		result = val
		gotMsg = true
	}

	if endEnv != nil {
		if endEnv.Code != 0 {
			code := skir.RpcErrorCodeFromWireNumber(endEnv.Code)
			return zero, skir.NewRpcError(code, endEnv.Message).
				WithDetail(endEnv.Detail).
				WithHeaders(endEnv.Trailers)
		}
		if !gotMsg {
			return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "server closed unary stream without a response message")
		}
		return result, nil
	}

	// Fallback if server closed stream without 0x02 EOS frame.
	if fallbackErr := decodeStatusHeadersIfError(httpResp.Header, respHeaders); fallbackErr != nil {
		return zero, fallbackErr
	}
	if !gotMsg {
		return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "server closed unary stream without end-of-stream frame")
	}
	return result, nil
}

// ─────────────────────────────────────────────────────────────────────────────
// Mode 2: Response Streaming (Server-Streaming)
// ─────────────────────────────────────────────────────────────────────────────

type baseResponseStream struct {
	ctx        context.Context
	cancel     context.CancelFunc
	readyCh    chan struct{}
	readyErr   error
	respBody   io.ReadCloser
	fr         *FrameReader
	headers    skir.Headers
	trailers   skir.Headers
	onTrailers func(skir.Headers)
	done       bool
	mu         sync.Mutex
}

func (b *baseResponseStream) waitReady() error {
	<-b.readyCh
	return b.readyErr
}

func (b *baseResponseStream) recvRaw() ([]byte, error) {
	if err := b.waitReady(); err != nil {
		return nil, err
	}
	b.mu.Lock()
	if b.done {
		b.mu.Unlock()
		return nil, io.EOF
	}
	b.mu.Unlock()

	frame, err := b.fr.Next()
	if err == io.EOF {
		b.finish()
		return nil, io.EOF
	}
	if err != nil {
		b.finish()
		if b.ctx.Err() != nil {
			return nil, contextToRpcError(b.ctx.Err())
		}
		return nil, err
	}
	if frame.IsEndStream {
		b.mu.Lock()
		b.trailers = frame.EndStream.Trailers.Clone()
		b.done = true
		b.mu.Unlock()
		if b.onTrailers != nil {
			b.onTrailers(frame.EndStream.Trailers.Clone())
		}
		b.finish()
		if frame.EndStream.Code != 0 {
			code := skir.RpcErrorCodeFromWireNumber(frame.EndStream.Code)
			return nil, skir.NewRpcError(code, frame.EndStream.Message).
				WithDetail(frame.EndStream.Detail).
				WithHeaders(frame.EndStream.Trailers)
		}
		return nil, io.EOF
	}
	return frame.Payload, nil
}

func (b *baseResponseStream) finish() {
	b.mu.Lock()
	b.done = true
	body := b.respBody
	b.respBody = nil
	b.mu.Unlock()
	if body != nil {
		_ = body.Close()
	}
}

func (b *baseResponseStream) cancelStream() {
	b.cancel()
	b.finish()
}

// ServerStreamingCall represents an active response-streaming RPC.
// Exiting [ServerStreamingCall.All] early or calling [ServerStreamingCall.Cancel]
// automatically sends HTTP/2 RST_STREAM(CANCEL) to the server.
type ServerStreamingCall[Res any] struct {
	base   *baseResponseStream
	decode func([]byte) (Res, error)
}

// Recv reads the next response message from the stream. Returns [io.EOF] when
// the server finishes cleanly, or an [*skir.RpcError] on error.
func (s *ServerStreamingCall[Res]) Recv() (Res, error) {
	var zero Res
	payload, err := s.base.recvRaw()
	if err != nil {
		return zero, err
	}
	val, decErr := s.decode(payload)
	if decErr != nil {
		s.Cancel()
		return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "failed to decode response: "+decErr.Error()).WithCause(decErr)
	}
	return val, nil
}

// All returns an iterator yielding (message, err) pairs. Breaking out of the
// loop early automatically cancels the underlying HTTP/2 stream!
func (s *ServerStreamingCall[Res]) All() iter.Seq2[Res, error] {
	return func(yield func(Res, error) bool) {
		defer s.Cancel()
		for {
			msg, err := s.Recv()
			if err == io.EOF {
				return
			}
			if err != nil {
				var zero Res
				yield(zero, err)
				return
			}
			if !yield(msg, nil) {
				return
			}
		}
	}
}

// Collect reads all remaining messages from the stream into a slice.
func (s *ServerStreamingCall[Res]) Collect() ([]Res, error) {
	defer s.Cancel()
	var out []Res
	for {
		msg, err := s.Recv()
		if err == io.EOF {
			return out, nil
		}
		if err != nil {
			return nil, err
		}
		out = append(out, msg)
	}
}

// Headers blocks until initial response headers arrive and returns them.
func (s *ServerStreamingCall[Res]) Headers() (skir.Headers, error) {
	if err := s.base.waitReady(); err != nil {
		return skir.NewHeaders(), err
	}
	return s.base.headers.Clone(), nil
}

// Trailers returns trailing headers received in the terminal 0x02 frame.
func (s *ServerStreamingCall[Res]) Trailers() skir.Headers {
	s.base.mu.Lock()
	defer s.base.mu.Unlock()
	return s.base.trailers.Clone()
}

// Cancel immediately cancels the stream (sending HTTP/2 RST_STREAM(CANCEL)).
func (s *ServerStreamingCall[Res]) Cancel() {
	s.base.cancelStream()
}

// Close is an alias for Cancel.
func (s *ServerStreamingCall[Res]) Close() error {
	s.Cancel()
	return nil
}

// InvokeServerStream starts a response-streaming RPC.
func InvokeServerStream[Req, Res any](
	ctx context.Context,
	client *StreamingRpcClient,
	method skir.ResponseStreamingMethod[Req, Res],
	req Req,
	opts ...CallOptions,
) (*ServerStreamingCall[Res], error) {
	if client == nil {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "StreamingRpcClient must not be nil")
	}
	var co CallOptions
	if len(opts) > 0 {
		co = opts[0]
	}

	reqCodec, err := client.resolveRequestCodec(co)
	if err != nil {
		return nil, err
	}

	callCtx, cancel, deadline, hasDeadline, err := client.resolveCallContext(ctx, co)
	if err != nil {
		return nil, err
	}

	reqPayload := method.RequestSerializer().ToBytes(req)
	reqFrame, err := EncodeMessageFrame(reqPayload, FrameEncodeOptions{
		Codec:               reqCodec,
		MinCompressionBytes: client.opts.MinCompressionBytes,
		MaxSendMessageBytes: client.opts.MaxSendMessageBytes,
	})
	if err != nil {
		cancel()
		return nil, err
	}

	icCall := &ClientInterceptCall{
		Context: callCtx,
		Method:  method,
		Headers: client.opts.DefaultHeaders.OverriddenWith(co.Headers),
	}

	base := &baseResponseStream{
		ctx:        callCtx,
		cancel:     cancel,
		readyCh:    make(chan struct{}),
		onTrailers: co.OnTrailers,
	}

	var startErr error
	startErr = client.runClientInterceptors(icCall, func(finalCall *ClientInterceptCall) error {
		httpResp, doErr := client.doHTTPWithWaitForReady(
			finalCall.Context,
			method,
			finalCall.Headers,
			reqCodec,
			deadline,
			hasDeadline,
			client.resolveWaitForReady(co),
			func() io.Reader { return bytes.NewReader(reqFrame) },
		)
		if doErr != nil {
			base.readyErr = doErr
			close(base.readyCh)
			cancel()
			return doErr
		}
		respHeaders := filterUserHeaders(skir.HeadersFromHttpHeader(httpResp.Header))
		base.headers = respHeaders
		if co.OnHeaders != nil {
			co.OnHeaders(respHeaders.Clone())
		}
		if httpResp.StatusCode != http.StatusOK || !IsFramedContentType(httpResp.Header.Get("Content-Type")) {
			bodyBytes, _ := io.ReadAll(io.LimitReader(httpResp.Body, int64(client.opts.MaxReceiveMessageBytes)))
			_ = httpResp.Body.Close()
			decErr := decodeNonFramedError(httpResp, bodyBytes, respHeaders)
			base.readyErr = decErr
			close(base.readyCh)
			cancel()
			return decErr
		}
		respCodec, ok := client.codecs.get(httpResp.Header.Get("skir-encoding"))
		if !ok {
			_ = httpResp.Body.Close()
			decErr := skir.NewRpcError(skir.RpcErrorCodeInternal, fmt.Sprintf("unsupported response compression: %q", httpResp.Header.Get("skir-encoding")))
			base.readyErr = decErr
			close(base.readyCh)
			cancel()
			return decErr
		}
		base.respBody = httpResp.Body
		base.fr = NewFrameReader(httpResp.Body, respCodec, client.opts.MaxReceiveMessageBytes)
		close(base.readyCh)
		return nil
	})
	if startErr != nil {
		return nil, startErr
	}

	return &ServerStreamingCall[Res]{
		base: base,
		decode: func(payload []byte) (Res, error) {
			if client.keepUnrecognizedValues {
				return method.ResponseSerializer().FromBytes(payload, skir.KeepUnrecognizedValues{})
			}
			return method.ResponseSerializer().FromBytes(payload)
		},
	}, nil
}

// ─────────────────────────────────────────────────────────────────────────────
// Mode 3: Request Streaming (Client-Streaming)
// ─────────────────────────────────────────────────────────────────────────────

// ClientWritableCall represents an active request-streaming RPC where the
// client pushes zero or more Request messages and receives a single Response.
type ClientWritableCall[Req, Res any] struct {
	duplex *BidiDuplexCall[Req, Res]
}

// Write serializes and sends req to the server immediately over HTTP/2.
func (c *ClientWritableCall[Req, Res]) Write(req Req) error {
	return c.duplex.Write(req)
}

// End signals that the client has finished sending requests (half-close).
func (c *ClientWritableCall[Req, Res]) End() error {
	return c.duplex.End()
}

// Response waits for and returns the server's single unary response.
func (c *ClientWritableCall[Req, Res]) Response() (Res, error) {
	var zero Res
	defer c.duplex.Cancel()
	var result Res
	var gotMsg bool
	for {
		msg, err := c.duplex.Recv()
		if err == io.EOF {
			if !gotMsg {
				return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "server closed client-streaming call without a response")
			}
			return result, nil
		}
		if err != nil {
			return zero, err
		}
		result = msg
		gotMsg = true
	}
}

// CloseAndRecv half-closes the request stream and waits for the response.
func (c *ClientWritableCall[Req, Res]) CloseAndRecv() (Res, error) {
	_ = c.End()
	return c.Response()
}

// Headers blocks until initial response headers arrive and returns them.
func (c *ClientWritableCall[Req, Res]) Headers() (skir.Headers, error) {
	return c.duplex.Headers()
}

// Trailers returns trailing headers received in the terminal 0x02 frame.
func (c *ClientWritableCall[Req, Res]) Trailers() skir.Headers {
	return c.duplex.Trailers()
}

// Cancel immediately aborts the call (sending HTTP/2 RST_STREAM(CANCEL)).
func (c *ClientWritableCall[Req, Res]) Cancel() {
	c.duplex.Cancel()
}

// OpenClientStream opens an imperative push-based request-streaming RPC.
func OpenClientStream[Req, Res any](
	ctx context.Context,
	client *StreamingRpcClient,
	method skir.RequestStreamingMethod[Req, Res],
	opts ...CallOptions,
) (*ClientWritableCall[Req, Res], error) {
	var co CallOptions
	if len(opts) > 0 {
		co = opts[0]
	}
	duplex, err := openFullDuplex[Req, Res](
		ctx,
		client,
		method,
		method.RequestSerializer(),
		method.ResponseSerializer(),
		co,
	)
	if err != nil {
		return nil, err
	}
	return &ClientWritableCall[Req, Res]{duplex: duplex}, nil
}

// InvokeClientStream is a convenience helper that streams every element of reqs
// to a request-streaming method and returns the server's single response.
func InvokeClientStream[Req, Res any](
	ctx context.Context,
	client *StreamingRpcClient,
	method skir.RequestStreamingMethod[Req, Res],
	reqs []Req,
	opts ...CallOptions,
) (Res, error) {
	var zero Res
	call, err := OpenClientStream(ctx, client, method, opts...)
	if err != nil {
		return zero, err
	}
	for _, r := range reqs {
		if wErr := call.Write(r); wErr != nil {
			call.Cancel()
			return zero, wErr
		}
	}
	return call.CloseAndRecv()
}

// ─────────────────────────────────────────────────────────────────────────────
// Mode 4: Full-Duplex Bidirectional Streaming
// ─────────────────────────────────────────────────────────────────────────────

// BidiDuplexCall represents an active full-duplex bidirectional-streaming RPC.
// Write and Recv may be called concurrently from separate goroutines.
type BidiDuplexCall[Req, Res any] struct {
	base       *baseResponseStream
	pw         *io.PipeWriter
	reqSer     skir.Serializer[Req]
	resDecode  func([]byte) (Res, error)
	reqCodec   CompressionCodec
	minComp    int
	maxSend    int
	writeMu    sync.Mutex
	writeEnded bool
}

// Write serializes, frames, and streams req to the server immediately.
func (b *BidiDuplexCall[Req, Res]) Write(req Req) error {
	b.writeMu.Lock()
	defer b.writeMu.Unlock()
	if b.writeEnded {
		return skir.NewRpcError(skir.RpcErrorCodeFailedPrecondition, "cannot write after End()")
	}
	payload := b.reqSer.ToBytes(req)
	frame, err := EncodeMessageFrame(payload, FrameEncodeOptions{
		Codec:               b.reqCodec,
		MinCompressionBytes: b.minComp,
		MaxSendMessageBytes: b.maxSend,
	})
	if err != nil {
		return err
	}
	if _, err := b.pw.Write(frame); err != nil {
		if b.base.ctx.Err() != nil {
			return contextToRpcError(b.base.ctx.Err())
		}
		return skir.NewRpcError(skir.RpcErrorCodeUnavailable, "stream write failed: "+err.Error()).WithCause(err)
	}
	return nil
}

// End half-closes the client request stream, signaling EOF to the server while
// continuing to read response messages.
func (b *BidiDuplexCall[Req, Res]) End() error {
	b.writeMu.Lock()
	if b.writeEnded {
		b.writeMu.Unlock()
		return nil
	}
	b.writeEnded = true
	b.writeMu.Unlock()
	return b.pw.Close()
}

// Recv reads the next response message from the server.
func (b *BidiDuplexCall[Req, Res]) Recv() (Res, error) {
	var zero Res
	payload, err := b.base.recvRaw()
	if err != nil {
		return zero, err
	}
	val, decErr := b.resDecode(payload)
	if decErr != nil {
		b.Cancel()
		return zero, skir.NewRpcError(skir.RpcErrorCodeInternal, "failed to decode response: "+decErr.Error()).WithCause(decErr)
	}
	return val, nil
}

// All returns an iterator yielding (message, err) pairs until EOF.
func (b *BidiDuplexCall[Req, Res]) All() iter.Seq2[Res, error] {
	return func(yield func(Res, error) bool) {
		defer b.Cancel()
		for {
			msg, err := b.Recv()
			if err == io.EOF {
				return
			}
			if err != nil {
				var zero Res
				yield(zero, err)
				return
			}
			if !yield(msg, nil) {
				return
			}
		}
	}
}

// Headers blocks until initial response headers arrive and returns them.
func (b *BidiDuplexCall[Req, Res]) Headers() (skir.Headers, error) {
	if err := b.base.waitReady(); err != nil {
		return skir.NewHeaders(), err
	}
	return b.base.headers.Clone(), nil
}

// Trailers returns trailing headers received in the terminal 0x02 frame.
func (b *BidiDuplexCall[Req, Res]) Trailers() skir.Headers {
	b.base.mu.Lock()
	defer b.base.mu.Unlock()
	return b.base.trailers.Clone()
}

// Cancel immediately aborts both directions of the stream (sending RST_STREAM).
func (b *BidiDuplexCall[Req, Res]) Cancel() {
	b.writeMu.Lock()
	b.writeEnded = true
	b.writeMu.Unlock()
	_ = b.pw.CloseWithError(context.Canceled)
	b.base.cancelStream()
}

// Close is an alias for Cancel.
func (b *BidiDuplexCall[Req, Res]) Close() error {
	b.Cancel()
	return nil
}

// OpenBidiStream opens a full-duplex bidirectional-streaming RPC over HTTP/2.
func OpenBidiStream[Req, Res any](
	ctx context.Context,
	client *StreamingRpcClient,
	method skir.BidiStreamingMethod[Req, Res],
	opts ...CallOptions,
) (*BidiDuplexCall[Req, Res], error) {
	var co CallOptions
	if len(opts) > 0 {
		co = opts[0]
	}
	return openFullDuplex[Req, Res](
		ctx,
		client,
		method,
		method.RequestSerializer(),
		method.ResponseSerializer(),
		co,
	)
}

func openFullDuplex[Req, Res any](
	ctx context.Context,
	client *StreamingRpcClient,
	method skir.AnyMethod,
	reqSer skir.Serializer[Req],
	resSer skir.Serializer[Res],
	co CallOptions,
) (*BidiDuplexCall[Req, Res], error) {
	if client == nil {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInvalidArgument, "StreamingRpcClient must not be nil")
	}
	reqCodec, err := client.resolveRequestCodec(co)
	if err != nil {
		return nil, err
	}
	callCtx, cancel, deadline, hasDeadline, err := client.resolveCallContext(ctx, co)
	if err != nil {
		return nil, err
	}

	pr, pw := io.Pipe()
	base := &baseResponseStream{
		ctx:        callCtx,
		cancel:     cancel,
		readyCh:    make(chan struct{}),
		onTrailers: co.OnTrailers,
	}

	icCall := &ClientInterceptCall{
		Context: callCtx,
		Method:  method,
		Headers: client.opts.DefaultHeaders.OverriddenWith(co.Headers),
	}

	ep, pickErr := client.pool.pick(callCtx)
	if pickErr != nil {
		cancel()
		_ = pw.Close()
		return nil, skir.NewRpcError(skir.RpcErrorCodeUnavailable, "failed to pick endpoint: "+pickErr.Error()).WithCause(pickErr)
	}

	// Run client interceptors synchronously to allow header mutation before dispatching.
	var finalHeaders skir.Headers
	var finalCtx context.Context
	icErr := client.runClientInterceptors(icCall, func(fc *ClientInterceptCall) error {
		finalHeaders = fc.Headers.Clone()
		finalCtx = fc.Context
		return nil
	})
	if icErr != nil {
		cancel()
		_ = pw.Close()
		return nil, icErr
	}

	httpReq, reqErr := client.buildFramedHTTPRequest(finalCtx, ep, method, finalHeaders, reqCodec, deadline, hasDeadline, pr)
	if reqErr != nil {
		cancel()
		_ = pw.Close()
		return nil, reqErr
	}

	// Perform the HTTP/2 Do in a background goroutine so Write() can stream
	// frames immediately while the server may not send response headers until
	// it receives the first request (or all requests in client-streaming!).
	go func() {
		httpResp, doErr := ep.pickClient().Do(httpReq)
		if doErr != nil {
			base.readyErr = classifyClientTransportError(finalCtx, method.Name(), doErr)
			_ = pw.CloseWithError(base.readyErr)
			close(base.readyCh)
			return
		}
		respHeaders := filterUserHeaders(skir.HeadersFromHttpHeader(httpResp.Header))
		base.headers = respHeaders
		if co.OnHeaders != nil {
			co.OnHeaders(respHeaders.Clone())
		}
		if httpResp.StatusCode != http.StatusOK || !IsFramedContentType(httpResp.Header.Get("Content-Type")) {
			bodyBytes, _ := io.ReadAll(io.LimitReader(httpResp.Body, int64(client.opts.MaxReceiveMessageBytes)))
			_ = httpResp.Body.Close()
			base.readyErr = decodeNonFramedError(httpResp, bodyBytes, respHeaders)
			_ = pw.CloseWithError(base.readyErr)
			close(base.readyCh)
			return
		}
		respCodec, ok := client.codecs.get(httpResp.Header.Get("skir-encoding"))
		if !ok {
			_ = httpResp.Body.Close()
			base.readyErr = skir.NewRpcError(skir.RpcErrorCodeInternal, fmt.Sprintf("unsupported response compression: %q", httpResp.Header.Get("skir-encoding")))
			_ = pw.CloseWithError(base.readyErr)
			close(base.readyCh)
			return
		}
		base.respBody = httpResp.Body
		base.fr = NewFrameReader(httpResp.Body, respCodec, client.opts.MaxReceiveMessageBytes)
		close(base.readyCh)
	}()

	return &BidiDuplexCall[Req, Res]{
		base:     base,
		pw:       pw,
		reqSer:   reqSer,
		reqCodec: reqCodec,
		minComp:  client.opts.MinCompressionBytes,
		maxSend:  client.opts.MaxSendMessageBytes,
		resDecode: func(payload []byte) (Res, error) {
			if client.keepUnrecognizedValues {
				return resSer.FromBytes(payload, skir.KeepUnrecognizedValues{})
			}
			return resSer.FromBytes(payload)
		},
	}, nil
}

// ─────────────────────────────────────────────────────────────────────────────
// HTTP/2 Transport Helpers
// ─────────────────────────────────────────────────────────────────────────────

func (c *StreamingRpcClient) buildFramedHTTPRequest(
	ctx context.Context,
	ep *endpointEntry,
	method skir.AnyMethod,
	headers skir.Headers,
	reqCodec CompressionCodec,
	deadline time.Time,
	hasDeadline bool,
	body io.Reader,
) (*http.Request, error) {
	route := fmt.Sprintf("%s/%s:%d", ep.baseURL, url.PathEscape(method.Name()), method.Number())
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, route, body)
	if err != nil {
		return nil, skir.NewRpcError(skir.RpcErrorCodeInternal, "failed to construct HTTP/2 request: "+err.Error()).WithCause(err)
	}
	if ep.authority != "" {
		httpReq.Host = ep.authority
	}
	for _, entry := range filterUserHeaders(headers).Entries() {
		httpReq.Header.Add(entry.Key, entry.Value)
	}
	httpReq.Header.Set("Content-Type", ContentTypeSkir)
	if reqCodec.Name() != "identity" {
		httpReq.Header.Set("skir-encoding", reqCodec.Name())
	}
	if accept := c.codecs.acceptEncodingHeader(); accept != "" {
		httpReq.Header.Set("skir-accept-encoding", accept)
	}
	if hasDeadline {
		rem := time.Until(deadline)
		if rem <= 0 {
			return nil, skir.NewRpcError(skir.RpcErrorCodeDeadlineExceeded, "deadline exceeded")
		}
		httpReq.Header.Set("skir-timeout", FormatTimeoutHeader(rem))
	}
	return httpReq, nil
}

func (c *StreamingRpcClient) doHTTPWithWaitForReady(
	ctx context.Context,
	method skir.AnyMethod,
	headers skir.Headers,
	reqCodec CompressionCodec,
	deadline time.Time,
	hasDeadline bool,
	waitForReady bool,
	bodyFactory func() io.Reader,
) (*http.Response, error) {
	backoff := 50 * time.Millisecond
	const maxBackoff = 1 * time.Second

	for {
		ep, pickErr := c.pool.pick(ctx)
		if pickErr != nil {
			if !waitForReady || ctx.Err() != nil {
				if ctx.Err() != nil {
					return nil, contextToRpcError(ctx.Err())
				}
				return nil, skir.NewRpcError(skir.RpcErrorCodeUnavailable, "no endpoint available: "+pickErr.Error()).WithCause(pickErr)
			}
		} else {
			httpReq, reqErr := c.buildFramedHTTPRequest(ctx, ep, method, headers, reqCodec, deadline, hasDeadline, bodyFactory())
			if reqErr != nil {
				return nil, reqErr
			}
			httpResp, doErr := ep.pickClient().Do(httpReq)
			if doErr == nil {
				return httpResp, nil
			}
			rpcErr := classifyClientTransportError(ctx, method.Name(), doErr)
			if !waitForReady || rpcErr.Code != skir.RpcErrorCodeUnavailable || ctx.Err() != nil {
				return nil, rpcErr
			}
		}

		timer := time.NewTimer(backoff)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, contextToRpcError(ctx.Err())
		case <-timer.C:
		}
		backoff *= 2
		if backoff > maxBackoff {
			backoff = maxBackoff
		}
	}
}

func classifyClientTransportError(ctx context.Context, methodName string, err error) *skir.RpcError {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return skir.NewRpcError(skir.RpcErrorCodeDeadlineExceeded, fmt.Sprintf("deadline exceeded calling %s", methodName)).WithCause(err)
	}
	if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
		return skir.NewRpcError(skir.RpcErrorCodeCancelled, fmt.Sprintf("call cancelled: %s", methodName)).WithCause(err)
	}
	return skir.NewRpcError(skir.RpcErrorCodeUnavailable, fmt.Sprintf("transport error calling %s: %v", methodName, err)).WithCause(err)
}

func decodeDetailHeader(rawHeader http.Header) string {
	rawDetail := rawHeader.Get("skir-detail")
	if rawDetail == "" {
		return ""
	}
	if decoded, err := url.PathUnescape(rawDetail); err == nil {
		return decoded
	}
	return rawDetail
}

func decodeNonFramedError(resp *http.Response, body []byte, userHeaders skir.Headers) *skir.RpcError {
	if err := decodeStatusHeadersIfError(resp.Header, userHeaders); err != nil {
		return err
	}
	code := skir.RpcErrorCodeFromHttpStatus(resp.StatusCode)
	msg := strings.TrimSpace(string(body))
	if msg == "" {
		msg = fmt.Sprintf("HTTP status %d", resp.StatusCode)
	}
	return skir.NewRpcError(code, msg).
		WithDetail(decodeDetailHeader(resp.Header)).
		WithHeaders(userHeaders)
}

func decodeStatusHeadersIfError(rawHeader http.Header, userHeaders skir.Headers) *skir.RpcError {
	rawStatus := strings.TrimSpace(rawHeader.Get("skir-status"))
	if rawStatus == "" || rawStatus == "0" || strings.EqualFold(rawStatus, "ok") {
		return nil
	}
	code, valid := skir.RpcErrorCodeFromString(rawStatus)
	if !valid {
		if n, err := strconv.Atoi(rawStatus); err == nil && n > 0 {
			code = skir.RpcErrorCodeFromWireNumber(n)
		} else {
			code = skir.RpcErrorCodeUnknown
		}
	}
	msg := rawHeader.Get("skir-message")
	if decoded, err := url.PathUnescape(msg); err == nil {
		msg = decoded
	}
	return skir.NewRpcError(code, msg).
		WithDetail(decodeDetailHeader(rawHeader)).
		WithHeaders(userHeaders)
}
