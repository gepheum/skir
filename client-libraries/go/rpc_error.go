package skir_client

import (
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"strings"

	"github.com/valyala/fastjson"
)

// ─────────────────────────────────────────────────────────────────────────────
// RpcErrorCode
// ─────────────────────────────────────────────────────────────────────────────

// RpcErrorCode represents one of the 16 canonical non-OK SkirRPC error codes,
// aligned 1:1 with gRPC status codes 1 through 16.
type RpcErrorCode string

const (
	RpcErrorCodeCancelled          RpcErrorCode = "cancelled"
	RpcErrorCodeUnknown            RpcErrorCode = "unknown"
	RpcErrorCodeInvalidArgument    RpcErrorCode = "invalid_argument"
	RpcErrorCodeDeadlineExceeded   RpcErrorCode = "deadline_exceeded"
	RpcErrorCodeNotFound           RpcErrorCode = "not_found"
	RpcErrorCodeAlreadyExists      RpcErrorCode = "already_exists"
	RpcErrorCodePermissionDenied   RpcErrorCode = "permission_denied"
	RpcErrorCodeResourceExhausted  RpcErrorCode = "resource_exhausted"
	RpcErrorCodeFailedPrecondition RpcErrorCode = "failed_precondition"
	RpcErrorCodeAborted            RpcErrorCode = "aborted"
	RpcErrorCodeOutOfRange         RpcErrorCode = "out_of_range"
	RpcErrorCodeUnimplemented      RpcErrorCode = "unimplemented"
	RpcErrorCodeInternal           RpcErrorCode = "internal"
	RpcErrorCodeUnavailable        RpcErrorCode = "unavailable"
	RpcErrorCodeDataLoss           RpcErrorCode = "data_loss"
	RpcErrorCodeUnauthenticated    RpcErrorCode = "unauthenticated"
)

// WireNumber returns the canonical integer wire code (1..16) for c, or 2
// (unknown) if c is not a recognized error code.
func (c RpcErrorCode) WireNumber() int {
	switch c {
	case RpcErrorCodeCancelled:
		return 1
	case RpcErrorCodeUnknown:
		return 2
	case RpcErrorCodeInvalidArgument:
		return 3
	case RpcErrorCodeDeadlineExceeded:
		return 4
	case RpcErrorCodeNotFound:
		return 5
	case RpcErrorCodeAlreadyExists:
		return 6
	case RpcErrorCodePermissionDenied:
		return 7
	case RpcErrorCodeResourceExhausted:
		return 8
	case RpcErrorCodeFailedPrecondition:
		return 9
	case RpcErrorCodeAborted:
		return 10
	case RpcErrorCodeOutOfRange:
		return 11
	case RpcErrorCodeUnimplemented:
		return 12
	case RpcErrorCodeInternal:
		return 13
	case RpcErrorCodeUnavailable:
		return 14
	case RpcErrorCodeDataLoss:
		return 15
	case RpcErrorCodeUnauthenticated:
		return 16
	default:
		return 2
	}
}

// HttpStatus maps c to its canonical HTTP status code.
func (c RpcErrorCode) HttpStatus() int {
	switch c {
	case RpcErrorCodeCancelled:
		return 499
	case RpcErrorCodeUnknown:
		return 500
	case RpcErrorCodeInvalidArgument:
		return 400
	case RpcErrorCodeDeadlineExceeded:
		return 504
	case RpcErrorCodeNotFound:
		return 404
	case RpcErrorCodeAlreadyExists:
		return 409
	case RpcErrorCodePermissionDenied:
		return 403
	case RpcErrorCodeResourceExhausted:
		return 429
	case RpcErrorCodeFailedPrecondition:
		return 400
	case RpcErrorCodeAborted:
		return 409
	case RpcErrorCodeOutOfRange:
		return 400
	case RpcErrorCodeUnimplemented:
		return 501
	case RpcErrorCodeInternal:
		return 500
	case RpcErrorCodeUnavailable:
		return 503
	case RpcErrorCodeDataLoss:
		return 500
	case RpcErrorCodeUnauthenticated:
		return 401
	default:
		return 500
	}
}

// RpcErrorCodeFromWireNumber converts a wire status number (1..16) to an
// [RpcErrorCode]. Unknown wire numbers map to [RpcErrorCodeUnknown].
func RpcErrorCodeFromWireNumber(n int) RpcErrorCode {
	switch n {
	case 1:
		return RpcErrorCodeCancelled
	case 2:
		return RpcErrorCodeUnknown
	case 3:
		return RpcErrorCodeInvalidArgument
	case 4:
		return RpcErrorCodeDeadlineExceeded
	case 5:
		return RpcErrorCodeNotFound
	case 6:
		return RpcErrorCodeAlreadyExists
	case 7:
		return RpcErrorCodePermissionDenied
	case 8:
		return RpcErrorCodeResourceExhausted
	case 9:
		return RpcErrorCodeFailedPrecondition
	case 10:
		return RpcErrorCodeAborted
	case 11:
		return RpcErrorCodeOutOfRange
	case 12:
		return RpcErrorCodeUnimplemented
	case 13:
		return RpcErrorCodeInternal
	case 14:
		return RpcErrorCodeUnavailable
	case 15:
		return RpcErrorCodeDataLoss
	case 16:
		return RpcErrorCodeUnauthenticated
	default:
		return RpcErrorCodeUnknown
	}
}

// RpcErrorCodeFromString parses a canonical string code (case-insensitive) or
// numeric string ("1".."16"). Returns (code, true) if recognized.
func RpcErrorCodeFromString(s string) (RpcErrorCode, bool) {
	trimmed := strings.ToLower(strings.TrimSpace(s))
	switch trimmed {
	case "1", "cancelled":
		return RpcErrorCodeCancelled, true
	case "2", "unknown":
		return RpcErrorCodeUnknown, true
	case "3", "invalid_argument":
		return RpcErrorCodeInvalidArgument, true
	case "4", "deadline_exceeded":
		return RpcErrorCodeDeadlineExceeded, true
	case "5", "not_found":
		return RpcErrorCodeNotFound, true
	case "6", "already_exists":
		return RpcErrorCodeAlreadyExists, true
	case "7", "permission_denied":
		return RpcErrorCodePermissionDenied, true
	case "8", "resource_exhausted":
		return RpcErrorCodeResourceExhausted, true
	case "9", "failed_precondition":
		return RpcErrorCodeFailedPrecondition, true
	case "10", "aborted":
		return RpcErrorCodeAborted, true
	case "11", "out_of_range":
		return RpcErrorCodeOutOfRange, true
	case "12", "unimplemented":
		return RpcErrorCodeUnimplemented, true
	case "13", "internal":
		return RpcErrorCodeInternal, true
	case "14", "unavailable":
		return RpcErrorCodeUnavailable, true
	case "15", "data_loss":
		return RpcErrorCodeDataLoss, true
	case "16", "unauthenticated":
		return RpcErrorCodeUnauthenticated, true
	default:
		return RpcErrorCodeUnknown, false
	}
}

// RpcErrorCodeFromHttpStatus maps an HTTP status code to its canonical
// [RpcErrorCode].
func RpcErrorCodeFromHttpStatus(httpStatus int) RpcErrorCode {
	switch httpStatus {
	case 400, 422:
		return RpcErrorCodeInvalidArgument
	case 401:
		return RpcErrorCodeUnauthenticated
	case 403:
		return RpcErrorCodePermissionDenied
	case 404:
		return RpcErrorCodeNotFound
	case 409:
		return RpcErrorCodeAlreadyExists
	case 412:
		return RpcErrorCodeFailedPrecondition
	case 416:
		return RpcErrorCodeOutOfRange
	case 429:
		return RpcErrorCodeResourceExhausted
	case 499:
		return RpcErrorCodeCancelled
	case 501:
		return RpcErrorCodeUnimplemented
	case 502, 503:
		return RpcErrorCodeUnavailable
	case 408, 504:
		return RpcErrorCodeDeadlineExceeded
	default:
		if httpStatus >= 400 && httpStatus < 500 {
			return RpcErrorCodeFailedPrecondition
		}
		return RpcErrorCodeInternal
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// PackedErrorDetail & Deterministic typeId
// ─────────────────────────────────────────────────────────────────────────────

// PackedErrorDetail is a wire-encoded typed Skir error detail attached to an
// [RpcError].
type PackedErrorDetail struct {
	TypeId  string
	Payload []byte
}

// SerializerTypeId computes the deterministic cross-language type identifier
// for serializer, matching the SkirRPC wire specification:
// inspect TypeDescriptor JSON's "type" object ({ "kind": k, "value": v }).
// If v is a string, returns "${k}:${v}" (e.g., "record:errors.skir:QuotaFailure"
// or "primitive:string"); otherwise returns "${k}:${compactJson(v)}".
func SerializerTypeId[T any](serializer Serializer[T]) string {
	v, err := fastjson.Parse(serializer.TypeDescriptor().AsJson())
	if err != nil {
		return "unknown"
	}
	sig := v.Get("type")
	if sig == nil {
		return "unknown"
	}
	kindVal := sig.Get("kind")
	valVal := sig.Get("value")
	if kindVal == nil || kindVal.Type() != fastjson.TypeString {
		return "unknown"
	}
	kindBytes, _ := kindVal.StringBytes()
	kind := string(kindBytes)
	if valVal == nil {
		return kind + ":null"
	}
	if valVal.Type() == fastjson.TypeString {
		valBytes, _ := valVal.StringBytes()
		return kind + ":" + string(valBytes)
	}
	return kind + ":" + string(valVal.MarshalTo(nil))
}

// EncodeErrorDetailsBase64 encodes a slice of [PackedErrorDetail] into the
// canonical Base64 binary wire format:
// `[count: u16 BE]` followed by `count` entries of
// `[typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload bytes]`.
func EncodeErrorDetailsBase64(details []PackedErrorDetail) string {
	if len(details) == 0 {
		return ""
	}
	totalLen := 2
	for _, d := range details {
		totalLen += 2 + len(d.TypeId) + 4 + len(d.Payload)
	}
	buf := make([]byte, totalLen)
	binary.BigEndian.PutUint16(buf[0:2], uint16(len(details)))
	offset := 2
	for _, d := range details {
		binary.BigEndian.PutUint16(buf[offset:offset+2], uint16(len(d.TypeId)))
		offset += 2
		copy(buf[offset:offset+len(d.TypeId)], d.TypeId)
		offset += len(d.TypeId)
		binary.BigEndian.PutUint32(buf[offset:offset+4], uint32(len(d.Payload)))
		offset += 4
		copy(buf[offset:offset+len(d.Payload)], d.Payload)
		offset += len(d.Payload)
	}
	return base64.StdEncoding.EncodeToString(buf)
}

// DecodeErrorDetailsBase64 decodes the canonical Base64 binary wire format back
// into a slice of [PackedErrorDetail].
func DecodeErrorDetailsBase64(b64 string) ([]PackedErrorDetail, error) {
	if b64 == "" {
		return nil, nil
	}
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		// Also accept RawStdEncoding (unpadded) for maximum interop tolerance.
		raw, err = base64.RawStdEncoding.DecodeString(b64)
		if err != nil {
			return nil, fmt.Errorf("skir: invalid base64 error details: %w", err)
		}
	}
	if len(raw) < 2 {
		return nil, fmt.Errorf("skir: truncated error details header")
	}
	count := int(binary.BigEndian.Uint16(raw[0:2]))
	offset := 2
	out := make([]PackedErrorDetail, 0, count)
	for i := 0; i < count; i++ {
		if offset+2 > len(raw) {
			return nil, fmt.Errorf("skir: truncated error detail typeId length")
		}
		typeIdLen := int(binary.BigEndian.Uint16(raw[offset : offset+2]))
		offset += 2
		if offset+typeIdLen > len(raw) {
			return nil, fmt.Errorf("skir: truncated error detail typeId")
		}
		typeId := string(raw[offset : offset+typeIdLen])
		offset += typeIdLen
		if offset+4 > len(raw) {
			return nil, fmt.Errorf("skir: truncated error detail payload length")
		}
		payloadLen := int(binary.BigEndian.Uint32(raw[offset : offset+4]))
		offset += 4
		if payloadLen < 0 || offset+payloadLen > len(raw) {
			return nil, fmt.Errorf("skir: truncated error detail payload")
		}
		payload := make([]byte, payloadLen)
		copy(payload, raw[offset:offset+payloadLen])
		offset += payloadLen
		out = append(out, PackedErrorDetail{
			TypeId:  typeId,
			Payload: payload,
		})
	}
	return out, nil
}

// ─────────────────────────────────────────────────────────────────────────────
// RpcError
// ─────────────────────────────────────────────────────────────────────────────

// RpcError represents a structured SkirRPC error returned by a handler,
// interceptor, or RPC client.
//
// Handlers on both [Service] (HTTP/1.1) and RpcServer (HTTP/2) can return an
// *RpcError with any of the 16 canonical [RpcErrorCode] values, optional
// response/trailing [Headers], and typed Skir error details attached via
// [WithErrorDetail].
type RpcError struct {
	// Code is the canonical SkirRPC error code (one of the 16 non-OK codes).
	Code RpcErrorCode
	// StatusCode is the HTTP status code associated with this error (retained
	// for backward compatibility with legacy ServiceClient callers; 0 indicates
	// a network-level failure when constructed without a Code).
	StatusCode int
	// Message is the human-readable error description.
	Message string
	// Headers contains trailing or response headers associated with this error.
	Headers Headers
	// Cause is the optional underlying error that triggered this RpcError.
	Cause error

	details []PackedErrorDetail
}

// NewRpcError constructs an [*RpcError] with the given canonical [RpcErrorCode]
// and human-readable message.
func NewRpcError(code RpcErrorCode, message string) *RpcError {
	return &RpcError{
		Code:       code,
		StatusCode: code.HttpStatus(),
		Message:    message,
	}
}

// Error implements the standard error interface.
func (e *RpcError) Error() string {
	if e.Code != "" {
		if e.Message != "" {
			return fmt.Sprintf("rpc error (%s): %s", e.Code, e.Message)
		}
		return fmt.Sprintf("rpc error (%s)", e.Code)
	}
	if e.StatusCode != 0 {
		return fmt.Sprintf("rpc error %d: %s", e.StatusCode, e.Message)
	}
	return "rpc error: " + e.Message
}

// Unwrap returns the underlying Cause for compatibility with [errors.Is] and
// [errors.As].
func (e *RpcError) Unwrap() error {
	return e.Cause
}

// WithHeaders attaches response/trailing headers to e and returns e.
func (e *RpcError) WithHeaders(headers Headers) *RpcError {
	e.Headers = headers.Clone()
	return e
}

// WithCause attaches an underlying cause error to e and returns e.
func (e *RpcError) WithCause(cause error) *RpcError {
	e.Cause = cause
	return e
}

// WithRawDetails appends pre-packed error details to e and returns e.
func (e *RpcError) WithRawDetails(details []PackedErrorDetail) *RpcError {
	for _, d := range details {
		cp := make([]byte, len(d.Payload))
		copy(cp, d.Payload)
		e.details = append(e.details, PackedErrorDetail{
			TypeId:  d.TypeId,
			Payload: cp,
		})
	}
	return e
}

// RawDetails returns a defensive copy of all packed error details attached to e.
func (e *RpcError) RawDetails() []PackedErrorDetail {
	if len(e.details) == 0 {
		return nil
	}
	out := make([]PackedErrorDetail, len(e.details))
	for i, d := range e.details {
		cp := make([]byte, len(d.Payload))
		copy(cp, d.Payload)
		out[i] = PackedErrorDetail{
			TypeId:  d.TypeId,
			Payload: cp,
		}
	}
	return out
}

// WithErrorDetail attaches a typed Skir error detail to err and returns err
// for fluent chaining.
//
// Example:
//
//	return skir_client.WithErrorDetail(
//		skir_client.NewRpcError(skir_client.RpcErrorCodeResourceExhausted, "quota exceeded"),
//		errors.QuotaFailureSerializer(),
//		quotaFailure,
//	)
func WithErrorDetail[T any](err *RpcError, serializer Serializer[T], detail T) *RpcError {
	if err == nil {
		return nil
	}
	payload := []byte(serializer.ToJson(detail))
	err.details = append(err.details, PackedErrorDetail{
		TypeId:  SerializerTypeId(serializer),
		Payload: payload,
	})
	return err
}

// GetErrorDetail returns the first typed detail matching serializer attached to
// err, along with true if found and successfully decoded.
func GetErrorDetail[T any](err *RpcError, serializer Serializer[T]) (T, bool) {
	var zero T
	if err == nil || len(err.details) == 0 {
		return zero, false
	}
	wantTypeId := SerializerTypeId(serializer)
	for _, d := range err.details {
		if d.TypeId != wantTypeId {
			continue
		}
		val, decErr := serializer.FromBytes(d.Payload, KeepUnrecognizedValues{})
		if decErr == nil {
			return val, true
		}
	}
	return zero, false
}

// GetErrorDetails returns all typed details matching serializer attached to err.
func GetErrorDetails[T any](err *RpcError, serializer Serializer[T]) []T {
	if err == nil || len(err.details) == 0 {
		return nil
	}
	wantTypeId := SerializerTypeId(serializer)
	var out []T
	for _, d := range err.details {
		if d.TypeId != wantTypeId {
			continue
		}
		val, decErr := serializer.FromBytes(d.Payload, KeepUnrecognizedValues{})
		if decErr == nil {
			out = append(out, val)
		}
	}
	return out
}
