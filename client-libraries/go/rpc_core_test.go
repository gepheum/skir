package skir_client

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"
)

// ─────────────────────────────────────────────────────────────────────────────
// Method Descriptors & AnyMethod
// ─────────────────────────────────────────────────────────────────────────────

func TestMethodDescriptors_AllFourModes(t *testing.T) {
	unary := NewMethod("Unary", 1, StringSerializer(), Int32Serializer(), "unary doc")
	respStream := NewResponseStreamingMethod("Watch", 2, StringSerializer(), Int32Serializer(), "watch doc")
	reqStream := NewRequestStreamingMethod("Upload", 3, StringSerializer(), Int32Serializer(), "upload doc")
	bidi := NewBidiStreamingMethod("Chat", 4, StringSerializer(), Int32Serializer(), "chat doc")

	cases := []struct {
		m          AnyMethod
		name       string
		number     int64
		doc        string
		reqStream  bool
		respStream bool
	}{
		{unary, "Unary", 1, "unary doc", false, false},
		{respStream, "Watch", 2, "watch doc", false, true},
		{reqStream, "Upload", 3, "upload doc", true, false},
		{bidi, "Chat", 4, "chat doc", true, true},
	}

	for _, tc := range cases {
		if tc.m.Name() != tc.name {
			t.Errorf("Name() = %q, want %q", tc.m.Name(), tc.name)
		}
		if tc.m.Number() != tc.number {
			t.Errorf("Number() = %d, want %d", tc.m.Number(), tc.number)
		}
		if tc.m.Doc() != tc.doc {
			t.Errorf("Doc() = %q, want %q", tc.m.Doc(), tc.doc)
		}
		if tc.m.RequestStream() != tc.reqStream {
			t.Errorf("%s RequestStream() = %v, want %v", tc.name, tc.m.RequestStream(), tc.reqStream)
		}
		if tc.m.ResponseStream() != tc.respStream {
			t.Errorf("%s ResponseStream() = %v, want %v", tc.name, tc.m.ResponseStream(), tc.respStream)
		}
		if tc.m.RequestTypeDescriptor() == nil || tc.m.ResponseTypeDescriptor() == nil {
			t.Errorf("%s type descriptors must be non-nil", tc.name)
		}
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// Headers
// ─────────────────────────────────────────────────────────────────────────────

func TestHeaders_Operations(t *testing.T) {
	h := NewHeaders()
	if !h.Empty() || h.Len() != 0 {
		t.Fatalf("new headers should be empty")
	}

	h.Set("X-Request-Id", "req-1")
	h.Append("x-tag", "blue")
	h.Append("X-Tag", "green")

	if h.Empty() || h.Len() != 2 {
		t.Fatalf("expected Len=2, got %d", h.Len())
	}
	if !h.Has("x-request-id") || !h.Has("X-TAG") || h.Has("missing") {
		t.Fatalf("Has() mismatch")
	}
	if got := h.Get("x-request-id"); got != "req-1" {
		t.Errorf("Get(x-request-id) = %q, want %q", got, "req-1")
	}
	if got := h.Get("x-tag"); got != "blue, green" {
		t.Errorf("Get(x-tag) = %q, want %q", got, "blue, green")
	}
	if first, ok := h.GetFirst("X-TAG"); !ok || first != "blue" {
		t.Errorf("GetFirst(X-TAG) = (%q, %v), want (blue, true)", first, ok)
	}
	if all := h.GetAll("x-tag"); !reflect.DeepEqual(all, []string{"blue", "green"}) {
		t.Errorf("GetAll(x-tag) = %v", all)
	}

	// Set replaces all existing values
	h.Set("x-tag", "red")
	if all := h.GetAll("x-tag"); !reflect.DeepEqual(all, []string{"red"}) {
		t.Errorf("after Set, GetAll(x-tag) = %v, want [red]", all)
	}

	// Clone independence
	clone := h.Clone()
	clone.Set("x-tag", "yellow")
	if h.Get("x-tag") != "red" {
		t.Errorf("mutating clone affected original")
	}

	// OverriddenWith
	extra := HeadersFromMap(map[string]string{
		"X-Tag":   "purple",
		"X-Extra": "yes",
	})
	overridden := h.OverriddenWith(extra)
	if overridden.Get("x-tag") != "purple" || overridden.Get("x-extra") != "yes" || overridden.Get("x-request-id") != "req-1" {
		t.Errorf("OverriddenWith mismatch: %v", overridden.ToMultiMap())
	}

	// MergedWith
	merged := h.MergedWith(extra)
	if all := merged.GetAll("x-tag"); !reflect.DeepEqual(all, []string{"red", "purple"}) {
		t.Errorf("MergedWith x-tag = %v, want [red purple]", all)
	}

	// Entries are sorted by key
	entries := merged.Entries()
	if len(entries) != 4 || entries[0].Key != "x-extra" || entries[1].Key != "x-request-id" || entries[2].Key != "x-tag" || entries[3].Key != "x-tag" {
		t.Errorf("unexpected Entries order: %+v", entries)
	}

	// Delete
	h.Delete("X-TAG")
	if h.Has("x-tag") {
		t.Errorf("Delete did not remove x-tag")
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// RpcError & RpcErrorCode & Typed Details
// ─────────────────────────────────────────────────────────────────────────────

func TestRpcErrorCode_CanonicalMappings(t *testing.T) {
	all := []struct {
		code       RpcErrorCode
		wire       int
		httpStatus int
	}{
		{RpcErrorCodeCancelled, 1, 499},
		{RpcErrorCodeUnknown, 2, 500},
		{RpcErrorCodeInvalidArgument, 3, 400},
		{RpcErrorCodeDeadlineExceeded, 4, 504},
		{RpcErrorCodeNotFound, 5, 404},
		{RpcErrorCodeAlreadyExists, 6, 409},
		{RpcErrorCodePermissionDenied, 7, 403},
		{RpcErrorCodeResourceExhausted, 8, 429},
		{RpcErrorCodeFailedPrecondition, 9, 400},
		{RpcErrorCodeAborted, 10, 409},
		{RpcErrorCodeOutOfRange, 11, 400},
		{RpcErrorCodeUnimplemented, 12, 501},
		{RpcErrorCodeInternal, 13, 500},
		{RpcErrorCodeUnavailable, 14, 503},
		{RpcErrorCodeDataLoss, 15, 500},
		{RpcErrorCodeUnauthenticated, 16, 401},
	}
	for _, tc := range all {
		if tc.code.WireNumber() != tc.wire {
			t.Errorf("%s.WireNumber() = %d, want %d", tc.code, tc.code.WireNumber(), tc.wire)
		}
		if tc.code.HttpStatus() != tc.httpStatus {
			t.Errorf("%s.HttpStatus() = %d, want %d", tc.code, tc.code.HttpStatus(), tc.httpStatus)
		}
		if got := RpcErrorCodeFromWireNumber(tc.wire); got != tc.code {
			t.Errorf("FromWireNumber(%d) = %s, want %s", tc.wire, got, tc.code)
		}
		if got, ok := RpcErrorCodeFromString(string(tc.code)); !ok || got != tc.code {
			t.Errorf("FromString(%q) = (%s, %v)", tc.code, got, ok)
		}
	}

	httpReverse := map[int]RpcErrorCode{
		400: RpcErrorCodeInvalidArgument,
		422: RpcErrorCodeInvalidArgument,
		401: RpcErrorCodeUnauthenticated,
		403: RpcErrorCodePermissionDenied,
		404: RpcErrorCodeNotFound,
		408: RpcErrorCodeDeadlineExceeded,
		409: RpcErrorCodeAlreadyExists,
		412: RpcErrorCodeFailedPrecondition,
		416: RpcErrorCodeOutOfRange,
		418: RpcErrorCodeFailedPrecondition,
		429: RpcErrorCodeResourceExhausted,
		499: RpcErrorCodeCancelled,
		500: RpcErrorCodeInternal,
		501: RpcErrorCodeUnimplemented,
		502: RpcErrorCodeUnavailable,
		503: RpcErrorCodeUnavailable,
		504: RpcErrorCodeDeadlineExceeded,
	}
	for status, want := range httpReverse {
		if got := RpcErrorCodeFromHttpStatus(status); got != want {
			t.Errorf("FromHttpStatus(%d) = %s, want %s", status, got, want)
		}
	}
}

func TestRpcError_TypedDetailsRoundTrip(t *testing.T) {
	if got := SerializerTypeId(StringSerializer()); got != "primitive:string" {
		t.Errorf("SerializerTypeId(string) = %q, want %q", got, "primitive:string")
	}
	if got := SerializerTypeId(Int32Serializer()); got != "primitive:int32" {
		t.Errorf("SerializerTypeId(int32) = %q, want %q", got, "primitive:int32")
	}

	err := NewRpcError(RpcErrorCodeResourceExhausted, "quota exceeded")
	WithErrorDetail(err, StringSerializer(), "first-detail")
	WithErrorDetail(err, Int32Serializer(), int32(42))
	WithErrorDetail(err, StringSerializer(), "second-detail")

	b64 := EncodeErrorDetailsBase64(err.RawDetails())
	decoded, decErr := DecodeErrorDetailsBase64(b64)
	if decErr != nil {
		t.Fatalf("DecodeErrorDetailsBase64 failed: %v", decErr)
	}

	rebuilt := NewRpcError(RpcErrorCodeResourceExhausted, "quota exceeded").WithRawDetails(decoded)

	s, ok := GetErrorDetail(rebuilt, StringSerializer())
	if !ok || s != "first-detail" {
		t.Errorf("GetErrorDetail(string) = (%q, %v), want (first-detail, true)", s, ok)
	}
	allS := GetErrorDetails(rebuilt, StringSerializer())
	if !reflect.DeepEqual(allS, []string{"first-detail", "second-detail"}) {
		t.Errorf("GetErrorDetails(string) = %v", allS)
	}
	n, ok := GetErrorDetail(rebuilt, Int32Serializer())
	if !ok || n != 42 {
		t.Errorf("GetErrorDetail(int32) = (%d, %v), want (42, true)", n, ok)
	}
	if _, ok := GetErrorDetail(rebuilt, BoolSerializer()); ok {
		t.Errorf("expected no bool detail")
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// SimpleRpcClient & Service RpcError Integration
// ─────────────────────────────────────────────────────────────────────────────

func TestNewSimpleRpcClient_URLValidation(t *testing.T) {
	invalid := []string{
		"ftp://example.com/api",
		"http://example.com/api?foo=bar",
		"https://example.com/api#frag",
		"not-a-url",
	}
	for _, u := range invalid {
		if _, err := NewSimpleRpcClient(u); err == nil {
			t.Errorf("expected error for invalid URL %q", u)
		}
	}
	if _, err := NewSimpleRpcClient("http://127.0.0.1:8080/myapi"); err != nil {
		t.Errorf("unexpected error for valid URL: %v", err)
	}
}

func TestSimpleRpcClient_StructuredRpcErrorAndDetails(t *testing.T) {
	rpcErrMethod := NewMethod("FailRpc", 2001, StringSerializer(), StringSerializer(), "")
	optMethod := NewMethod("OptEcho", 2002, OptionalSerializer(StringSerializer()), OptionalSerializer(StringSerializer()), "")

	b := NewServiceBuilder[struct{}]()
	b.ErrorLogger = func(MethodErrorInfo[struct{}]) {}
	AddMethod(b, echoMethod, func(_ context.Context, req string, _ struct{}) (string, error) {
		return "echo:" + req, nil
	})
	AddMethod(b, rpcErrMethod, func(_ context.Context, req string, _ struct{}) (string, error) {
		h := HeadersFromMap(map[string]string{"x-retry-after": "1000"})
		err := NewRpcError(RpcErrorCodeResourceExhausted, "quota exceeded: "+req).WithHeaders(h)
		return "", WithErrorDetail(err, StringSerializer(), "detail:"+req)
	})
	AddMethod(b, optMethod, func(_ context.Context, req Optional[string], _ struct{}) (Optional[string], error) {
		return req, nil
	})
	svc := b.Build()

	var seenHeader string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenHeader = r.Header.Get("X-Auth")
		svc.HandleRequestFromStandardLib(r, struct{}{}).ServeHttp(w)
	}))
	defer srv.Close()

	// Verify JSON object format with "request": null on optional request type
	nullResp := svc.HandleRequest(context.Background(), `{"method": "OptEcho", "request": null}`, struct{}{})
	if nullResp.StatusCode != http.StatusOK || nullResp.Data != "null" {
		t.Fatalf("null optional request: status=%d data=%q", nullResp.StatusCode, nullResp.Data)
	}

	client, err := NewSimpleRpcClient(
		srv.URL,
		WithSimpleDefaultHeaders(HeadersFromMap(map[string]string{"x-auth": "default-token"})),
		WithSimpleDefaultTimeout(5*time.Second),
	)
	if err != nil {
		t.Fatalf("NewSimpleRpcClient: %v", err)
	}
	defer client.Close()

	// 1. Success + OnHeaders + per-call header override
	var gotHeaders Headers
	res, err := InvokeSimple(
		context.Background(),
		client,
		echoMethod,
		"hello",
		WithSimpleCallHeaders(HeadersFromMap(map[string]string{"x-auth": "override-token"})),
		WithSimpleOnHeaders(func(h Headers) { gotHeaders = h }),
	)
	if err != nil {
		t.Fatalf("InvokeSimple echo failed: %v", err)
	}
	if res != "echo:hello" {
		t.Errorf("res = %q, want %q", res, "echo:hello")
	}
	if seenHeader != "override-token" {
		t.Errorf("X-Auth = %q, want %q", seenHeader, "override-token")
	}
	if !strings.Contains(gotHeaders.Get("content-type"), "application/json") {
		t.Errorf("unexpected response content-type: %q", gotHeaders.Get("content-type"))
	}

	// 2. Structured RpcError with code, headers, and typed detail
	_, err = InvokeSimple(context.Background(), client, rpcErrMethod, "user42")
	if err == nil {
		t.Fatalf("expected error")
	}
	var rpcErr *RpcError
	if !errors.As(err, &rpcErr) {
		t.Fatalf("expected *RpcError, got %T", err)
	}
	if rpcErr.Code != RpcErrorCodeResourceExhausted {
		t.Errorf("Code = %q, want %q", rpcErr.Code, RpcErrorCodeResourceExhausted)
	}
	if rpcErr.Message != "quota exceeded: user42" {
		t.Errorf("Message = %q, want %q", rpcErr.Message, "quota exceeded: user42")
	}
	if rpcErr.Headers.Get("x-retry-after") != "1000" {
		t.Errorf("x-retry-after = %q, want 1000", rpcErr.Headers.Get("x-retry-after"))
	}
	detail, ok := GetErrorDetail(rpcErr, StringSerializer())
	if !ok || detail != "detail:user42" {
		t.Errorf("GetErrorDetail = (%q, %v), want (detail:user42, true)", detail, ok)
	}
}
