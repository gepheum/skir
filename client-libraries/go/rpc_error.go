package skir_client

import (
	"fmt"
	"strings"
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
// RpcError
// ─────────────────────────────────────────────────────────────────────────────

// RpcError represents a structured SkirRPC error returned by a handler,
// interceptor, or RPC client.
//
// Handlers on both [Service] (HTTP/1.1) and RpcServer (HTTP/2) can return an
// *RpcError with any of the 16 canonical [RpcErrorCode] values, optional
// response/trailing [Headers], and an optional UTF-8 Detail string (e.g.
// serialized Skir JSON).
type RpcError struct {
	// Code is the canonical SkirRPC error code (one of the 16 non-OK codes).
	Code RpcErrorCode
	// StatusCode is the HTTP status code associated with this error (retained
	// for backward compatibility with legacy ServiceClient callers; 0 indicates
	// a network-level failure when constructed without a Code).
	StatusCode int
	// Message is the human-readable error description.
	Message string
	// Detail is an optional structured detail payload (e.g., JSON-serialized Skir value).
	Detail string
	// Headers contains trailing or response headers associated with this error.
	Headers Headers
	// Cause is the optional underlying error that triggered this RpcError.
	Cause error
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

// WithDetail attaches an optional detail string to e and returns e.
func (e *RpcError) WithDetail(detail string) *RpcError {
	e.Detail = detail
	return e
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
