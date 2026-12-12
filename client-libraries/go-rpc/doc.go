// Package skirrpc provides an HTTP/2 SkirRPC server and multiplexed streaming
// client for Go, built directly on net/http with zero extra third-party
// networking dependencies.
//
// It supports unary, response-streaming, request-streaming, and bidirectional
// streaming RPCs, browser fetch() compatibility without Envoy/gRPC-Web,
// deadlines, retries, DNS load balancing, TLS/mTLS, health checks, and
// built-in interactive RPC Studio (?studio).
//
// Documentation: https://skir.build/docs/skirrpc
package skirrpc
