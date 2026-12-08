#ifndef SKIR_RPC_SRC_INTERNAL_COMMON_H_
#define SKIR_RPC_SRC_INTERNAL_COMMON_H_

#include "skir_rpc.h"

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <poll.h>
#include <unistd.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "absl/container/flat_hash_map.h"
#include "absl/strings/string_view.h"

namespace skir {
namespace rpc {
namespace internal {

// =============================================================================
// Compression Registry
// =============================================================================

class CompressionRegistry {
public:
  explicit CompressionRegistry(
      const std::vector<std::shared_ptr<CompressionCodec>> &custom_codecs = {});

  void Register(std::shared_ptr<CompressionCodec> codec);

  // Empty name or `"identity"` returns IdentityCompressionCodec().
  // Unknown name returns nullptr.
  std::shared_ptr<const CompressionCodec> Get(absl::string_view name) const;

  // Comma-separated list of supported non-identity codecs + identity (e.g.
  // `"gzip, deflate, identity"`).
  std::string AcceptEncodingHeaderValue() const;

  // Picks the best codec accepted by `accept_encoding_header` (preferring
  // `preferred_name` when non-empty and accepted).
  std::shared_ptr<const CompressionCodec>
  Negotiate(absl::string_view accept_encoding_header,
            absl::string_view preferred_name) const;

private:
  std::vector<std::string> order_;
  absl::flat_hash_map<std::string, std::shared_ptr<CompressionCodec>> by_name_;
};

// =============================================================================
// URL, Path, Content-Type & Header Encoding Helpers
// =============================================================================

bool IsFramedContentType(absl::string_view content_type,
                         PayloadFormat *out_format = nullptr);

std::string NormalizeBasePath(absl::string_view raw);

std::string EncodeStatusMessage(absl::string_view message);
std::string DecodeStatusMessage(absl::string_view encoded);

// Decodes an uncompressed `0x02` End-Of-Stream JSON payload.
RpcResult<EndStreamEnvelope> DecodeEndStreamPayload(absl::string_view payload);

struct ParsedEndpoint {
  bool is_secure = false;
  bool is_dns_scheme = false;
  std::string host;        // raw host without IPv6 brackets
  std::string host_header; // authority (`host:port` or `[ipv6]:port`)
  int port = 80;
  std::string base_path = "/";
  std::string origin_key; // `http://127.0.0.1:8787`
};

RpcResult<ParsedEndpoint> ParseEndpointUrl(absl::string_view url);

CorsConfig NormalizeCorsConfig(const CorsConfig &cors);
Headers BuildCorsResponseHeaders(const CorsConfig &cors,
                                 absl::string_view request_origin,
                                 bool is_preflight);

// =============================================================================
// Wakeup Pipe & Unified Non-Blocking TCP/TLS Socket
// =============================================================================

class WakeupPipe {
public:
  WakeupPipe();
  ~WakeupPipe();

  WakeupPipe(const WakeupPipe &) = delete;
  WakeupPipe &operator=(const WakeupPipe &) = delete;

  bool valid() const { return fds_[0] >= 0 && fds_[1] >= 0; }
  int read_fd() const { return fds_[0]; }

  void Notify() const;
  void Drain() const;

private:
  int fds_[2] = {-1, -1};
};

class TlsServerContext {
public:
  ~TlsServerContext();
  static absl::StatusOr<std::shared_ptr<TlsServerContext>>
  Create(const TlsServerOptions &options);

  SSL_CTX *ctx() const { return ctx_; }

private:
  explicit TlsServerContext(SSL_CTX *ctx) : ctx_(ctx) {}
  SSL_CTX *ctx_ = nullptr;
};

class TlsClientContext {
public:
  ~TlsClientContext();
  static RpcResult<std::shared_ptr<TlsClientContext>>
  Create(const TlsClientOptions &options);

  SSL_CTX *ctx() const { return ctx_; }
  const TlsClientOptions &options() const { return options_; }

private:
  TlsClientContext(SSL_CTX *ctx, TlsClientOptions options)
      : ctx_(ctx), options_(std::move(options)) {}
  SSL_CTX *ctx_ = nullptr;
  TlsClientOptions options_;
};

// Wraps a non-blocking TCP socket FD and optional OpenSSL `SSL*` session, plus
// optional pre-read bytes (from 4-byte cleartext `"PRI "` preface detection).
class TransportSocket {
public:
  explicit TransportSocket(int fd, SSL *ssl = nullptr);
  ~TransportSocket();

  TransportSocket(const TransportSocket &) = delete;
  TransportSocket &operator=(const TransportSocket &) = delete;

  int fd() const { return fd_; }
  bool is_tls() const { return ssl_ != nullptr; }
  absl::string_view alpn_protocol() const { return alpn_protocol_; }
  const std::string &peer_subject() const { return peer_subject_; }

  void set_alpn_protocol(std::string proto) {
    alpn_protocol_ = std::move(proto);
  }
  void set_peer_subject(std::string subj) { peer_subject_ = std::move(subj); }

  void PrependBytes(absl::string_view bytes);

  // Non-blocking read:
  //   > 0: number of bytes read into `buf`
  //   == 0: clean EOF
  //   -1: would block (`*out_want_poll_events` set to `POLLIN` or `POLLOUT`)
  //   -2: fatal I/O error (`*out_error` populated)
  ssize_t TryRead(void *buf, size_t len, short *out_want_poll_events,
                  std::string *out_error);

  // Non-blocking write:
  //   > 0: number of bytes written
  //   -1: would block (`*out_want_poll_events` set to `POLLOUT` or `POLLIN`)
  //   -2: fatal I/O error (`*out_error` populated)
  ssize_t TryWrite(const void *buf, size_t len, short *out_want_poll_events,
                   std::string *out_error);

  // Blocking helper using `poll()` with optional deadline and cancellation.
  RpcResult<size_t>
  ReadSome(void *buf, size_t len,
           absl::optional<absl::Time> deadline = absl::nullopt,
           CancellationToken cancel_token = {});

  RpcResult<void> WriteAll(absl::string_view data,
                           absl::optional<absl::Time> deadline = absl::nullopt,
                           CancellationToken cancel_token = {});

  void ShutdownTcp();
  void Close();

private:
  int fd_ = -1;
  SSL *ssl_ = nullptr;
  std::string pre_read_;
  size_t pre_read_offset_ = 0;
  std::string alpn_protocol_;
  std::string peer_subject_;
};

// Runs a non-blocking server TLS handshake on `fd` and returns a connected
// `TransportSocket` (populating `alpn_protocol()` and `peer_subject()`).
RpcResult<std::unique_ptr<TransportSocket>>
AcceptTlsSocket(int fd, const TlsServerContext &tls_ctx,
                absl::Duration handshake_timeout = absl::Seconds(10));

// Connects a non-blocking TCP (+ optional TLS ALPN `"h2"`) socket to
// `host:port`.
RpcResult<std::unique_ptr<TransportSocket>> ConnectTransportSocket(
    absl::string_view host, int port, const TlsClientContext *tls_ctx,
    absl::string_view default_sni_host, absl::optional<absl::Time> deadline,
    const CancellationToken &cancel_token);

} // namespace internal
} // namespace rpc
} // namespace skir

#endif // SKIR_RPC_SRC_INTERNAL_COMMON_H_
