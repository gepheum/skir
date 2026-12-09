package skir_client

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// SimpleRpcClient is a zero-extra-dependency HTTP/1.1 SkirRPC unary client
// built on Go's standard net/http library.
//
// Compatible with both HTTP/1.1 services ([Service]) and HTTP/2 services
// (RpcServer in github.com/gepheum/skir-go-rpc). For streaming RPCs, HTTP/2
// multiplexing, message compression, interceptors, trailing headers, and full
// load balancing, use StreamingRpcClient in github.com/gepheum/skir-go-rpc.
type SimpleRpcClient struct {
	serviceUrl             string
	defaultHeaders         Headers
	defaultTimeout         time.Duration
	keepUnrecognizedValues bool
	httpClient             *http.Client
}

// SimpleRpcClientOption configures a [SimpleRpcClient] created by
// [NewSimpleRpcClient].
type SimpleRpcClientOption func(*SimpleRpcClient)

// WithSimpleDefaultHeaders sets the default HTTP headers sent with every
// outgoing request. Per-call headers override matching keys.
func WithSimpleDefaultHeaders(headers Headers) SimpleRpcClientOption {
	return func(c *SimpleRpcClient) {
		c.defaultHeaders = headers.Clone()
	}
}

// WithSimpleDefaultTimeout sets the default per-call timeout applied when a
// call does not specify a stricter deadline via context or call options.
func WithSimpleDefaultTimeout(timeout time.Duration) SimpleRpcClientOption {
	return func(c *SimpleRpcClient) {
		c.defaultTimeout = timeout
	}
}

// WithSimpleKeepUnrecognizedValues controls whether to keep unrecognized
// schema fields and enum variants when deserializing responses. Defaults to true.
func WithSimpleKeepUnrecognizedValues(keep bool) SimpleRpcClientOption {
	return func(c *SimpleRpcClient) {
		c.keepUnrecognizedValues = keep
	}
}

// WithSimpleHttpClient replaces the default *http.Client used for requests
// (useful for custom TLS configuration, proxies, or httptest servers).
func WithSimpleHttpClient(client *http.Client) SimpleRpcClientOption {
	return func(c *SimpleRpcClient) {
		if client != nil {
			c.httpClient = client
		}
	}
}

// NewSimpleRpcClient creates a [SimpleRpcClient] targeting serviceUrl.
//
// serviceUrl must be a valid http:// or https:// URL without a query string or
// fragment.
func NewSimpleRpcClient(serviceUrl string, opts ...SimpleRpcClientOption) (*SimpleRpcClient, error) {
	u, err := url.Parse(serviceUrl)
	if err != nil {
		return nil, fmt.Errorf("skir: invalid service URL %q: %w", serviceUrl, err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return nil, fmt.Errorf("skir: service URL must use http or https scheme: %q", serviceUrl)
	}
	if u.Host == "" {
		return nil, fmt.Errorf("skir: service URL must include a host: %q", serviceUrl)
	}
	if u.RawQuery != "" {
		return nil, fmt.Errorf("skir: service URL must not contain a query string: %q", serviceUrl)
	}
	if u.Fragment != "" {
		return nil, fmt.Errorf("skir: service URL must not contain a fragment: %q", serviceUrl)
	}

	c := &SimpleRpcClient{
		serviceUrl:             serviceUrl,
		keepUnrecognizedValues: true,
		httpClient:             &http.Client{},
	}
	for _, opt := range opts {
		if opt != nil {
			opt(c)
		}
	}
	return c, nil
}

// Close releases idle connections held by the underlying HTTP client.
// Provided for lifecycle symmetry with StreamingRpcClient.
func (c *SimpleRpcClient) Close() error {
	if c.httpClient != nil {
		c.httpClient.CloseIdleConnections()
	}
	return nil
}

// SimpleCallOption configures a single [InvokeSimple] call.
type SimpleCallOption func(*simpleCallConfig)

type simpleCallConfig struct {
	headers   Headers
	timeout   time.Duration
	hasTime   bool
	deadline  time.Time
	hasDead   bool
	onHeaders func(Headers)
}

// WithSimpleCallHeaders sets per-call HTTP headers, overriding any matching
// default headers on the client.
func WithSimpleCallHeaders(headers Headers) SimpleCallOption {
	return func(cfg *simpleCallConfig) {
		cfg.headers = cfg.headers.OverriddenWith(headers)
	}
}

// WithSimpleCallTimeout sets a timeout for this single call.
func WithSimpleCallTimeout(timeout time.Duration) SimpleCallOption {
	return func(cfg *simpleCallConfig) {
		cfg.timeout = timeout
		cfg.hasTime = true
	}
}

// WithSimpleCallDeadline sets an absolute deadline for this single call.
func WithSimpleCallDeadline(deadline time.Time) SimpleCallOption {
	return func(cfg *simpleCallConfig) {
		cfg.deadline = deadline
		cfg.hasDead = true
	}
}

// WithSimpleOnHeaders registers a callback invoked with the HTTP response
// headers as soon as they are received.
func WithSimpleOnHeaders(fn func(Headers)) SimpleCallOption {
	return func(cfg *simpleCallConfig) {
		cfg.onHeaders = fn
	}
}

// InvokeSimple sends a unary SkirRPC request over HTTP/1.1 POST using client
// and returns the deserialized response.
//
// Errors returned by the remote service or transport layer are returned as
// [*RpcError] (inspectable with [errors.As]).
func InvokeSimple[Req, Resp any](
	ctx context.Context,
	client *SimpleRpcClient,
	method Method[Req, Resp],
	req Req,
	opts ...SimpleCallOption,
) (Resp, error) {
	var zero Resp
	if client == nil {
		return zero, NewRpcError(RpcErrorCodeInvalidArgument, "SimpleRpcClient must not be nil")
	}
	if ctx == nil {
		ctx = context.Background()
	}

	var cfg simpleCallConfig
	for _, opt := range opts {
		if opt != nil {
			opt(&cfg)
		}
	}

	// Resolve effective deadline from ctx, client default timeout, and per-call options.
	callCtx := ctx
	var cancel context.CancelFunc
	var effectiveDeadline time.Time
	hasDeadline := false

	if cfg.hasDead {
		effectiveDeadline = cfg.deadline
		hasDeadline = true
	}
	if cfg.hasTime {
		d := time.Now().Add(cfg.timeout)
		if !hasDeadline || d.Before(effectiveDeadline) {
			effectiveDeadline = d
			hasDeadline = true
		}
	} else if !cfg.hasDead && client.defaultTimeout > 0 {
		effectiveDeadline = time.Now().Add(client.defaultTimeout)
		hasDeadline = true
	}

	if hasDeadline {
		if !effectiveDeadline.After(time.Now()) {
			return zero, NewRpcError(RpcErrorCodeDeadlineExceeded, fmt.Sprintf("deadline exceeded before calling %s", method.Name()))
		}
		callCtx, cancel = context.WithDeadline(ctx, effectiveDeadline)
		defer cancel()
	}

	if err := callCtx.Err(); err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return zero, NewRpcError(RpcErrorCodeDeadlineExceeded, fmt.Sprintf("deadline exceeded calling %s", method.Name())).WithCause(err)
		}
		return zero, NewRpcError(RpcErrorCodeCancelled, fmt.Sprintf("call cancelled before start: %s", method.Name())).WithCause(err)
	}

	// Wire body: methodName:methodNumber::requestJson
	requestJson := method.RequestSerializer().ToJson(req)
	var bodyBuf strings.Builder
	bodyBuf.WriteString(method.Name())
	bodyBuf.WriteByte(':')
	bodyBuf.WriteString(strconv.FormatInt(method.Number(), 10))
	bodyBuf.WriteString("::")
	bodyBuf.WriteString(requestJson)

	httpReq, err := http.NewRequestWithContext(
		callCtx,
		http.MethodPost,
		client.serviceUrl,
		bytes.NewBufferString(bodyBuf.String()),
	)
	if err != nil {
		return zero, NewRpcError(RpcErrorCodeInternal, "failed to build request: "+err.Error()).WithCause(err)
	}
	httpReq.Header.Set("Content-Type", "text/plain; charset=utf-8")

	mergedHeaders := client.defaultHeaders.OverriddenWith(cfg.headers)
	for _, entry := range mergedHeaders.Entries() {
		httpReq.Header.Add(entry.Key, entry.Value)
	}

	httpResp, err := client.httpClient.Do(httpReq)
	if err != nil {
		return zero, classifyTransportError(callCtx, method.Name(), err)
	}
	defer httpResp.Body.Close()

	respHeaders := HeadersFromHttpHeader(httpResp.Header)
	if cfg.onHeaders != nil {
		cfg.onHeaders(respHeaders.Clone())
	}

	respBody, err := io.ReadAll(httpResp.Body)
	if err != nil {
		return zero, classifyTransportError(callCtx, method.Name(), err)
	}

	if httpResp.StatusCode >= 200 && httpResp.StatusCode < 300 {
		var result Resp
		if client.keepUnrecognizedValues {
			result, err = method.ResponseSerializer().FromBytes(respBody, KeepUnrecognizedValues{})
		} else {
			result, err = method.ResponseSerializer().FromBytes(respBody)
		}
		if err != nil {
			return zero, NewRpcError(RpcErrorCodeInternal, "failed to decode response: "+err.Error()).
				WithHeaders(respHeaders).
				WithCause(err)
		}
		return result, nil
	}

	// Non-2xx response: check structured SkirRPC error headers first, then fall back to HTTP status.
	code := RpcErrorCodeFromHttpStatus(httpResp.StatusCode)
	if rawStatus, ok := respHeaders.GetFirst("skir-status"); ok {
		if parsed, valid := RpcErrorCodeFromString(rawStatus); valid {
			code = parsed
		}
	}

	var msg string
	if rawMsg, ok := respHeaders.GetFirst("skir-message"); ok && rawMsg != "" {
		if decoded, decErr := url.PathUnescape(rawMsg); decErr == nil {
			msg = decoded
		} else {
			msg = rawMsg
		}
	}
	if msg == "" {
		ct := strings.ToLower(httpResp.Header.Get("Content-Type"))
		if strings.Contains(ct, "text/plain") && len(respBody) > 0 {
			msg = string(respBody)
		} else {
			msg = fmt.Sprintf("HTTP status %d", httpResp.StatusCode)
		}
	}

	rpcErr := &RpcError{
		Code:       code,
		StatusCode: httpResp.StatusCode,
		Message:    msg,
		Headers:    respHeaders,
	}

	// Decode typed error details if present in skir-error-details-bin (or skir-status-details-bin).
	rawDetails, hasDetails := respHeaders.GetFirst("skir-error-details-bin")
	if !hasDetails || rawDetails == "" {
		rawDetails, hasDetails = respHeaders.GetFirst("skir-status-details-bin")
	}
	if hasDetails && rawDetails != "" {
		if details, decErr := DecodeErrorDetailsBase64(rawDetails); decErr == nil {
			rpcErr.WithRawDetails(details)
		}
	}

	return zero, rpcErr
}

func classifyTransportError(ctx context.Context, methodName string, err error) *RpcError {
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(ctx.Err(), context.DeadlineExceeded) {
		return NewRpcError(RpcErrorCodeDeadlineExceeded, fmt.Sprintf("deadline exceeded calling %s", methodName)).WithCause(err)
	}
	if errors.Is(err, context.Canceled) || errors.Is(ctx.Err(), context.Canceled) {
		return NewRpcError(RpcErrorCodeCancelled, fmt.Sprintf("call cancelled: %s", methodName)).WithCause(err)
	}
	return NewRpcError(RpcErrorCodeUnavailable, fmt.Sprintf("network error calling %s: %v", methodName, err)).WithCause(err)
}
