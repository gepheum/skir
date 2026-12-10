// SkirRPC HTTP/2 & streaming C++ library (`skir-rpc`)

#ifndef SKIR_RPC_H_
#define SKIR_RPC_H_

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <memory>
#include <mutex>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "absl/container/flat_hash_set.h"
#include "absl/status/status.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/string_view.h"
#include "absl/time/time.h"
#include "absl/types/optional.h"
#include "skir.h"

namespace skir {
namespace rpc {

// =============================================================================
// Re-exports from `skir::service` (`skir-client`)
// =============================================================================

using ::skir::UnrecognizedValuesPolicy;
using ::skir::service::AnyMethod;
using ::skir::service::BidiStreamingMethod;
using ::skir::service::CancellationSource;
using ::skir::service::CancellationToken;
using ::skir::service::FormatTimeoutHeader;
using ::skir::service::GetSerializerTypeId;
using ::skir::service::Headers;
using ::skir::service::HttpHeaders;
using ::skir::service::HttpStatusToRpcErrorCode;
using ::skir::service::MakeMethod;
using ::skir::service::Method;
using ::skir::service::MethodMetadata;
using ::skir::service::MethodTraits;
using ::skir::service::PackedErrorDetail;
using ::skir::service::ParseRpcErrorCode;
using ::skir::service::ParseTimeoutHeader;
using ::skir::service::RequestStreamingMethod;
using ::skir::service::ResponseStreamingMethod;
using ::skir::service::RpcError;
using ::skir::service::RpcErrorCode;
using ::skir::service::RpcErrorCodeToHttpStatus;
using ::skir::service::RpcErrorCodeToString;
using ::skir::service::RpcResult;
using ::skir::service::SimpleCallOptions;
using ::skir::service::SimpleRpcClient;
using ::skir::service::SimpleRpcClientOptions;

// =============================================================================
// Wire Framing & Compression (`application/skir`)
// =============================================================================

// Canonical MIME content-type for framed SkirRPC streams.
inline constexpr absl::string_view kContentTypeSkir = "application/skir";

// Frame flag bit 0 (`0x01`): payload is compressed with negotiated
// `skir-encoding`.
inline constexpr uint8_t kFrameFlagCompressed = 0x01;

// Frame flag bit 1 (`0x02`): terminal End-Of-Stream status & trailing metadata
// JSON envelope frame.
inline constexpr uint8_t kFrameFlagEndStream = 0x02;

// Default maximum uncompressed message payload size (4 MiB, matching gRPC).
inline constexpr size_t kDefaultMaxMessageBytes = 4 * 1024 * 1024;

// Default minimum uncompressed message size before applying compression.
inline constexpr size_t kDefaultCompressionMinBytes = 256;

// Message serialization format inside `application/skir` message frames.
// Inbound messages always decode both Skir binary (`"skir"`) and UTF-8 JSON
// payloads transparently via `skir::Parse<T>`.
enum class PayloadFormat {
  // Compact Skir dense JSON format (`skir::ToDenseJson`), used for HTTP/1.1
  // unary responses.
  kJson,
  // Compact Skir binary format (`skir::ToBytes`), default for framed
  // `application/skir` messages across all SkirRPC languages.
  kBinary,
  // Human-readable pretty-printed Skir JSON (`skir::ToReadableJson`), used for
  // `:readable:` / JSON-object HTTP/1.1 requests (e.g. Skir Studio).
  kReadableJson,
};

// Pluggable message compression codec (`"identity"`, `"gzip"`, `"deflate"`, or
// custom codecs such as Zstandard / Snappy / LZ4).
class CompressionCodec {
public:
  virtual ~CompressionCodec() = default;

  // Canonical wire encoding name (e.g. `"gzip"`, `"deflate"`, `"zstd"`).
  virtual absl::string_view name() const = 0;

  // Compresses `uncompressed` bytes.
  virtual RpcResult<std::string>
  Compress(absl::string_view uncompressed) const = 0;

  // Decompresses `compressed` bytes while strictly bounding decompressed output
  // to at most `max_output_bytes` (must return
  // `RpcError(RpcErrorCode::kResourceExhausted, ...)` if exceeded).
  virtual RpcResult<std::string> Decompress(absl::string_view compressed,
                                            size_t max_output_bytes) const = 0;
};

// Creates a custom `CompressionCodec` from lambdas/functions.
std::shared_ptr<CompressionCodec> MakeCompressionCodec(
    std::string name,
    std::function<RpcResult<std::string>(absl::string_view)> compress_fn,
    std::function<RpcResult<std::string>(absl::string_view, size_t)>
        decompress_fn);

// Built-in codecs (`"identity"`, `"gzip"`, `"deflate"`).
std::shared_ptr<CompressionCodec> IdentityCompressionCodec();
std::shared_ptr<CompressionCodec> GzipCompressionCodec();
std::shared_ptr<CompressionCodec> DeflateCompressionCodec();

// Terminal End-Of-Stream status & trailing headers decoded from a `0x02` frame.
struct EndStreamEnvelope {
  // `absl::nullopt` indicates OK (`code == 0`).
  absl::optional<RpcErrorCode> error_code;
  std::string message;
  std::vector<PackedErrorDetail> details;
  Headers trailers;

  bool ok() const { return !error_code.has_value(); }
};

// Decoded frame emitted by `FrameDecoder::Push`.
struct DecodedFrame {
  bool is_end_stream = false;
  std::string payload;
  EndStreamEnvelope end_stream;
};

// Encodes an uncompressed message payload into a 5-byte length-prefixed
// `application/skir` frame (`[flags: u8][length: u32 BE][payload]`).
RpcResult<std::string>
EncodeEnvelopeFrame(absl::string_view uncompressed_payload,
                    const CompressionCodec *codec = nullptr,
                    size_t compression_min_bytes = kDefaultCompressionMinBytes,
                    size_t max_send_message_bytes = kDefaultMaxMessageBytes);

// Encodes a terminal `0x02` End-Of-Stream status & trailing metadata frame.
RpcResult<std::string>
EncodeEndStreamFrame(const EndStreamEnvelope &envelope,
                     const CompressionCodec *codec = nullptr,
                     size_t compression_min_bytes = kDefaultCompressionMinBytes,
                     size_t max_send_message_bytes = kDefaultMaxMessageBytes);

// Stateful streaming decoder for 5-byte length-prefixed `application/skir`
// frames. Handles arbitrary TCP/HTTP/2 chunk splits, streaming decompression
// with zip-bomb protection, and `0x02` End-Of-Stream envelopes.
class FrameDecoder {
public:
  explicit FrameDecoder(
      size_t max_receive_message_bytes = kDefaultMaxMessageBytes,
      std::shared_ptr<const CompressionCodec> codec = nullptr);

  bool has_received_end_stream() const { return end_stream_received_; }

  // Appends an incoming `DATA` chunk and returns all complete decoded frames.
  RpcResult<std::vector<DecodedFrame>> Push(absl::string_view chunk);

  // Must be called when the transport stream reaches EOF to ensure no partial
  // trailing frame bytes remain (`RpcErrorCode::kDataLoss`).
  RpcResult<void> Finish() const;

private:
  size_t max_receive_message_bytes_;
  std::shared_ptr<const CompressionCodec> codec_;
  std::string buffer_;
  size_t read_offset_ = 0;
  bool end_stream_received_ = false;
};

// =============================================================================
// Built-in Health Service (`skir.health.Check` / `skir.health.Watch`)
// =============================================================================

enum class ServingStatus {
  kServing,
  kNotServing,
  kUnknown,
  kServiceUnknown,
};

absl::string_view ServingStatusToString(ServingStatus status);
absl::optional<ServingStatus> ParseServingStatus(absl::string_view raw);

// Built-in Health Check unary method (`service_name: string -> string`).
// Method number `-1` is reserved for SkirRPC health checks.
inline Method<std::string, std::string> HealthCheckMethod() {
  return Method<std::string, std::string>{
      "skir.health.Check",
      -1,
      "Checks the serving health status of a named service (or '' for the "
      "overall server).",
  };
}

// Built-in Health Watch response-streaming method
// (`service_name: string -> stream string`).
// Method number `-2` is reserved for SkirRPC health watches.
inline ResponseStreamingMethod<std::string, std::string> HealthWatchMethod() {
  return ResponseStreamingMethod<std::string, std::string>{
      "skir.health.Watch",
      -2,
      "Streams serving health status updates for a named service (or '' for "
      "the overall server).",
  };
}

// =============================================================================
// TLS / mTLS & CORS Configuration
// =============================================================================

// Server-side TLS / mTLS configuration (OpenSSL, ALPN `"h2"` and `"http/1.1"`).
struct TlsServerOptions {
  // PEM-encoded server certificate chain (inline PEM text). If empty, loaded
  // from `cert_pem_file`.
  std::string cert_pem;
  // PEM-encoded server private key (inline PEM text). If empty, loaded from
  // `key_pem_file`.
  std::string key_pem;
  // Optional PEM-encoded CA bundle for verifying client certificates (mTLS).
  // If empty, loaded from `ca_pem_file` if specified.
  std::string ca_pem;

  // Optional file-path alternatives to inline PEM strings.
  std::string cert_pem_file;
  std::string key_pem_file;
  std::string ca_pem_file;

  // When `true`, requires and verifies client TLS certificates (mTLS).
  bool require_client_cert = false;
};

// Client-side TLS / mTLS configuration (OpenSSL, ALPN `"h2"`).
struct TlsClientOptions {
  // Optional PEM-encoded CA bundle used to verify the server certificate. When
  // both `ca_pem` and `ca_pem_file` are empty, uses the system default CA
  // trust store.
  std::string ca_pem;
  // Optional PEM-encoded client certificate chain for mutual TLS (mTLS).
  std::string cert_pem;
  // Optional PEM-encoded client private key for mutual TLS (mTLS).
  std::string key_pem;

  // Optional file-path alternatives to inline PEM strings.
  std::string ca_pem_file;
  std::string cert_pem_file;
  std::string key_pem_file;

  // Optional SNI and hostname verification override (useful when connecting via
  // IP literal or `dns+https:///`).
  std::string server_name_override;

  // Disables server certificate verification (for testing only).
  bool insecure_skip_verify = false;
};

// CORS configuration for browser `WebStreamingRpcClient` and Skir Studio
// requests served by `RpcServer`.
struct CorsConfig {
  bool enabled = true;
  std::vector<std::string> allowed_origins = {"*"};
  std::vector<std::string> allowed_headers = {"*"};
  std::vector<std::string> exposed_headers = {"*"};
  bool allow_credentials = false;
  int max_age_seconds = 86400;
};

// Bound address metadata once `RpcServer::Start` succeeds.
struct BoundServerAddress {
  std::string host;
  int port = 0;
  std::string base_path = "/";
  std::string protocol = "http";
  // Full base URL suitable for passing directly to `StreamingRpcClient` or
  // `SimpleRpcClient`.
  std::string url;
};

// =============================================================================
// Internal Type-Erased Transport Interfaces
// =============================================================================

namespace internal {

class RawStreamReader {
public:
  virtual ~RawStreamReader() = default;
  // Returns `absl::nullopt` on clean client `END_STREAM`.
  virtual RpcResult<absl::optional<std::string>> NextRawPayload() = 0;
};

class RawStreamWriter {
public:
  virtual ~RawStreamWriter() = default;
  virtual RpcResult<void> WriteRawPayload(absl::string_view payload) = 0;
  virtual void FlushHeaders() = 0;
  virtual void Close() = 0;
  virtual bool IsCancelled() const = 0;
};

struct RawServerCallContext {
  MethodMetadata method;
  Headers request_headers;
  Headers response_headers;
  Headers response_trailers;
  absl::optional<absl::Time> deadline;
  CancellationToken cancel_token;
  std::string peer;
  std::string authority;
  std::string protocol;
  std::string tls_peer_subject;
  PayloadFormat outbound_format = PayloadFormat::kBinary;
  std::function<void()> flush_headers_fn;
  std::shared_ptr<void> auth_holder;
};

using RawHandlerFn = std::function<RpcResult<void>(
    RawServerCallContext &, RawStreamReader &, RawStreamWriter &)>;

using RawServerInterceptorFn =
    std::function<RpcResult<void>(RawServerCallContext &, RawStreamReader &,
                                  RawStreamWriter &, const RawHandlerFn &)>;

struct RawServerConfig {
  std::string host = "127.0.0.1";
  int port = 0;
  std::string base_path = "/";
  absl::optional<TlsServerOptions> tls;
  bool keep_unrecognized_values = false;
  int max_nesting_depth = 128;
  bool can_send_unknown_error_message = false;
  std::function<bool(const RawServerCallContext &, absl::string_view)>
      can_send_unknown_error_predicate;
  std::function<void(const RawServerCallContext &, absl::string_view)>
      error_logger;
  std::function<RpcResult<std::shared_ptr<void>>(const Headers &,
                                                 RawServerCallContext &)>
      auth_extractor;
  size_t max_receive_message_bytes = kDefaultMaxMessageBytes;
  size_t max_send_message_bytes = kDefaultMaxMessageBytes;
  std::string response_compression;
  size_t min_compression_bytes = kDefaultCompressionMinBytes;
  std::vector<std::shared_ptr<CompressionCodec>> compression_codecs;
  PayloadFormat payload_format = PayloadFormat::kBinary;
  uint32_t max_concurrent_streams = 256;
  bool enable_health_service = true;
  CorsConfig cors;
  std::string studio_app_js_url =
      "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";
  bool expose_schema = true;
};

class RpcServerEngine {
public:
  explicit RpcServerEngine(RawServerConfig config);
  ~RpcServerEngine();

  RpcServerEngine(const RpcServerEngine &) = delete;
  RpcServerEngine &operator=(const RpcServerEngine &) = delete;

  void RegisterMethod(MethodMetadata metadata,
                      skir_internal::MethodDescriptor descriptor,
                      bool is_builtin, RawHandlerFn handler);
  void AddInterceptor(RawServerInterceptorFn interceptor);
  void SetHealthStatus(absl::string_view service, ServingStatus status);

  absl::Status Start(absl::optional<std::string> host_override = absl::nullopt,
                     absl::optional<int> port_override = absl::nullopt);
  void Shutdown(absl::Duration grace_period);

  int port() const;
  std::string url() const;
  BoundServerAddress address() const;

  struct Impl;

private:
  std::unique_ptr<Impl> impl_;
};

template <typename T>
std::string SerializePayload(const T &msg, PayloadFormat format) {
  if (format == PayloadFormat::kReadableJson) {
    return skir::ToReadableJson(msg);
  }
  if (format == PayloadFormat::kJson) {
    return skir::ToDenseJson(msg);
  }
  return std::move(skir::ToBytes(msg)).as_string();
}

template <typename T>
RpcResult<T> DeserializePayload(absl::string_view payload,
                                bool keep_unrecognized_values,
                                int max_nesting_depth = -1) {
  const UnrecognizedValuesPolicy policy = keep_unrecognized_values
                                              ? UnrecognizedValuesPolicy::kKeep
                                              : UnrecognizedValuesPolicy::kDrop;
  absl::StatusOr<T> parsed = skir::Parse<T>(payload, policy, max_nesting_depth);
  if (!parsed.ok()) {
    return RpcError(RpcErrorCode::kInvalidArgument,
                    absl::StrCat("Failed to decode Skir message: ",
                                 parsed.status().message()));
  }
  return *std::move(parsed);
}

template <>
inline RpcResult<ServingStatus>
DeserializePayload<ServingStatus>(absl::string_view payload,
                                  bool keep_unrecognized_values,
                                  int max_nesting_depth) {
  RpcResult<std::string> raw = DeserializePayload<std::string>(
      payload, keep_unrecognized_values, max_nesting_depth);
  if (!raw.ok()) {
    return std::move(raw).error();
  }
  return ParseServingStatus(*raw).value_or(ServingStatus::kUnknown);
}

} // namespace internal

// =============================================================================
// Server Call Context, Stream Readers/Writers & Interceptors
// =============================================================================

// Server-side per-call context passed to every `RpcServer` method handler and
// `ServerInterceptor`.
template <typename AuthMeta = Headers> class ServerCallContext {
public:
  ServerCallContext(internal::RawServerCallContext *raw, AuthMeta *auth_ptr)
      : raw_(*raw), auth_(*auth_ptr), method(raw->method),
        request_headers(raw->request_headers),
        response_headers(raw->response_headers),
        response_trailers(raw->response_trailers), deadline(raw->deadline),
        cancel_token(raw->cancel_token), peer(raw->peer),
        authority(raw->authority), protocol(raw->protocol),
        tls_peer_subject(raw->tls_peer_subject), auth(*auth_ptr) {}

  const std::string &method_name() const { return method.name; }
  int64_t method_number() const { return method.number; }

  // Returns true if the client cancelled the stream or the deadline expired.
  bool IsCancelled() const { return cancel_token.IsCancelled(); }

  // Remaining time before `deadline`, or `absl::nullopt` if unbounded.
  absl::optional<absl::Duration> RemainingTime() const {
    if (!deadline.has_value()) {
      return absl::nullopt;
    }
    const absl::Duration rem = *deadline - absl::Now();
    return rem > absl::ZeroDuration() ? rem : absl::ZeroDuration();
  }

  // Explicitly flushes initial HTTP response headers before the first response
  // message is written.
  void FlushResponseHeaders() {
    if (raw_.flush_headers_fn) {
      raw_.flush_headers_fn();
    }
  }

  internal::RawServerCallContext &raw_context() { return raw_; }
  const internal::RawServerCallContext &raw_context() const { return raw_; }

private:
  internal::RawServerCallContext &raw_;
  AuthMeta &auth_;

public:
  const MethodMetadata &method;
  const Headers &request_headers;
  Headers &response_headers;
  Headers &response_trailers;
  const absl::optional<absl::Time> &deadline;
  const CancellationToken &cancel_token;
  const std::string &peer;
  const std::string &authority;
  const std::string &protocol;
  const std::string &tls_peer_subject;
  AuthMeta &auth;
};

// Typed server-side inbound message reader for request-streaming and
// bidirectional-streaming RPC handlers.
template <typename Request> class RequestStreamReader {
public:
  RequestStreamReader(internal::RawStreamReader *raw,
                      bool keep_unrecognized_values, int max_nesting_depth = -1)
      : raw_(*raw), keep_unrecognized_values_(keep_unrecognized_values),
        max_nesting_depth_(max_nesting_depth) {}

  // Blocks until the next request message arrives, `absl::nullopt` on clean
  // client `END_STREAM`, or an `RpcError` if the stream failed or was
  // cancelled.
  RpcResult<absl::optional<Request>> Next() {
    RpcResult<absl::optional<std::string>> next_raw = raw_.NextRawPayload();
    if (!next_raw.ok()) {
      return std::move(next_raw).error();
    }
    if (!next_raw.value().has_value()) {
      return absl::optional<Request>(absl::nullopt);
    }
    RpcResult<Request> decoded = internal::DeserializePayload<Request>(
        **next_raw, keep_unrecognized_values_, max_nesting_depth_);
    if (!decoded.ok()) {
      return std::move(decoded).error();
    }
    return absl::optional<Request>(std::move(decoded).value());
  }

private:
  internal::RawStreamReader &raw_;
  bool keep_unrecognized_values_;
  int max_nesting_depth_;
};

// Typed server-side outbound message writer for response-streaming and
// bidirectional-streaming RPC handlers.
template <typename Response> class ResponseStreamWriter {
public:
  ResponseStreamWriter(internal::RawStreamWriter *raw, PayloadFormat format)
      : raw_(*raw), format_(format) {}

  // Serializes and sends a single response message frame on the stream.
  RpcResult<void> Write(const Response &message) {
    if (closed_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "ResponseStreamWriter is already closed");
    }
    const std::string bytes = internal::SerializePayload(message, format_);
    return raw_.WriteRawPayload(bytes);
  }

  // Explicitly flushes initial HTTP response headers before writing messages.
  void FlushHeaders() { raw_.FlushHeaders(); }

  // Marks normal completion of response writes (idempotent).
  void Close() {
    closed_ = true;
    raw_.Close();
  }

  // Returns true if the client cancelled the stream or the deadline expired.
  bool IsCancelled() const { return raw_.IsCancelled(); }

private:
  internal::RawStreamWriter &raw_;
  PayloadFormat format_;
  bool closed_ = false;
};

// Adapts an imperative push-based streaming callback `(input, writer, ctx)`
// so `writer.Close()` is always invoked on normal return and any returned
// `RpcError` aborts the stream cleanly.
//
// Example:
//   server.AddResponseStreamingMethod(
//       WatchUsers,
//       UsingStreamWriter<WatchReq, UserEvent, Headers>(
//           [](const WatchReq& req,
//              ResponseStreamWriter<UserEvent>& writer,
//              ServerCallContext<Headers>& ctx) -> RpcResult<void> {
//             return writer.Write(event);
//           }));
template <typename Input, typename Response, typename AuthMeta = Headers,
          typename Fn>
auto UsingStreamWriter(Fn &&fn) {
  auto owned_fn = std::forward<Fn>(fn);
  return [owned_fn = std::move(owned_fn)](
             Input input, ResponseStreamWriter<Response> &writer,
             ServerCallContext<AuthMeta> &ctx) -> RpcResult<void> {
    using Ret =
        std::decay_t<std::invoke_result_t<const decltype(owned_fn) &, Input,
                                          ResponseStreamWriter<Response> &,
                                          ServerCallContext<AuthMeta> &>>;
    if constexpr (std::is_void_v<Ret>) {
      owned_fn(std::forward<Input>(input), writer, ctx);
      writer.Close();
      return RpcResult<void>::Ok();
    } else {
      RpcResult<void> res = owned_fn(std::forward<Input>(input), writer, ctx);
      writer.Close();
      return res;
    }
  };
}

// Type-erased message stream views passed to `ServerInterceptor::Intercept`.
using InterceptedServerReader = internal::RawStreamReader;
using InterceptedServerWriter = internal::RawStreamWriter;

// Unified server-side RPC interceptor supporting unary and streaming RPCs.
template <typename AuthMeta = Headers> class ServerInterceptor {
public:
  using NextFn = std::function<RpcResult<void>(ServerCallContext<AuthMeta> &,
                                               InterceptedServerReader &,
                                               InterceptedServerWriter &)>;

  virtual ~ServerInterceptor() = default;

  virtual RpcResult<void> Intercept(ServerCallContext<AuthMeta> &context,
                                    InterceptedServerReader &reader,
                                    InterceptedServerWriter &writer,
                                    const NextFn &next) = 0;
};

// Creates a `ServerInterceptor<AuthMeta>` from a lambda or `std::function`.
template <typename AuthMeta = Headers, typename Fn>
std::shared_ptr<ServerInterceptor<AuthMeta>> MakeServerInterceptor(Fn &&fn) {
  class LambdaServerInterceptor final : public ServerInterceptor<AuthMeta> {
  public:
    explicit LambdaServerInterceptor(std::decay_t<Fn> f) : fn_(std::move(f)) {}
    RpcResult<void> Intercept(
        ServerCallContext<AuthMeta> &context, InterceptedServerReader &reader,
        InterceptedServerWriter &writer,
        const typename ServerInterceptor<AuthMeta>::NextFn &next) override {
      return fn_(context, reader, writer, next);
    }

  private:
    std::decay_t<Fn> fn_;
  };
  return std::make_shared<LambdaServerInterceptor>(std::forward<Fn>(fn));
}

// =============================================================================
// Standalone HTTP/2 + HTTP/1.1 Server (`RpcServer<AuthMeta>`)
// =============================================================================

// Error information passed to `RpcServerOptions::error_logger` and
// `can_send_unknown_error_message_predicate`.
template <typename AuthMeta = Headers> struct ServerErrorInfo {
  MethodMetadata method;
  std::string error_message;
  const ServerCallContext<AuthMeta> *context = nullptr;
};

// Configuration options for `RpcServer<AuthMeta>`.
template <typename AuthMeta = Headers> struct RpcServerOptions {
  // Default bind host/interface if not specified in `Start(host, port)`.
  std::string host = "127.0.0.1";

  // Default TCP port (`0` selects an ephemeral port).
  int port = 0;

  // URL path prefix where RPC endpoints are mounted (e.g. `"/myapi"` or `"/"`).
  std::string base_path = "/";

  // Optional TLS / mTLS configuration. When omitted, runs cleartext single-port
  // auto-detection (`h2c` prior knowledge + HTTP/1.1).
  absl::optional<TlsServerOptions> tls;

  // Extracts typed `AuthMeta` from incoming request headers before invoking
  // method handlers. May return `RpcError` (e.g. `kUnauthenticated` or
  // `kPermissionDenied`) to reject the call immediately.
  std::function<RpcResult<AuthMeta>(const Headers &)> auth_extractor;

  // Context-aware `auth_extractor` receiving both incoming request headers and
  // the pre-auth `ServerCallContext<>` (exposing `peer`, `tls_peer_subject`,
  // `method`, `authority`, `protocol`, `deadline`, etc.). Takes precedence over
  // `auth_extractor` when set.
  std::function<RpcResult<AuthMeta>(const Headers &,
                                    const ServerCallContext<> &)>
      auth_extractor_with_context;

  // Server-side interceptors executed in registration order around every RPC.
  std::vector<std::shared_ptr<ServerInterceptor<AuthMeta>>> interceptors;

  // Whether to keep unrecognized values when deserializing requests.
  //
  // **WARNING:** Only enable this for data from trusted sources. Malicious
  // actors could inject fields with IDs not yet defined in your schema. If you
  // preserve this data and later define those IDs in a future schema version,
  // the injected data could be deserialized as valid fields, leading to
  // security vulnerabilities or data corruption.
  //
  // Defaults to `false`.
  bool keep_unrecognized_values = false;

  // Maximum allowed container nesting depth when deserializing incoming
  // request payloads (both Skir binary and JSON).
  //
  // Setting a non-negative limit protects the server from denial-of-service
  // attacks (such as stack overflow) caused by maliciously crafted, deeply
  // nested payloads. Requests exceeding this limit are rejected with
  // `INVALID_ARGUMENT` (framed) or HTTP 400 (HTTP/1.1 unary) before recursive
  // parsing occurs.
  //
  // Negative values disable the check. Defaults to `128`.
  int max_nesting_depth = 128;

  // Whether unexpected (non-`RpcError`, non-`service::Error`) error messages
  // may be exposed to clients. Defaults to `false` (masks as
  // `"internal server error"`).
  bool can_send_unknown_error_message = false;

  // Optional per-error predicate controlling whether an unknown error message
  // may be sent to the client.
  std::function<bool(const ServerErrorInfo<AuthMeta> &)>
      can_send_unknown_error_message_predicate;

  // Callback invoked whenever an unexpected error occurs in a handler.
  std::function<void(const ServerErrorInfo<AuthMeta> &)> error_logger;

  // Maximum inbound uncompressed message size in bytes (default 4 MiB).
  size_t max_receive_message_bytes = kDefaultMaxMessageBytes;

  // Maximum outbound uncompressed message size in bytes (default 4 MiB).
  size_t max_send_message_bytes = kDefaultMaxMessageBytes;

  // Preferred server response compression when accepted by client (`"gzip"`,
  // `"deflate"`, `"identity"`, or custom codec name).
  std::string response_compression;

  // Minimum uncompressed payload bytes before compressing a message frame.
  // Defaults to `256`.
  size_t min_compression_bytes = kDefaultCompressionMinBytes;

  // Custom compression codecs registered alongside built-in `gzip` and
  // `deflate`.
  std::vector<std::shared_ptr<CompressionCodec>> compression_codecs;

  // Default outbound message serialization format (`kJson` dense UTF-8 JSON by
  // default; inbound frames decode both UTF-8 JSON and Skir binary).
  PayloadFormat payload_format = PayloadFormat::kBinary;

  // HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` per connection (default `256`).
  uint32_t max_concurrent_streams = 256;

  // Enables built-in Health Check (`skir.health.Check`, `skir.health.Watch`,
  // `GET /healthz`). Defaults to `true`.
  bool enable_health_service = true;

  // CORS configuration for browser clients and Skir Studio.
  CorsConfig cors;

  // Custom URL for the Skir Studio standalone JS bundle.
  //
  // Only used when `expose_schema` is `true` (the default).
  std::string studio_app_js_url =
      "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

  // Whether to expose the service's method signatures and schema via the
  // `?list` reflection endpoint and the `?studio` (or empty query) Skir Studio
  // web UI.
  //
  // Set to `false` in production if you do not want clients to inspect your
  // service's schema or access Skir Studio. When `false`, requests to `?list`,
  // `?studio`, or an empty query return HTTP 404 (`"not found"`).
  //
  // Defaults to `true`.
  bool expose_schema = true;
};

// Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server built on `libnghttp2`
// and OpenSSL, serving as an unconditional wire superset of
// `skir::service::Service`.
//
// Supports:
// - HTTP/2 (`h2` via TLS/mTLS ALPN and cleartext `h2c` prior knowledge via
//   4-byte `"PRI "` preface auto-detection)
// - HTTP/1.1 unary (`POST` colon/JSON & `GET ?query`) and HTTP/1.1 chunked
//   `application/skir` streaming on the exact same TCP port
// - All 4 RPC modes: unary, response-streaming, request-streaming, and
//   full-duplex bidirectional streaming
// - Built-in Health Checking (`skir.health.Check`, `skir.health.Watch`,
//   `GET /healthz`), `?list` schema reflection, `?studio` interactive Skir
//   Studio UI, CORS preflight, compression (`gzip`, `deflate`, custom codecs),
//   deadlines, cooperative cancellation, interceptors, and graceful HTTP/2
//   `GOAWAY` draining.
template <typename AuthMeta = Headers> class RpcServer {
public:
  explicit RpcServer(RpcServerOptions<AuthMeta> options = {})
      : keep_unrecognized_values_(options.keep_unrecognized_values),
        max_nesting_depth_(options.max_nesting_depth),
        engine_(MakeRawConfig(options)) {
    for (const auto &ic : options.interceptors) {
      if (ic) {
        Use(ic);
      }
    }
  }

  // Appends a server interceptor.
  RpcServer &Use(std::shared_ptr<ServerInterceptor<AuthMeta>> interceptor) {
    if (!interceptor) {
      return *this;
    }
    engine_.AddInterceptor(
        [interceptor](internal::RawServerCallContext &raw_ctx,
                      internal::RawStreamReader &reader,
                      internal::RawStreamWriter &writer,
                      const internal::RawHandlerFn &next) -> RpcResult<void> {
          AuthMeta *auth_ptr = EnsureAuthPtr(raw_ctx);
          ServerCallContext<AuthMeta> typed_ctx(&raw_ctx, auth_ptr);
          return interceptor->Intercept(
              typed_ctx, reader, writer,
              [&raw_ctx, &next](
                  ServerCallContext<AuthMeta> &, InterceptedServerReader &r,
                  InterceptedServerWriter &w) { return next(raw_ctx, r, w); });
        });
    return *this;
  }

  template <
      typename Fn,
      std::enable_if_t<!std::is_convertible_v<
                           Fn, std::shared_ptr<ServerInterceptor<AuthMeta>>>,
                       int> = 0>
  RpcServer &Use(Fn &&interceptor_fn) {
    return Use(
        MakeServerInterceptor<AuthMeta>(std::forward<Fn>(interceptor_fn)));
  }

  // Updates the serving health status reported by `skir.health.Check`,
  // `skir.health.Watch`, and `GET /healthz`.
  RpcServer &SetHealthStatus(absl::string_view service, ServingStatus status) {
    engine_.SetHealthStatus(service, status);
    return *this;
  }

  // 1. Registers a unary RPC method (`(const Req&, ServerCallContext&) ->
  // RpcResult<Res>`, `ErrorOr<Res>`, `absl::StatusOr<Res>`, or `Res`).
  template <typename MethodDesc, typename Handler,
            std::enable_if_t<!MethodTraits<MethodDesc>::kRequestStream &&
                                 !MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  RpcServer &AddMethod(MethodDesc method, Handler &&handler) {
    using Traits = MethodTraits<MethodDesc>;
    using Req = typename Traits::request_type;
    using Res = typename Traits::response_type;
    const bool keep = keep_unrecognized_values_;
    const int max_depth = max_nesting_depth_;
    auto fn = std::forward<Handler>(handler);

    engine_.RegisterMethod(
        Traits::GetMetadata(method),
        skir_internal::MakeMethodDescriptor(method),
        /*is_builtin=*/false,
        [keep, max_depth, fn = std::move(fn)](
            internal::RawServerCallContext &raw_ctx,
            internal::RawStreamReader &reader,
            internal::RawStreamWriter &writer) -> RpcResult<void> {
          RpcResult<Req> req = ReadSingleRequest<Req>(reader, keep, max_depth,
                                                      raw_ctx.method.name);
          if (!req.ok()) {
            return std::move(req).error();
          }
          AuthMeta *auth_ptr = EnsureAuthPtr(raw_ctx);
          ServerCallContext<AuthMeta> ctx(&raw_ctx, auth_ptr);

          using RawRet =
              std::decay_t<std::invoke_result_t<const decltype(fn) &, Req,
                                                ServerCallContext<AuthMeta> &>>;
          if constexpr (skir_internal::is_rpc_result<RawRet>::value) {
            RpcResult<Res> res = fn(std::move(*req), ctx);
            if (!res.ok()) {
              return std::move(res).error();
            }
            return writer.WriteRawPayload(internal::SerializePayload(
                res.value(), raw_ctx.outbound_format));
          } else if constexpr (skir_internal::is_error_or<RawRet>::value) {
            skir::service::ErrorOr<Res> res = fn(std::move(*req), ctx);
            if (!res.ok()) {
              const auto &err = std::get<skir::service::Error>(res.variant());
              return RpcError(
                  HttpStatusToRpcErrorCode(static_cast<int>(err.code)),
                  err.message);
            }
            const Res &val = std::get<Res>(res.variant());
            return writer.WriteRawPayload(
                internal::SerializePayload(val, raw_ctx.outbound_format));
          } else if constexpr (skir_internal::is_status_or<RawRet>::value) {
            absl::StatusOr<Res> res = fn(std::move(*req), ctx);
            if (!res.ok()) {
              return MaskOrFormatUnknownError(raw_ctx, res.status().message());
            }
            return writer.WriteRawPayload(
                internal::SerializePayload(*res, raw_ctx.outbound_format));
          } else {
            Res val = fn(std::move(*req), ctx);
            return writer.WriteRawPayload(
                internal::SerializePayload(val, raw_ctx.outbound_format));
          }
        });
    return *this;
  }

  // 2. Registers a response-streaming (server-streaming) RPC method.
  // Accepts either:
  //   - `(const Req&, ResponseStreamWriter<Res>&, ServerCallContext&) ->
  //     RpcResult<void>` (or `void`)
  //   - `(const Req&, ServerCallContext&) -> RpcResult<std::vector<Res>>`
  template <typename MethodDesc, typename Handler>
  RpcServer &AddResponseStreamingMethod(MethodDesc method, Handler &&handler) {
    using Traits = MethodTraits<MethodDesc>;
    static_assert(!Traits::kRequestStream && Traits::kResponseStream,
                  "AddResponseStreamingMethod requires a "
                  "ResponseStreamingMethod descriptor.");
    using Req = typename Traits::request_type;
    using Res = typename Traits::response_type;
    MethodMetadata meta = Traits::GetMetadata(method);
    meta.request_stream = false;
    meta.response_stream = true;
    auto desc = skir_internal::MakeMethodDescriptor(method);
    desc.request_stream = false;
    desc.response_stream = true;

    const bool keep = keep_unrecognized_values_;
    const int max_depth = max_nesting_depth_;
    auto fn = std::forward<Handler>(handler);

    engine_.RegisterMethod(
        std::move(meta), std::move(desc), /*is_builtin=*/false,
        [keep, max_depth, fn = std::move(fn)](
            internal::RawServerCallContext &raw_ctx,
            internal::RawStreamReader &reader,
            internal::RawStreamWriter &writer) -> RpcResult<void> {
          RpcResult<Req> req = ReadSingleRequest<Req>(reader, keep, max_depth,
                                                      raw_ctx.method.name);
          if (!req.ok()) {
            return std::move(req).error();
          }
          AuthMeta *auth_ptr = EnsureAuthPtr(raw_ctx);
          ServerCallContext<AuthMeta> ctx(&raw_ctx, auth_ptr);
          ResponseStreamWriter<Res> typed_writer(&writer,
                                                 raw_ctx.outbound_format);

          if constexpr (std::is_invocable_v<const decltype(fn) &, Req,
                                            ResponseStreamWriter<Res> &,
                                            ServerCallContext<AuthMeta> &>) {
            using Ret = std::decay_t<std::invoke_result_t<
                const decltype(fn) &, Req, ResponseStreamWriter<Res> &,
                ServerCallContext<AuthMeta> &>>;
            if constexpr (std::is_void_v<Ret>) {
              fn(std::move(*req), typed_writer, ctx);
              typed_writer.Close();
              return RpcResult<void>::Ok();
            } else {
              RpcResult<void> res = fn(std::move(*req), typed_writer, ctx);
              typed_writer.Close();
              return res;
            }
          } else {
            RpcResult<std::vector<Res>> items = fn(std::move(*req), ctx);
            if (!items.ok()) {
              return std::move(items).error();
            }
            for (const Res &item : items.value()) {
              RpcResult<void> w = typed_writer.Write(item);
              if (!w.ok()) {
                return w;
              }
            }
            typed_writer.Close();
            return RpcResult<void>::Ok();
          }
        });
    return *this;
  }

  // Overload allowing `AddMethod` directly with `ResponseStreamingMethod`.
  template <typename MethodDesc, typename Handler,
            std::enable_if_t<!MethodTraits<MethodDesc>::kRequestStream &&
                                 MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  RpcServer &AddMethod(MethodDesc method, Handler &&handler) {
    return AddResponseStreamingMethod(std::move(method),
                                      std::forward<Handler>(handler));
  }

  // 3. Registers a request-streaming (client-streaming) RPC method:
  // `(RequestStreamReader<Req>&, ServerCallContext&) -> RpcResult<Res>`.
  template <typename MethodDesc, typename Handler>
  RpcServer &AddRequestStreamingMethod(MethodDesc method, Handler &&handler) {
    using Traits = MethodTraits<MethodDesc>;
    static_assert(Traits::kRequestStream && !Traits::kResponseStream,
                  "AddRequestStreamingMethod requires a "
                  "RequestStreamingMethod descriptor.");
    using Req = typename Traits::request_type;
    using Res = typename Traits::response_type;
    MethodMetadata meta = Traits::GetMetadata(method);
    meta.request_stream = true;
    meta.response_stream = false;
    auto desc = skir_internal::MakeMethodDescriptor(method);
    desc.request_stream = true;
    desc.response_stream = false;

    const bool keep = keep_unrecognized_values_;
    const int max_depth = max_nesting_depth_;
    auto fn = std::forward<Handler>(handler);

    engine_.RegisterMethod(
        std::move(meta), std::move(desc), /*is_builtin=*/false,
        [keep, max_depth, fn = std::move(fn)](
            internal::RawServerCallContext &raw_ctx,
            internal::RawStreamReader &reader,
            internal::RawStreamWriter &writer) -> RpcResult<void> {
          AuthMeta *auth_ptr = EnsureAuthPtr(raw_ctx);
          ServerCallContext<AuthMeta> ctx(&raw_ctx, auth_ptr);
          RequestStreamReader<Req> typed_reader(&reader, keep, max_depth);

          RpcResult<Res> res = fn(typed_reader, ctx);
          if (!res.ok()) {
            return std::move(res).error();
          }
          return writer.WriteRawPayload(
              internal::SerializePayload(res.value(), raw_ctx.outbound_format));
        });
    return *this;
  }

  // Overload allowing `AddMethod` directly with `RequestStreamingMethod`.
  template <typename MethodDesc, typename Handler,
            std::enable_if_t<MethodTraits<MethodDesc>::kRequestStream &&
                                 !MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  RpcServer &AddMethod(MethodDesc method, Handler &&handler) {
    return AddRequestStreamingMethod(std::move(method),
                                     std::forward<Handler>(handler));
  }

  // 4. Registers a bidirectional-streaming RPC method:
  // `(RequestStreamReader<Req>&, ResponseStreamWriter<Res>&,
  // ServerCallContext&) -> RpcResult<void>` (or `void`).
  template <typename MethodDesc, typename Handler>
  RpcServer &AddBidiStreamingMethod(MethodDesc method, Handler &&handler) {
    using Traits = MethodTraits<MethodDesc>;
    static_assert(Traits::kRequestStream && Traits::kResponseStream,
                  "AddBidiStreamingMethod requires a BidiStreamingMethod "
                  "descriptor.");
    using Req = typename Traits::request_type;
    using Res = typename Traits::response_type;
    MethodMetadata meta = Traits::GetMetadata(method);
    meta.request_stream = true;
    meta.response_stream = true;
    auto desc = skir_internal::MakeMethodDescriptor(method);
    desc.request_stream = true;
    desc.response_stream = true;

    const bool keep = keep_unrecognized_values_;
    const int max_depth = max_nesting_depth_;
    auto fn = std::forward<Handler>(handler);

    engine_.RegisterMethod(
        std::move(meta), std::move(desc), /*is_builtin=*/false,
        [keep, max_depth, fn = std::move(fn)](
            internal::RawServerCallContext &raw_ctx,
            internal::RawStreamReader &reader,
            internal::RawStreamWriter &writer) -> RpcResult<void> {
          AuthMeta *auth_ptr = EnsureAuthPtr(raw_ctx);
          ServerCallContext<AuthMeta> ctx(&raw_ctx, auth_ptr);
          RequestStreamReader<Req> typed_reader(&reader, keep, max_depth);
          ResponseStreamWriter<Res> typed_writer(&writer,
                                                 raw_ctx.outbound_format);

          using Ret = std::decay_t<std::invoke_result_t<
              const decltype(fn) &, RequestStreamReader<Req> &,
              ResponseStreamWriter<Res> &, ServerCallContext<AuthMeta> &>>;
          if constexpr (std::is_void_v<Ret>) {
            fn(typed_reader, typed_writer, ctx);
            typed_writer.Close();
            return RpcResult<void>::Ok();
          } else {
            RpcResult<void> res = fn(typed_reader, typed_writer, ctx);
            typed_writer.Close();
            return res;
          }
        });
    return *this;
  }

  // Overload allowing `AddMethod` directly with `BidiStreamingMethod`.
  template <typename MethodDesc, typename Handler,
            std::enable_if_t<MethodTraits<MethodDesc>::kRequestStream &&
                                 MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  RpcServer &AddMethod(MethodDesc method, Handler &&handler) {
    return AddBidiStreamingMethod(std::move(method),
                                  std::forward<Handler>(handler));
  }

  // Starts listening on the configured `host` and `port` (or optional
  // overrides). Pass `port = 0` to bind an ephemeral available port and query
  // `.port()` / `.url()`.
  absl::Status Start() { return engine_.Start(); }
  absl::Status Start(absl::string_view host, int port = 0) {
    return engine_.Start(std::string(host), port);
  }

  // Gracefully drains active RPCs (sending HTTP/2 `GOAWAY` to connected clients
  // and setting overall health `""` to `kNotServing`) before closing sockets.
  void Shutdown(absl::Duration grace_period = absl::Seconds(5)) {
    engine_.Shutdown(grace_period);
  }

  int port() const { return engine_.port(); }
  std::string url() const { return engine_.url(); }
  BoundServerAddress address() const { return engine_.address(); }

private:
  // Internal sentinel code tag carried on unknown absl::Status errors so the
  // engine applies `can_send_unknown_error_message` consistently.
  static RpcError
  MaskOrFormatUnknownError(const internal::RawServerCallContext &,
                           absl::string_view raw_msg) {
    Headers marker;
    marker.Set("x-skir-internal-unknown-error", "1");
    return RpcError(RpcErrorCode::kUnknown, raw_msg, std::move(marker));
  }

  static AuthMeta *EnsureAuthPtr(internal::RawServerCallContext &raw_ctx) {
    if (!raw_ctx.auth_holder) {
      if constexpr (std::is_same_v<AuthMeta, Headers>) {
        raw_ctx.auth_holder =
            std::make_shared<Headers>(raw_ctx.request_headers);
      } else if constexpr (std::is_default_constructible_v<AuthMeta>) {
        raw_ctx.auth_holder = std::make_shared<AuthMeta>();
      }
    }
    ABSL_CHECK(raw_ctx.auth_holder != nullptr)
        << "AuthMeta is not default-constructible and no auth_extractor was "
           "configured";
    return static_cast<AuthMeta *>(raw_ctx.auth_holder.get());
  }

  template <typename Req>
  static RpcResult<Req>
  ReadSingleRequest(internal::RawStreamReader &reader, bool keep_unrecognized,
                    int max_nesting_depth, absl::string_view method_name) {
    RpcResult<absl::optional<std::string>> first = reader.NextRawPayload();
    if (!first.ok()) {
      return std::move(first).error();
    }
    if (!first.value().has_value()) {
      return RpcError(RpcErrorCode::kInvalidArgument,
                      absl::StrCat("Missing request message for method '",
                                   method_name, "'"));
    }
    RpcResult<Req> decoded = internal::DeserializePayload<Req>(
        **first, keep_unrecognized, max_nesting_depth);
    if (!decoded.ok()) {
      return std::move(decoded).error();
    }
    RpcResult<absl::optional<std::string>> second = reader.NextRawPayload();
    if (!second.ok()) {
      return std::move(second).error();
    }
    if (second.value().has_value()) {
      return RpcError(
          RpcErrorCode::kInvalidArgument,
          absl::StrCat(
              "Method '", method_name,
              "' expects a single request message, received multiple"));
    }
    return std::move(decoded).value();
  }

  static internal::RawServerConfig
  MakeRawConfig(RpcServerOptions<AuthMeta> &opts) {
    internal::RawServerConfig raw;
    raw.host = std::move(opts.host);
    raw.port = opts.port;
    raw.base_path = std::move(opts.base_path);
    raw.tls = std::move(opts.tls);
    raw.keep_unrecognized_values = opts.keep_unrecognized_values;
    raw.max_nesting_depth = opts.max_nesting_depth;
    raw.can_send_unknown_error_message = opts.can_send_unknown_error_message;
    raw.max_receive_message_bytes = opts.max_receive_message_bytes;
    raw.max_send_message_bytes = opts.max_send_message_bytes;
    raw.response_compression = std::move(opts.response_compression);
    raw.min_compression_bytes = opts.min_compression_bytes;
    raw.compression_codecs = std::move(opts.compression_codecs);
    raw.payload_format = opts.payload_format;
    raw.max_concurrent_streams = opts.max_concurrent_streams;
    raw.enable_health_service = opts.enable_health_service;
    raw.cors = std::move(opts.cors);
    raw.studio_app_js_url = std::move(opts.studio_app_js_url);
    raw.expose_schema = opts.expose_schema;

    if (opts.auth_extractor_with_context) {
      auto extractor = std::move(opts.auth_extractor_with_context);
      raw.auth_extractor = [extractor = std::move(extractor)](
                               const Headers &headers,
                               internal::RawServerCallContext &raw_ctx)
          -> RpcResult<std::shared_ptr<void>> {
        Headers pre_auth_headers = headers;
        ServerCallContext<> ctx(&raw_ctx, &pre_auth_headers);
        RpcResult<AuthMeta> auth_res = extractor(headers, ctx);
        if (!auth_res.ok()) {
          return std::move(auth_res).error();
        }
        return std::shared_ptr<void>(
            std::make_shared<AuthMeta>(std::move(auth_res).value()));
      };
    } else if (opts.auth_extractor) {
      auto extractor = std::move(opts.auth_extractor);
      raw.auth_extractor =
          [extractor = std::move(extractor)](const Headers &headers,
                                             internal::RawServerCallContext &)
          -> RpcResult<std::shared_ptr<void>> {
        RpcResult<AuthMeta> auth_res = extractor(headers);
        if (!auth_res.ok()) {
          return std::move(auth_res).error();
        }
        return std::shared_ptr<void>(
            std::make_shared<AuthMeta>(std::move(auth_res).value()));
      };
    } else if constexpr (std::is_same_v<AuthMeta, Headers>) {
      raw.auth_extractor = [](const Headers &headers,
                              internal::RawServerCallContext &)
          -> RpcResult<std::shared_ptr<void>> {
        return std::shared_ptr<void>(std::make_shared<Headers>(headers));
      };
    } else if constexpr (std::is_default_constructible_v<AuthMeta>) {
      raw.auth_extractor = [](const Headers &, internal::RawServerCallContext &)
          -> RpcResult<std::shared_ptr<void>> {
        return std::shared_ptr<void>(std::make_shared<AuthMeta>());
      };
    }

    if (opts.can_send_unknown_error_message_predicate) {
      auto pred = std::move(opts.can_send_unknown_error_message_predicate);
      raw.can_send_unknown_error_predicate =
          [pred =
               std::move(pred)](const internal::RawServerCallContext &raw_ctx,
                                absl::string_view err_msg) -> bool {
        auto &mut_raw = const_cast<internal::RawServerCallContext &>(raw_ctx);
        if (mut_raw.auth_holder != nullptr) {
          auto *auth_ptr = static_cast<AuthMeta *>(mut_raw.auth_holder.get());
          ServerCallContext<AuthMeta> typed_ctx(&mut_raw, auth_ptr);
          return pred(ServerErrorInfo<AuthMeta>{
              raw_ctx.method, std::string(err_msg), &typed_ctx});
        }
        return pred(ServerErrorInfo<AuthMeta>{raw_ctx.method,
                                              std::string(err_msg), nullptr});
      };
    }

    if (opts.error_logger) {
      auto logger = std::move(opts.error_logger);
      raw.error_logger = [logger = std::move(logger)](
                             const internal::RawServerCallContext &raw_ctx,
                             absl::string_view err_msg) {
        auto &mut_raw = const_cast<internal::RawServerCallContext &>(raw_ctx);
        if (mut_raw.auth_holder != nullptr) {
          auto *auth_ptr = static_cast<AuthMeta *>(mut_raw.auth_holder.get());
          ServerCallContext<AuthMeta> typed_ctx(&mut_raw, auth_ptr);
          logger(ServerErrorInfo<AuthMeta>{raw_ctx.method, std::string(err_msg),
                                           &typed_ctx});
        } else {
          logger(ServerErrorInfo<AuthMeta>{raw_ctx.method, std::string(err_msg),
                                           nullptr});
        }
      };
    }
    return raw;
  }

  bool keep_unrecognized_values_ = false;
  int max_nesting_depth_ = 128;
  internal::RpcServerEngine engine_;
};

// =============================================================================
// HTTP/2 Multiplexed Client (`StreamingRpcClient`)
// =============================================================================

// Client-side load-balancing policy across multiple endpoints or `dns:///`
// resolved addresses.
enum class LoadBalancingPolicy {
  kRoundRobin,
  kPickFirst,
};

// Resolved DNS record returned by a custom `DnsResolverFn`.
struct ResolvedEndpointAddress {
  std::string address;
  bool is_ipv6 = false;
  // Optional port override (`0` uses the target URL's port).
  int port = 0;
};

using DnsResolverFn =
    std::function<RpcResult<std::vector<ResolvedEndpointAddress>>(
        absl::string_view hostname)>;

// Retry policy for unary RPCs on `StreamingRpcClient`.
struct RetryPolicy {
  // Maximum total attempts including the initial attempt (`<= 1` disables
  // retries).
  int max_attempts = 3;

  // Initial backoff delay before the first retry.
  absl::Duration initial_backoff = absl::Milliseconds(100);

  // Upper bound on exponential backoff delay.
  absl::Duration max_backoff = absl::Seconds(5);

  // Exponential multiplier applied after each retry attempt.
  double backoff_multiplier = 2.0;

  // Uniform random jitter fraction in `[0.0, 1.0]` (e.g. `0.2` jitters `±20%`).
  double jitter = 0.2;

  // When `true`, only retries calls marked `CallOptions::idempotent = true`.
  // Defaults to `false` (retries any unary call matching `retryable_codes`).
  bool idempotent_only = false;

  // Error codes eligible for automatic unary retry.
  absl::flat_hash_set<RpcErrorCode> retryable_codes = {
      RpcErrorCode::kUnavailable,
  };
};

// Type-erased view of an upstream `ServerCallContext<AuthMeta>` used for
// propagating deadlines and cooperative cancellation to downstream RPC calls
// (`call_options.parent_context = ctx`).
struct ParentCallContext {
  absl::optional<absl::Time> deadline;
  CancellationToken cancel_token;

  ParentCallContext() = default;

  template <typename AuthMeta>
  ParentCallContext(const ServerCallContext<AuthMeta> &server_ctx)
      : deadline(server_ctx.deadline), cancel_token(server_ctx.cancel_token) {}
};

// Per-call options for `StreamingRpcClient` methods.
struct CallOptions {
  // Additional per-call HTTP headers overriding matching client default header
  // keys.
  Headers headers;

  // Relative timeout for this call.
  absl::optional<absl::Duration> timeout;

  // Absolute deadline for this call.
  absl::optional<absl::Time> deadline;

  // Cooperative cancellation token to abort the in-flight HTTP/2 stream.
  CancellationToken cancel_token;

  // Optional parent server call context; automatically propagates
  // `min(deadline, parent_context->deadline)` and links
  // `parent_context->cancel_token` to cancel the downstream call!
  absl::optional<ParentCallContext> parent_context;

  // Overrides client-level `request_compression` for this call.
  absl::optional<std::string> request_compression;

  // Overrides client-level `wait_for_ready` for this call.
  absl::optional<bool> wait_for_ready;

  // Overrides client-level unary `retry_policy` for this call.
  absl::optional<RetryPolicy> retry_policy;

  // Marks this unary call idempotent (respected when
  // `RetryPolicy::idempotent_only == true`).
  bool idempotent = false;

  // Optional callback invoked when initial response headers arrive.
  std::function<void(const Headers &)> on_headers;

  // Optional callback invoked when trailing headers arrive at End-Of-Stream.
  std::function<void(const Headers &)> on_trailers;
};

namespace internal {

class RawClientStreamHandle {
public:
  virtual ~RawClientStreamHandle() = default;

  virtual RpcResult<void>
  WriteMessage(absl::string_view uncompressed_payload) = 0;
  virtual RpcResult<void> CloseSend() = 0;
  // Returns `absl::nullopt` when `0x02` End-Of-Stream with `OK` is reached.
  virtual RpcResult<absl::optional<std::string>> NextMessage() = 0;
  virtual RpcResult<Headers> WaitInitialHeaders() = 0;
  virtual RpcResult<Headers> WaitTrailers() = 0;
  virtual void Cancel(absl::string_view reason = "Client cancelled stream") = 0;
  virtual bool IsFinished() const = 0;
};

} // namespace internal

// Metadata & mutable outgoing headers passed to `ClientInterceptor::Intercept`.
struct ClientInterceptCall {
  MethodMetadata method;
  Headers headers;
  absl::optional<absl::Time> deadline;
  CancellationToken cancel_token;
  std::string request_compression;
  bool wait_for_ready = false;
  PayloadFormat payload_format = PayloadFormat::kBinary;
};

// Client-side RPC interceptor wrapping stream creation and lifecycle.
class ClientInterceptor {
public:
  using NextFn =
      std::function<RpcResult<std::shared_ptr<internal::RawClientStreamHandle>>(
          ClientInterceptCall &)>;

  virtual ~ClientInterceptor() = default;

  virtual RpcResult<std::shared_ptr<internal::RawClientStreamHandle>>
  Intercept(ClientInterceptCall &call, const NextFn &next) = 0;
};

// Creates a `ClientInterceptor` from a lambda or `std::function`.
template <typename Fn>
std::shared_ptr<ClientInterceptor> MakeClientInterceptor(Fn &&fn) {
  class LambdaClientInterceptor final : public ClientInterceptor {
  public:
    explicit LambdaClientInterceptor(std::decay_t<Fn> f) : fn_(std::move(f)) {}
    RpcResult<std::shared_ptr<internal::RawClientStreamHandle>>
    Intercept(ClientInterceptCall &call, const NextFn &next) override {
      return fn_(call, next);
    }

  private:
    std::decay_t<Fn> fn_;
  };
  return std::make_shared<LambdaClientInterceptor>(std::forward<Fn>(fn));
}

// Active response-streaming call handle returned by
// `StreamingRpcClient::OpenStream`.
//
// **RAII Cancellation Guarantee:** If a `ServerStreamingCall` is destroyed
// before reaching End-Of-Stream (e.g. breaking out of a loop early), its
// destructor automatically sends `RST_STREAM(NGHTTP2_CANCEL)` to cancel the
// server-side handler!
template <typename Response> class ServerStreamingCall {
public:
  ServerStreamingCall(std::shared_ptr<internal::RawClientStreamHandle> handle,
                      bool keep_unrecognized_values,
                      absl::optional<RpcError> init_error = absl::nullopt)
      : handle_(std::move(handle)),
        keep_unrecognized_values_(keep_unrecognized_values),
        init_error_(std::move(init_error)) {}

  ServerStreamingCall(const ServerStreamingCall &) = delete;
  ServerStreamingCall &operator=(const ServerStreamingCall &) = delete;

  ServerStreamingCall(ServerStreamingCall &&other) noexcept
      : handle_(std::move(other.handle_)),
        keep_unrecognized_values_(other.keep_unrecognized_values_),
        init_error_(std::move(other.init_error_)) {}

  ServerStreamingCall &operator=(ServerStreamingCall &&other) noexcept {
    if (this != &other) {
      CancelIfIncomplete();
      handle_ = std::move(other.handle_);
      keep_unrecognized_values_ = other.keep_unrecognized_values_;
      init_error_ = std::move(other.init_error_);
    }
    return *this;
  }

  ~ServerStreamingCall() { CancelIfIncomplete(); }

  // Reads the next response item from the server stream. Returns
  // `absl::nullopt` when the stream completes cleanly, or an `RpcError`.
  RpcResult<absl::optional<Response>> Next() {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kInternal, "Invalid stream handle");
    }
    RpcResult<absl::optional<std::string>> raw = handle_->NextMessage();
    if (!raw.ok()) {
      return std::move(raw).error();
    }
    if (!raw.value().has_value()) {
      return absl::optional<Response>(absl::nullopt);
    }
    RpcResult<Response> decoded = internal::DeserializePayload<Response>(
        **raw, keep_unrecognized_values_);
    if (!decoded.ok()) {
      handle_->Cancel("Failed to decode server stream message");
      return std::move(decoded).error();
    }
    return absl::optional<Response>(std::move(decoded).value());
  }

  // Waits for and returns the server's initial HTTP response headers.
  RpcResult<skir::rpc::Headers> Headers() const {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "ServerStreamingCall has been moved from");
    }
    return handle_->WaitInitialHeaders();
  }

  // Waits for and returns the server's trailing headers (available after EOS).
  RpcResult<skir::rpc::Headers> Trailers() const {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "ServerStreamingCall has been moved from");
    }
    return handle_->WaitTrailers();
  }

  // Cancels the in-flight stream (`RST_STREAM(NGHTTP2_CANCEL)`).
  void Cancel(absl::string_view reason = "Client cancelled stream") {
    if (handle_) {
      handle_->Cancel(reason);
    }
  }

private:
  void CancelIfIncomplete() {
    if (handle_ && !handle_->IsFinished()) {
      handle_->Cancel("ServerStreamingCall destroyed before End-Of-Stream");
    }
  }

  std::shared_ptr<internal::RawClientStreamHandle> handle_;
  bool keep_unrecognized_values_ = true;
  absl::optional<RpcError> init_error_;
};

// Active request-streaming (client-streaming) call handle returned by
// `StreamingRpcClient::OpenClientStream`.
template <typename Request, typename Response> class ClientWritableCall {
public:
  ClientWritableCall(std::shared_ptr<internal::RawClientStreamHandle> handle,
                     PayloadFormat format, bool keep_unrecognized_values,
                     absl::optional<RpcError> init_error = absl::nullopt)
      : handle_(std::move(handle)), format_(format),
        keep_unrecognized_values_(keep_unrecognized_values),
        init_error_(std::move(init_error)) {}

  ClientWritableCall(const ClientWritableCall &) = delete;
  ClientWritableCall &operator=(const ClientWritableCall &) = delete;

  ClientWritableCall(ClientWritableCall &&other) noexcept
      : handle_(std::move(other.handle_)), format_(other.format_),
        keep_unrecognized_values_(other.keep_unrecognized_values_),
        init_error_(std::move(other.init_error_)) {}

  ClientWritableCall &operator=(ClientWritableCall &&other) noexcept {
    if (this != &other) {
      CancelIfIncomplete();
      handle_ = std::move(other.handle_);
      format_ = other.format_;
      keep_unrecognized_values_ = other.keep_unrecognized_values_;
      init_error_ = std::move(other.init_error_);
    }
    return *this;
  }

  ~ClientWritableCall() { CancelIfIncomplete(); }

  // Writes a single request message to the stream.
  RpcResult<void> Write(const Request &request) {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "ClientWritableCall has been moved from");
    }
    const std::string payload = internal::SerializePayload(request, format_);
    return handle_->WriteMessage(payload);
  }

  // Half-closes the outbound request stream and waits for the server's unary
  // `Response`.
  RpcResult<Response> Finish() {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "ClientWritableCall has been moved from");
    }
    RpcResult<void> close_res = handle_->CloseSend();
    if (!close_res.ok()) {
      return std::move(close_res).error();
    }
    RpcResult<absl::optional<std::string>> first = handle_->NextMessage();
    if (!first.ok()) {
      return std::move(first).error();
    }
    if (!first.value().has_value()) {
      return RpcError(RpcErrorCode::kInternal,
                      "Server finished client-streaming call without sending a "
                      "response message");
    }
    RpcResult<Response> decoded = internal::DeserializePayload<Response>(
        **first, keep_unrecognized_values_);
    if (!decoded.ok()) {
      handle_->Cancel("Failed to decode response");
      return std::move(decoded).error();
    }
    // Drain the terminal `0x02` End-Of-Stream frame to verify clean OK status.
    RpcResult<absl::optional<std::string>> eos = handle_->NextMessage();
    if (!eos.ok()) {
      return std::move(eos).error();
    }
    if (eos.value().has_value()) {
      return RpcError(
          RpcErrorCode::kInternal,
          "Server sent multiple responses for client-streaming RPC");
    }
    return std::move(decoded).value();
  }

  RpcResult<skir::rpc::Headers> Headers() const {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "ClientWritableCall has been moved from");
    }
    return handle_->WaitInitialHeaders();
  }

  RpcResult<skir::rpc::Headers> Trailers() const {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "ClientWritableCall has been moved from");
    }
    return handle_->WaitTrailers();
  }

  void Cancel(absl::string_view reason = "Client cancelled stream") {
    if (handle_) {
      handle_->Cancel(reason);
    }
  }

private:
  void CancelIfIncomplete() {
    if (handle_ && !handle_->IsFinished()) {
      handle_->Cancel("ClientWritableCall destroyed before Finish()");
    }
  }

  std::shared_ptr<internal::RawClientStreamHandle> handle_;
  PayloadFormat format_ = PayloadFormat::kBinary;
  bool keep_unrecognized_values_ = true;
  absl::optional<RpcError> init_error_;
};

// Active full-duplex bidirectional-streaming call handle returned by
// `StreamingRpcClient::OpenBidiStream`.
//
// `Write()` / `CloseSend()` and `Next()` are safe to call concurrently from
// separate threads for true full-duplex streaming, and the RAII destructor
// sends `RST_STREAM(NGHTTP2_CANCEL)` if destroyed before End-Of-Stream!
template <typename Request, typename Response> class BidiDuplexCall {
public:
  BidiDuplexCall(std::shared_ptr<internal::RawClientStreamHandle> handle,
                 PayloadFormat format, bool keep_unrecognized_values,
                 absl::optional<RpcError> init_error = absl::nullopt)
      : handle_(std::move(handle)), format_(format),
        keep_unrecognized_values_(keep_unrecognized_values),
        init_error_(std::move(init_error)) {}

  BidiDuplexCall(const BidiDuplexCall &) = delete;
  BidiDuplexCall &operator=(const BidiDuplexCall &) = delete;

  BidiDuplexCall(BidiDuplexCall &&other) noexcept
      : handle_(std::move(other.handle_)), format_(other.format_),
        keep_unrecognized_values_(other.keep_unrecognized_values_),
        init_error_(std::move(other.init_error_)) {}

  BidiDuplexCall &operator=(BidiDuplexCall &&other) noexcept {
    if (this != &other) {
      CancelIfIncomplete();
      handle_ = std::move(other.handle_);
      format_ = other.format_;
      keep_unrecognized_values_ = other.keep_unrecognized_values_;
      init_error_ = std::move(other.init_error_);
    }
    return *this;
  }

  ~BidiDuplexCall() { CancelIfIncomplete(); }

  // Writes a request message to the outbound half of the duplex stream.
  RpcResult<void> Write(const Request &request) {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "BidiDuplexCall has been moved from");
    }
    const std::string payload = internal::SerializePayload(request, format_);
    return handle_->WriteMessage(payload);
  }

  // Half-closes the outbound request stream (`END_STREAM`) while continuing to
  // read responses via `Next()`.
  RpcResult<void> CloseSend() {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "BidiDuplexCall has been moved from");
    }
    return handle_->CloseSend();
  }

  // Reads the next response message from the server. Returns `absl::nullopt` on
  // clean End-Of-Stream.
  RpcResult<absl::optional<Response>> Next() {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "BidiDuplexCall has been moved from");
    }
    RpcResult<absl::optional<std::string>> raw = handle_->NextMessage();
    if (!raw.ok()) {
      return std::move(raw).error();
    }
    if (!raw.value().has_value()) {
      return absl::optional<Response>(absl::nullopt);
    }
    RpcResult<Response> decoded = internal::DeserializePayload<Response>(
        **raw, keep_unrecognized_values_);
    if (!decoded.ok()) {
      handle_->Cancel("Failed to decode bidi response");
      return std::move(decoded).error();
    }
    return absl::optional<Response>(std::move(decoded).value());
  }

  RpcResult<skir::rpc::Headers> Headers() const {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "BidiDuplexCall has been moved from");
    }
    return handle_->WaitInitialHeaders();
  }

  RpcResult<skir::rpc::Headers> Trailers() const {
    if (init_error_.has_value()) {
      return *init_error_;
    }
    if (!handle_) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "BidiDuplexCall has been moved from");
    }
    return handle_->WaitTrailers();
  }

  void Cancel(absl::string_view reason = "Client cancelled stream") {
    if (handle_) {
      handle_->Cancel(reason);
    }
  }

private:
  void CancelIfIncomplete() {
    if (handle_ && !handle_->IsFinished()) {
      handle_->Cancel("BidiDuplexCall destroyed before End-Of-Stream");
    }
  }

  std::shared_ptr<internal::RawClientStreamHandle> handle_;
  PayloadFormat format_ = PayloadFormat::kBinary;
  bool keep_unrecognized_values_ = true;
  absl::optional<RpcError> init_error_;
};

// Configuration options for `StreamingRpcClient`.
struct StreamingRpcClientOptions {
  // Static default HTTP headers attached to every outgoing RPC.
  Headers default_headers;

  // Client interceptors executed in registration order around every RPC.
  std::vector<std::shared_ptr<ClientInterceptor>> interceptors;

  // Outbound request compression (`"identity"`, `"gzip"`, `"deflate"`, or
  // custom codec name). Defaults to `"identity"`.
  std::string request_compression = "identity";

  // Minimum uncompressed bytes before compressing a request message. Defaults
  // to `256`.
  size_t min_compression_bytes = kDefaultCompressionMinBytes;

  // Custom compression codecs registered alongside built-in `gzip` and
  // `deflate`.
  std::vector<std::shared_ptr<CompressionCodec>> compression_codecs;

  // Outbound message serialization format (`kJson` dense UTF-8 JSON by
  // default).
  PayloadFormat payload_format = PayloadFormat::kBinary;

  // Whether to retain unrecognized schema fields/variants when deserializing
  // responses. Defaults to `true`.
  bool keep_unrecognized_values = true;

  // Default per-call timeout if not overridden in `CallOptions`.
  absl::optional<absl::Duration> default_timeout;

  // Maximum inbound uncompressed response message size in bytes (default 4
  // MiB).
  size_t max_receive_message_bytes = kDefaultMaxMessageBytes;

  // Maximum outbound uncompressed request message size in bytes (default 4
  // MiB).
  size_t max_send_message_bytes = kDefaultMaxMessageBytes;

  // TLS / mTLS options when connecting to `https://` or `dns+https:///`
  // endpoints.
  TlsClientOptions tls;

  // Load-balancing policy when multiple endpoints or `dns:///` are configured.
  LoadBalancingPolicy load_balancing_policy = LoadBalancingPolicy::kRoundRobin;

  // Maximum HTTP/2 sessions opened to a single endpoint when active streams
  // reach the server's `SETTINGS_MAX_CONCURRENT_STREAMS` limit. Defaults to
  // `4`.
  size_t max_sessions_per_endpoint = 4;

  // Periodic background DNS re-resolution interval for `dns:///` and
  // `dns+https:///` targets (`absl::ZeroDuration()` disables periodic refresh).
  absl::Duration dns_refresh_interval = absl::Seconds(30);

  // Optional custom DNS resolver function for `dns:///` and `dns+https:///`
  // targets (defaults to POSIX `getaddrinfo`).
  DnsResolverFn dns_resolver;

  // When `true`, RPC calls made while the server is temporarily unreachable
  // wait and retry connection establishment with exponential backoff until the
  // channel connects, the call `deadline` expires, or `cancel_token` cancels.
  // Defaults to `false` (fail fast with `RpcErrorCode::kUnavailable`).
  bool wait_for_ready = false;

  // Default unary retry policy. Disabled when `absl::nullopt`.
  absl::optional<RetryPolicy> retry_policy;

  // Optional interval between HTTP/2 `PING` keepalive frames on pooled
  // sessions. Disabled when `absl::nullopt`.
  absl::optional<absl::Duration> keepalive_interval;

  // Timeout waiting for an HTTP/2 `PING` ACK before evicting a dead session.
  absl::Duration keepalive_timeout = absl::Seconds(5);
};

// Multiplexed HTTP/2 SkirRPC client built on `libnghttp2` and OpenSSL,
// supporting all 4 RPC modes (unary, response-streaming, request-streaming,
// and full-duplex bidirectional streaming), connection pooling,
// `SETTINGS_MAX_CONCURRENT_STREAMS` session scaling, `GOAWAY` draining,
// `dns:///` & `dns+https:///` load balancing, `wait_for_ready`, HTTP/2 `PING`
// keepalives, deadlines & `parent_context` cascading cancellation, unary
// retries, `gzip`/`deflate`/custom compression, TLS/mTLS, and interceptors.
class StreamingRpcClient {
public:
  explicit StreamingRpcClient(absl::string_view target,
                              StreamingRpcClientOptions options = {});

  explicit StreamingRpcClient(std::vector<std::string> targets,
                              StreamingRpcClientOptions options = {});

  ~StreamingRpcClient();

  StreamingRpcClient(const StreamingRpcClient &) = delete;
  StreamingRpcClient &operator=(const StreamingRpcClient &) = delete;

  // Appends a client interceptor.
  StreamingRpcClient &Use(std::shared_ptr<ClientInterceptor> interceptor);

  template <typename Fn,
            std::enable_if_t<
                !std::is_convertible_v<Fn, std::shared_ptr<ClientInterceptor>>,
                int> = 0>
  StreamingRpcClient &Use(Fn &&interceptor_fn) {
    return Use(MakeClientInterceptor(std::forward<Fn>(interceptor_fn)));
  }

  // Returns the number of currently open and healthy HTTP/2 sessions across all
  // endpoints.
  size_t active_session_count() const;

  // Eagerly establishes and warms an HTTP/2 session to the configured endpoint
  // before the first RPC (respecting `timeout`, `deadline`, `cancel_token`,
  // `parent_context`, and `wait_for_ready`).
  RpcResult<void> Connect(const CallOptions &options = {});

  // Triggers an immediate DNS re-resolution when configured with a `dns:///` or
  // `dns+https:///` target.
  RpcResult<void> RefreshDns();

  // Closes all pooled HTTP/2 sessions, stops background DNS/keepalive threads,
  // and releases resources.
  void Close();

  // 1. Invokes a unary RPC method (with optional `RetryPolicy`).
  template <typename MethodDesc,
            std::enable_if_t<!MethodTraits<MethodDesc>::kRequestStream &&
                                 !MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  RpcResult<typename MethodTraits<MethodDesc>::response_type>
  InvokeRemote(const MethodDesc &method,
               const typename MethodTraits<MethodDesc>::request_type &request,
               const CallOptions &options = {}) {
    using Traits = MethodTraits<MethodDesc>;
    using ResponseType = typename Traits::response_type;
    const MethodMetadata meta = Traits::GetMetadata(method);
    const std::string req_payload =
        internal::SerializePayload(request, payload_format());
    RpcResult<std::string> raw_resp =
        InvokeUnaryRaw(meta, req_payload, options);
    if (!raw_resp.ok()) {
      return std::move(raw_resp).error();
    }
    return internal::DeserializePayload<ResponseType>(
        raw_resp.value(), keep_unrecognized_values());
  }

  // 2. Invokes a response-streaming (server-streaming) RPC method, returning a
  // `ServerStreamingCall<Response>`.
  template <typename MethodDesc,
            std::enable_if_t<!MethodTraits<MethodDesc>::kRequestStream &&
                                 MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  ServerStreamingCall<typename MethodTraits<MethodDesc>::response_type>
  InvokeRemote(const MethodDesc &method,
               const typename MethodTraits<MethodDesc>::request_type &request,
               const CallOptions &options = {}) {
    return OpenStream(method, request, options);
  }

  // 3. Invokes a request-streaming method from a pre-built
  // `std::vector<Request>`.
  template <typename MethodDesc,
            std::enable_if_t<MethodTraits<MethodDesc>::kRequestStream &&
                                 !MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  RpcResult<typename MethodTraits<MethodDesc>::response_type> InvokeRemote(
      const MethodDesc &method,
      const std::vector<typename MethodTraits<MethodDesc>::request_type>
          &requests,
      const CallOptions &options = {}) {
    auto call = OpenClientStream(method, options);
    for (const auto &req : requests) {
      RpcResult<void> w = call.Write(req);
      if (!w.ok()) {
        return std::move(w).error();
      }
    }
    return call.Finish();
  }

  // 4. Invokes a bidirectional-streaming method from a pre-built
  // `std::vector<Request>`, returning a `BidiDuplexCall<Request, Response>`
  // with the write side half-closed.
  template <typename MethodDesc,
            std::enable_if_t<MethodTraits<MethodDesc>::kRequestStream &&
                                 MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  BidiDuplexCall<typename MethodTraits<MethodDesc>::request_type,
                 typename MethodTraits<MethodDesc>::response_type>
  InvokeRemote(
      const MethodDesc &method,
      const std::vector<typename MethodTraits<MethodDesc>::request_type>
          &requests,
      const CallOptions &options = {}) {
    auto call = OpenBidiStream(method, options);
    for (const auto &req : requests) {
      RpcResult<void> w = call.Write(req);
      if (!w.ok()) {
        break;
      }
    }
    (void)call.CloseSend();
    return call;
  }

  // Opens an imperative push-based request-streaming call
  // (`ClientWritableCall`).
  template <typename MethodDesc,
            std::enable_if_t<MethodTraits<MethodDesc>::kRequestStream &&
                                 !MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  ClientWritableCall<typename MethodTraits<MethodDesc>::request_type,
                     typename MethodTraits<MethodDesc>::response_type>
  OpenStream(const MethodDesc &method, const CallOptions &options = {}) {
    return OpenClientStream(method, options);
  }

  // Opens an imperative full-duplex bidirectional-streaming call
  // (`BidiDuplexCall`).
  template <typename MethodDesc,
            std::enable_if_t<MethodTraits<MethodDesc>::kRequestStream &&
                                 MethodTraits<MethodDesc>::kResponseStream,
                             int> = 0>
  BidiDuplexCall<typename MethodTraits<MethodDesc>::request_type,
                 typename MethodTraits<MethodDesc>::response_type>
  OpenStream(const MethodDesc &method, const CallOptions &options = {}) {
    return OpenBidiStream(method, options);
  }

  // Opens a response-streaming (server-streaming) RPC call.
  template <typename MethodDesc>
  ServerStreamingCall<typename MethodTraits<MethodDesc>::response_type>
  OpenStream(const MethodDesc &method,
             const typename MethodTraits<MethodDesc>::request_type &request,
             const CallOptions &options = {}) {
    using Traits = MethodTraits<MethodDesc>;
    static_assert(!Traits::kRequestStream && Traits::kResponseStream,
                  "OpenStream(method, request) requires a "
                  "ResponseStreamingMethod descriptor.");
    using ResponseType = typename Traits::response_type;
    MethodMetadata meta = Traits::GetMetadata(method);

    const std::string req_payload =
        internal::SerializePayload(request, payload_format());
    RpcResult<std::shared_ptr<internal::RawClientStreamHandle>> handle =
        StartRawStream(meta, options, req_payload, /*close_send_initial=*/true);
    if (!handle.ok()) {
      return ServerStreamingCall<ResponseType>(
          nullptr, keep_unrecognized_values(), std::move(handle).error());
    }
    return ServerStreamingCall<ResponseType>(std::move(handle).value(),
                                             keep_unrecognized_values());
  }

  // 3. Opens a request-streaming (client-streaming) RPC call.
  template <typename MethodDesc>
  ClientWritableCall<typename MethodTraits<MethodDesc>::request_type,
                     typename MethodTraits<MethodDesc>::response_type>
  OpenClientStream(const MethodDesc &method, const CallOptions &options = {}) {
    using Traits = MethodTraits<MethodDesc>;
    static_assert(Traits::kRequestStream && !Traits::kResponseStream,
                  "OpenClientStream(method) requires a RequestStreamingMethod "
                  "descriptor.");
    using RequestType = typename Traits::request_type;
    using ResponseType = typename Traits::response_type;
    MethodMetadata meta = Traits::GetMetadata(method);

    RpcResult<std::shared_ptr<internal::RawClientStreamHandle>> handle =
        StartRawStream(meta, options, absl::nullopt,
                       /*close_send_initial=*/false);
    if (!handle.ok()) {
      return ClientWritableCall<RequestType, ResponseType>(
          nullptr, payload_format(), keep_unrecognized_values(),
          std::move(handle).error());
    }
    return ClientWritableCall<RequestType, ResponseType>(
        std::move(handle).value(), payload_format(),
        keep_unrecognized_values());
  }

  // 4. Opens a full-duplex bidirectional-streaming RPC call.
  template <typename MethodDesc>
  BidiDuplexCall<typename MethodTraits<MethodDesc>::request_type,
                 typename MethodTraits<MethodDesc>::response_type>
  OpenBidiStream(const MethodDesc &method, const CallOptions &options = {}) {
    using Traits = MethodTraits<MethodDesc>;
    static_assert(Traits::kRequestStream && Traits::kResponseStream,
                  "OpenBidiStream(method) requires a BidiStreamingMethod "
                  "descriptor.");
    using RequestType = typename Traits::request_type;
    using ResponseType = typename Traits::response_type;
    MethodMetadata meta = Traits::GetMetadata(method);

    RpcResult<std::shared_ptr<internal::RawClientStreamHandle>> handle =
        StartRawStream(meta, options, absl::nullopt,
                       /*close_send_initial=*/false);
    if (!handle.ok()) {
      return BidiDuplexCall<RequestType, ResponseType>(
          nullptr, payload_format(), keep_unrecognized_values(),
          std::move(handle).error());
    }
    return BidiDuplexCall<RequestType, ResponseType>(
        std::move(handle).value(), payload_format(),
        keep_unrecognized_values());
  }

  // Invokes the built-in `skir.health.Check` unary RPC (`number = -1`).
  RpcResult<ServingStatus> CheckHealth(absl::string_view service = "",
                                       const CallOptions &options = {});

  // Opens a real-time `skir.health.Watch` stream (`number = -2`).
  ServerStreamingCall<ServingStatus>
  WatchHealth(absl::string_view service = "", const CallOptions &options = {});

private:
  PayloadFormat payload_format() const;
  bool keep_unrecognized_values() const;

  RpcResult<std::string> InvokeUnaryRaw(const MethodMetadata &method,
                                        absl::string_view request_payload,
                                        const CallOptions &options);

  RpcResult<std::shared_ptr<internal::RawClientStreamHandle>>
  StartRawStream(const MethodMetadata &method, const CallOptions &options,
                 absl::optional<absl::string_view> initial_message,
                 bool close_send_initial);

  struct Impl;
  std::unique_ptr<Impl> impl_;
};

} // namespace rpc
} // namespace skir

#endif // SKIR_RPC_H_
