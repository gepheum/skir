#include "internal_common.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>

#include "absl/strings/str_cat.h"

namespace skir {
namespace rpc {
namespace internal {

namespace {

std::string LastOpenSslError() {
  const unsigned long err = ::ERR_get_error();
  if (err == 0) {
    return "OpenSSL error";
  }
  char buf[256];
  ::ERR_error_string_n(err, buf, sizeof(buf));
  ::ERR_clear_error();
  return std::string(buf);
}

absl::StatusOr<std::string> LoadPemContent(absl::string_view inline_pem,
                                           absl::string_view file_path,
                                           absl::string_view label) {
  if (!inline_pem.empty()) {
    return std::string(inline_pem);
  }
  if (file_path.empty()) {
    return std::string();
  }
  std::ifstream ifs{std::string(file_path), std::ios::binary};
  if (!ifs) {
    return absl::InvalidArgumentError(
        absl::StrCat("Failed to open ", label, " file: ", file_path));
  }
  std::ostringstream ss;
  ss << ifs.rdbuf();
  return ss.str();
}

absl::Status LoadCertChainFromPem(SSL_CTX *ctx, absl::string_view pem) {
  BIO *bio = ::BIO_new_mem_buf(pem.data(), static_cast<int>(pem.size()));
  if (bio == nullptr) {
    return absl::InternalError("BIO_new_mem_buf failed");
  }
  struct BioGuard {
    BIO *b;
    ~BioGuard() { ::BIO_free(b); }
  } guard{bio};

  X509 *leaf = ::PEM_read_bio_X509_AUX(bio, nullptr, nullptr, nullptr);
  if (leaf == nullptr) {
    return absl::InvalidArgumentError(
        absl::StrCat("Failed to parse PEM certificate: ", LastOpenSslError()));
  }
  const int use_rc = ::SSL_CTX_use_certificate(ctx, leaf);
  ::X509_free(leaf);
  if (use_rc != 1) {
    return absl::InvalidArgumentError(
        absl::StrCat("SSL_CTX_use_certificate failed: ", LastOpenSslError()));
  }

  ::ERR_clear_error();
  while (X509 *ca = ::PEM_read_bio_X509(bio, nullptr, nullptr, nullptr)) {
    if (::SSL_CTX_add_extra_chain_cert(ctx, ca) != 1) {
      ::X509_free(ca);
      return absl::InvalidArgumentError(absl::StrCat(
          "SSL_CTX_add_extra_chain_cert failed: ", LastOpenSslError()));
    }
  }
  ::ERR_clear_error();
  return absl::OkStatus();
}

absl::Status LoadPrivateKeyFromPem(SSL_CTX *ctx, absl::string_view pem) {
  BIO *bio = ::BIO_new_mem_buf(pem.data(), static_cast<int>(pem.size()));
  if (bio == nullptr) {
    return absl::InternalError("BIO_new_mem_buf failed");
  }
  struct BioGuard {
    BIO *b;
    ~BioGuard() { ::BIO_free(b); }
  } guard{bio};

  EVP_PKEY *pkey = ::PEM_read_bio_PrivateKey(bio, nullptr, nullptr, nullptr);
  if (pkey == nullptr) {
    return absl::InvalidArgumentError(
        absl::StrCat("Failed to parse PEM private key: ", LastOpenSslError()));
  }
  const int rc = ::SSL_CTX_use_PrivateKey(ctx, pkey);
  ::EVP_PKEY_free(pkey);
  if (rc != 1) {
    return absl::InvalidArgumentError(
        absl::StrCat("SSL_CTX_use_PrivateKey failed: ", LastOpenSslError()));
  }
  if (::SSL_CTX_check_private_key(ctx) != 1) {
    return absl::InvalidArgumentError(absl::StrCat(
        "TLS certificate and private key do not match: ", LastOpenSslError()));
  }
  return absl::OkStatus();
}

absl::Status LoadCaBundleFromPem(SSL_CTX *ctx, absl::string_view pem) {
  BIO *bio = ::BIO_new_mem_buf(pem.data(), static_cast<int>(pem.size()));
  if (bio == nullptr) {
    return absl::InternalError("BIO_new_mem_buf failed");
  }
  struct BioGuard {
    BIO *b;
    ~BioGuard() { ::BIO_free(b); }
  } guard{bio};

  X509_STORE *store = ::SSL_CTX_get_cert_store(ctx);
  if (store == nullptr) {
    return absl::InternalError("SSL_CTX_get_cert_store returned null");
  }
  int loaded = 0;
  while (X509 *cert = ::PEM_read_bio_X509(bio, nullptr, nullptr, nullptr)) {
    ::X509_STORE_add_cert(store, cert);
    ::X509_free(cert);
    loaded++;
  }
  ::ERR_clear_error();
  if (loaded == 0) {
    return absl::InvalidArgumentError("No valid CA certificates found in PEM");
  }
  return absl::OkStatus();
}

int ServerAlpnSelectCallback(SSL *, const unsigned char **out,
                             unsigned char *outlen, const unsigned char *in,
                             unsigned int inlen, void *) {
  // Prefer `"h2"`, fallback to `"http/1.1"`.
  unsigned int pos = 0;
  const unsigned char *http11_match = nullptr;
  while (pos < inlen) {
    const unsigned char proto_len = in[pos];
    if (pos + 1 + proto_len > inlen) {
      break;
    }
    const unsigned char *proto = in + pos + 1;
    if (proto_len == 2 && std::memcmp(proto, "h2", 2) == 0) {
      *out = proto;
      *outlen = 2;
      return SSL_TLSEXT_ERR_OK;
    }
    if (proto_len == 8 && std::memcmp(proto, "http/1.1", 8) == 0) {
      http11_match = proto;
    }
    pos += 1 + proto_len;
  }
  if (http11_match != nullptr) {
    *out = http11_match;
    *outlen = 8;
    return SSL_TLSEXT_ERR_OK;
  }
  return SSL_TLSEXT_ERR_NOACK;
}

std::string ExtractPeerSubject(SSL *ssl) {
  X509 *peer = ::SSL_get_peer_certificate(ssl);
  if (peer == nullptr) {
    return "";
  }
  char subj_buf[512];
  subj_buf[0] = '\0';
  X509_NAME *subj = ::X509_get_subject_name(peer);
  if (subj != nullptr) {
    ::X509_NAME_oneline(subj, subj_buf, sizeof(subj_buf));
  }
  ::X509_free(peer);
  return std::string(subj_buf);
}

std::string ExtractNegotiatedAlpn(SSL *ssl) {
  const unsigned char *alpn_data = nullptr;
  unsigned int alpn_len = 0;
  ::SSL_get0_alpn_selected(ssl, &alpn_data, &alpn_len);
  if (alpn_data == nullptr || alpn_len == 0) {
    return "";
  }
  return std::string(reinterpret_cast<const char *>(alpn_data), alpn_len);
}

void ConfigureSocketNonBlockingAndNoSigpipe(int fd) {
  const int flags = ::fcntl(fd, F_GETFL, 0);
  if (flags >= 0) {
    ::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  }
  int one = 1;
  ::setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
  ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
}

RpcResult<void> WaitSocketFd(int fd, short events,
                             const absl::optional<absl::Time> &deadline,
                             const CancellationToken &cancel_token) {
  for (;;) {
    if (cancel_token.IsCancelled()) {
      return RpcError(RpcErrorCode::kCancelled, cancel_token.reason().empty()
                                                    ? "Cancelled"
                                                    : cancel_token.reason());
    }
    int timeout_ms = cancel_token.HasState() ? 10 : -1;
    if (deadline.has_value()) {
      const absl::Duration rem = *deadline - absl::Now();
      if (rem <= absl::ZeroDuration()) {
        return RpcError(RpcErrorCode::kDeadlineExceeded,
                        "Deadline exceeded on transport socket");
      }
      const int clamped = static_cast<int>(std::min<int64_t>(
          std::max<int64_t>(1, absl::ToInt64Milliseconds(rem)), 60000));
      timeout_ms =
          (timeout_ms < 0) ? clamped : std::min<int>(timeout_ms, clamped);
    }

    struct pollfd pfd{};
    pfd.fd = fd;
    pfd.events = events;
    const int rc = ::poll(&pfd, 1, timeout_ms);
    if (rc > 0) {
      return RpcResult<void>::Ok();
    }
    if (rc < 0) {
      if (errno == EINTR) {
        continue;
      }
      return RpcError(RpcErrorCode::kUnavailable,
                      absl::StrCat("poll() failed: ", std::strerror(errno)));
    }
  }
}

bool IsIpAddressLiteral(absl::string_view host) {
  struct in_addr ipv4{};
  struct in6_addr ipv6{};
  const std::string s(host);
  return ::inet_pton(AF_INET, s.c_str(), &ipv4) == 1 ||
         ::inet_pton(AF_INET6, s.c_str(), &ipv6) == 1;
}

} // namespace

// =============================================================================
// WakeupPipe
// =============================================================================

WakeupPipe::WakeupPipe() {
  if (::pipe(fds_) == 0) {
    for (int i = 0; i < 2; ++i) {
      const int flags = ::fcntl(fds_[i], F_GETFL, 0);
      if (flags >= 0) {
        ::fcntl(fds_[i], F_SETFL, flags | O_NONBLOCK);
      }
      const int fd_flags = ::fcntl(fds_[i], F_GETFD, 0);
      if (fd_flags >= 0) {
        ::fcntl(fds_[i], F_SETFD, fd_flags | FD_CLOEXEC);
      }
    }
  }
}

WakeupPipe::~WakeupPipe() {
  for (int i = 0; i < 2; ++i) {
    if (fds_[i] >= 0) {
      ::close(fds_[i]);
      fds_[i] = -1;
    }
  }
}

void WakeupPipe::Notify() const {
  if (fds_[1] >= 0) {
    const char b = 1;
    const ssize_t ignored = ::write(fds_[1], &b, 1);
    (void)ignored;
  }
}

void WakeupPipe::Drain() const {
  if (fds_[0] >= 0) {
    char buf[64];
    while (::read(fds_[0], buf, sizeof(buf)) > 0) {
    }
  }
}

// =============================================================================
// TlsServerContext & TlsClientContext
// =============================================================================

TlsServerContext::~TlsServerContext() {
  if (ctx_ != nullptr) {
    ::SSL_CTX_free(ctx_);
  }
}

absl::StatusOr<std::shared_ptr<TlsServerContext>>
TlsServerContext::Create(const TlsServerOptions &options) {
  SSL_CTX *ctx = ::SSL_CTX_new(::TLS_server_method());
  if (ctx == nullptr) {
    return absl::InternalError(
        absl::StrCat("SSL_CTX_new failed: ", LastOpenSslError()));
  }
  std::shared_ptr<TlsServerContext> holder(new TlsServerContext(ctx));

  ::SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
  ::SSL_CTX_set_alpn_select_cb(ctx, ServerAlpnSelectCallback, nullptr);

  auto cert_pem =
      LoadPemContent(options.cert_pem, options.cert_pem_file, "server cert");
  if (!cert_pem.ok()) {
    return cert_pem.status();
  }
  if (cert_pem->empty()) {
    return absl::InvalidArgumentError(
        "TlsServerOptions requires cert_pem or cert_pem_file");
  }
  if (absl::Status s = LoadCertChainFromPem(ctx, *cert_pem); !s.ok()) {
    return s;
  }

  auto key_pem =
      LoadPemContent(options.key_pem, options.key_pem_file, "server key");
  if (!key_pem.ok()) {
    return key_pem.status();
  }
  if (key_pem->empty()) {
    return absl::InvalidArgumentError(
        "TlsServerOptions requires key_pem or key_pem_file");
  }
  if (absl::Status s = LoadPrivateKeyFromPem(ctx, *key_pem); !s.ok()) {
    return s;
  }

  auto ca_pem =
      LoadPemContent(options.ca_pem, options.ca_pem_file, "client CA");
  if (!ca_pem.ok()) {
    return ca_pem.status();
  }
  if (!ca_pem->empty()) {
    if (absl::Status s = LoadCaBundleFromPem(ctx, *ca_pem); !s.ok()) {
      return s;
    }
  }

  if (options.require_client_cert) {
    ::SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT,
                         nullptr);
  } else if (!ca_pem->empty()) {
    ::SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, nullptr);
  } else {
    ::SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, nullptr);
  }

  return holder;
}

TlsClientContext::~TlsClientContext() {
  if (ctx_ != nullptr) {
    ::SSL_CTX_free(ctx_);
  }
}

RpcResult<std::shared_ptr<TlsClientContext>>
TlsClientContext::Create(const TlsClientOptions &options) {
  SSL_CTX *ctx = ::SSL_CTX_new(::TLS_client_method());
  if (ctx == nullptr) {
    return RpcError(RpcErrorCode::kInternal,
                    absl::StrCat("SSL_CTX_new failed: ", LastOpenSslError()));
  }
  std::shared_ptr<TlsClientContext> holder(new TlsClientContext(ctx, options));

  ::SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);

  // Advertise ALPN `"h2"` (length-prefixed wire vector `\x02h2`).
  static const unsigned char kAlpnH2[] = {2, 'h', '2'};
  if (::SSL_CTX_set_alpn_protos(ctx, kAlpnH2, sizeof(kAlpnH2)) != 0) {
    return RpcError(RpcErrorCode::kInternal, "SSL_CTX_set_alpn_protos failed");
  }

  auto ca_pem =
      LoadPemContent(options.ca_pem, options.ca_pem_file, "server CA");
  if (!ca_pem.ok()) {
    return RpcError(RpcErrorCode::kInvalidArgument,
                    std::string(ca_pem.status().message()));
  }
  if (!ca_pem->empty()) {
    if (absl::Status s = LoadCaBundleFromPem(ctx, *ca_pem); !s.ok()) {
      return RpcError(RpcErrorCode::kInvalidArgument, std::string(s.message()));
    }
  } else if (!options.insecure_skip_verify) {
    ::SSL_CTX_set_default_verify_paths(ctx);
  }

  auto cert_pem =
      LoadPemContent(options.cert_pem, options.cert_pem_file, "client cert");
  if (!cert_pem.ok()) {
    return RpcError(RpcErrorCode::kInvalidArgument,
                    std::string(cert_pem.status().message()));
  }
  auto key_pem =
      LoadPemContent(options.key_pem, options.key_pem_file, "client key");
  if (!key_pem.ok()) {
    return RpcError(RpcErrorCode::kInvalidArgument,
                    std::string(key_pem.status().message()));
  }
  if (!cert_pem->empty() || !key_pem->empty()) {
    if (cert_pem->empty() || key_pem->empty()) {
      return RpcError(
          RpcErrorCode::kInvalidArgument,
          "Both client cert and client key must be provided for mTLS");
    }
    if (absl::Status s = LoadCertChainFromPem(ctx, *cert_pem); !s.ok()) {
      return RpcError(RpcErrorCode::kInvalidArgument, std::string(s.message()));
    }
    if (absl::Status s = LoadPrivateKeyFromPem(ctx, *key_pem); !s.ok()) {
      return RpcError(RpcErrorCode::kInvalidArgument, std::string(s.message()));
    }
  }

  ::SSL_CTX_set_verify(
      ctx, options.insecure_skip_verify ? SSL_VERIFY_NONE : SSL_VERIFY_PEER,
      nullptr);

  return holder;
}

// =============================================================================
// TransportSocket
// =============================================================================

TransportSocket::TransportSocket(int fd, SSL *ssl) : fd_(fd), ssl_(ssl) {
  if (fd_ >= 0) {
    ConfigureSocketNonBlockingAndNoSigpipe(fd_);
  }
}

TransportSocket::~TransportSocket() { Close(); }

void TransportSocket::PrependBytes(absl::string_view bytes) {
  if (bytes.empty()) {
    return;
  }
  const std::string rem = pre_read_.substr(pre_read_offset_);
  pre_read_.assign(bytes.data(), bytes.size());
  pre_read_.append(rem);
  pre_read_offset_ = 0;
}

ssize_t TransportSocket::TryRead(void *buf, size_t len,
                                 short *out_want_poll_events,
                                 std::string *out_error) {
  if (out_want_poll_events != nullptr) {
    *out_want_poll_events = POLLIN;
  }
  if (fd_ < 0) {
    return 0;
  }
  if (pre_read_offset_ < pre_read_.size()) {
    const size_t n = std::min<size_t>(len, pre_read_.size() - pre_read_offset_);
    std::memcpy(buf, pre_read_.data() + pre_read_offset_, n);
    pre_read_offset_ += n;
    if (pre_read_offset_ == pre_read_.size()) {
      pre_read_.clear();
      pre_read_offset_ = 0;
    }
    return static_cast<ssize_t>(n);
  }

  if (ssl_ != nullptr) {
    ::ERR_clear_error();
    const int n = ::SSL_read(ssl_, buf, static_cast<int>(len));
    if (n > 0) {
      return n;
    }
    const int ssl_err = ::SSL_get_error(ssl_, n);
    if (ssl_err == SSL_ERROR_ZERO_RETURN) {
      return 0;
    }
    if (ssl_err == SSL_ERROR_WANT_READ) {
      if (out_want_poll_events != nullptr) {
        *out_want_poll_events = POLLIN;
      }
      return -1;
    }
    if (ssl_err == SSL_ERROR_WANT_WRITE) {
      if (out_want_poll_events != nullptr) {
        *out_want_poll_events = POLLOUT;
      }
      return -1;
    }
    if (ssl_err == SSL_ERROR_SYSCALL && errno == 0) {
      return 0;
    }
    if (out_error != nullptr) {
      *out_error = LastOpenSslError();
    }
    return -2;
  }

  for (;;) {
    const ssize_t n = ::recv(fd_, buf, len, 0);
    if (n >= 0) {
      return n;
    }
    if (errno == EINTR) {
      continue;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      if (out_want_poll_events != nullptr) {
        *out_want_poll_events = POLLIN;
      }
      return -1;
    }
    if (out_error != nullptr) {
      *out_error = std::strerror(errno);
    }
    return -2;
  }
}

ssize_t TransportSocket::TryWrite(const void *buf, size_t len,
                                  short *out_want_poll_events,
                                  std::string *out_error) {
  if (out_want_poll_events != nullptr) {
    *out_want_poll_events = POLLOUT;
  }
  if (fd_ < 0) {
    if (out_error != nullptr) {
      *out_error = "Socket is closed";
    }
    return -2;
  }
  if (len == 0) {
    return 0;
  }

  if (ssl_ != nullptr) {
    ::ERR_clear_error();
    const int n = ::SSL_write(ssl_, buf, static_cast<int>(len));
    if (n > 0) {
      return n;
    }
    const int ssl_err = ::SSL_get_error(ssl_, n);
    if (ssl_err == SSL_ERROR_WANT_WRITE) {
      if (out_want_poll_events != nullptr) {
        *out_want_poll_events = POLLOUT;
      }
      return -1;
    }
    if (ssl_err == SSL_ERROR_WANT_READ) {
      if (out_want_poll_events != nullptr) {
        *out_want_poll_events = POLLIN;
      }
      return -1;
    }
    if (out_error != nullptr) {
      *out_error = LastOpenSslError();
    }
    return -2;
  }

  for (;;) {
    int flags = 0;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    const ssize_t n = ::send(fd_, buf, len, flags);
    if (n >= 0) {
      return n;
    }
    if (errno == EINTR) {
      continue;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
      if (out_want_poll_events != nullptr) {
        *out_want_poll_events = POLLOUT;
      }
      return -1;
    }
    if (out_error != nullptr) {
      *out_error = std::strerror(errno);
    }
    return -2;
  }
}

RpcResult<size_t> TransportSocket::ReadSome(void *buf, size_t len,
                                            absl::optional<absl::Time> deadline,
                                            CancellationToken cancel_token) {
  for (;;) {
    short want_events = POLLIN;
    std::string err;
    const ssize_t n = TryRead(buf, len, &want_events, &err);
    if (n >= 0) {
      return static_cast<size_t>(n);
    }
    if (n == -2) {
      return RpcError(RpcErrorCode::kUnavailable,
                      absl::StrCat("Socket read failed: ", err));
    }
    RpcResult<void> w = WaitSocketFd(fd_, want_events, deadline, cancel_token);
    if (!w.ok()) {
      return w.error();
    }
  }
}

RpcResult<void> TransportSocket::WriteAll(absl::string_view data,
                                          absl::optional<absl::Time> deadline,
                                          CancellationToken cancel_token) {
  size_t offset = 0;
  while (offset < data.size()) {
    short want_events = POLLOUT;
    std::string err;
    const ssize_t n = TryWrite(data.data() + offset, data.size() - offset,
                               &want_events, &err);
    if (n > 0) {
      offset += static_cast<size_t>(n);
      continue;
    }
    if (n == -2) {
      return RpcError(RpcErrorCode::kUnavailable,
                      absl::StrCat("Socket write failed: ", err));
    }
    RpcResult<void> w = WaitSocketFd(fd_, want_events, deadline, cancel_token);
    if (!w.ok()) {
      return w.error();
    }
  }
  return RpcResult<void>::Ok();
}

void TransportSocket::ShutdownTcp() {
  if (fd_ >= 0) {
    ::shutdown(fd_, SHUT_RDWR);
  }
}

void TransportSocket::Close() {
  if (ssl_ != nullptr) {
    ::ERR_clear_error();
    ::SSL_free(ssl_);
    ssl_ = nullptr;
  }
  if (fd_ >= 0) {
    ::close(fd_);
    fd_ = -1;
  }
}

// =============================================================================
// AcceptTlsSocket & ConnectTransportSocket
// =============================================================================

RpcResult<std::unique_ptr<TransportSocket>>
AcceptTlsSocket(int fd, const TlsServerContext &tls_ctx,
                absl::Duration handshake_timeout) {
  ConfigureSocketNonBlockingAndNoSigpipe(fd);
  SSL *ssl = ::SSL_new(tls_ctx.ctx());
  if (ssl == nullptr) {
    ::close(fd);
    return RpcError(RpcErrorCode::kInternal, "SSL_new failed");
  }
  ::SSL_set_fd(ssl, fd);

  const absl::Time deadline = absl::Now() + handshake_timeout;
  for (;;) {
    ::ERR_clear_error();
    const int rc = ::SSL_accept(ssl);
    if (rc == 1) {
      auto sock = std::make_unique<TransportSocket>(fd, ssl);
      sock->set_alpn_protocol(ExtractNegotiatedAlpn(ssl));
      sock->set_peer_subject(ExtractPeerSubject(ssl));
      return sock;
    }
    const int ssl_err = ::SSL_get_error(ssl, rc);
    short want = 0;
    if (ssl_err == SSL_ERROR_WANT_READ) {
      want = POLLIN;
    } else if (ssl_err == SSL_ERROR_WANT_WRITE) {
      want = POLLOUT;
    } else {
      const std::string msg = LastOpenSslError();
      ::SSL_free(ssl);
      ::close(fd);
      return RpcError(RpcErrorCode::kUnavailable,
                      absl::StrCat("TLS server handshake failed: ", msg));
    }
    RpcResult<void> w = WaitSocketFd(fd, want, deadline, CancellationToken{});
    if (!w.ok()) {
      ::SSL_free(ssl);
      ::close(fd);
      return w.error();
    }
  }
}

RpcResult<std::unique_ptr<TransportSocket>> ConnectTransportSocket(
    absl::string_view host, int port, const TlsClientContext *tls_ctx,
    absl::string_view default_sni_host, absl::optional<absl::Time> deadline,
    const CancellationToken &cancel_token) {
  struct addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  struct addrinfo *res_list = nullptr;
  const std::string host_str(host);
  const std::string port_str = absl::StrCat(port);
  const int gai_rc =
      ::getaddrinfo(host_str.c_str(), port_str.c_str(), &hints, &res_list);
  if (gai_rc != 0 || res_list == nullptr) {
    return RpcError(RpcErrorCode::kUnavailable,
                    absl::StrCat("Failed to resolve host '", host,
                                 "': ", ::gai_strerror(gai_rc)));
  }
  struct AddrInfoGuard {
    struct addrinfo *p;
    ~AddrInfoGuard() {
      if (p != nullptr) {
        ::freeaddrinfo(p);
      }
    }
  } gai_guard{res_list};

  int connected_fd = -1;
  RpcError last_err(RpcErrorCode::kUnavailable, "Failed to connect");

  for (struct addrinfo *ai = res_list; ai != nullptr; ai = ai->ai_next) {
    if (cancel_token.IsCancelled()) {
      return RpcError(RpcErrorCode::kCancelled, "Call cancelled");
    }
    if (deadline.has_value() && absl::Now() >= *deadline) {
      return RpcError(RpcErrorCode::kDeadlineExceeded,
                      "Deadline exceeded while connecting");
    }

    int fd = ::socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
    if (fd < 0) {
      continue;
    }
    ConfigureSocketNonBlockingAndNoSigpipe(fd);

    const int rc = ::connect(fd, ai->ai_addr, ai->ai_addrlen);
    if (rc == 0) {
      connected_fd = fd;
      break;
    }
    if (errno != EINPROGRESS) {
      last_err =
          RpcError(RpcErrorCode::kUnavailable,
                   absl::StrCat("connect() failed: ", std::strerror(errno)));
      ::close(fd);
      continue;
    }

    RpcResult<void> w = WaitSocketFd(fd, POLLOUT, deadline, cancel_token);
    if (!w.ok()) {
      ::close(fd);
      if (w.error().code() == RpcErrorCode::kCancelled ||
          w.error().code() == RpcErrorCode::kDeadlineExceeded) {
        return w.error();
      }
      last_err = w.error();
      continue;
    }

    int so_err = 0;
    socklen_t so_len = sizeof(so_err);
    if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) < 0 ||
        so_err != 0) {
      last_err =
          RpcError(RpcErrorCode::kUnavailable,
                   absl::StrCat("connect() failed: ",
                                std::strerror(so_err != 0 ? so_err : errno)));
      ::close(fd);
      continue;
    }
    connected_fd = fd;
    break;
  }

  if (connected_fd < 0) {
    return last_err;
  }

  if (tls_ctx == nullptr) {
    return std::make_unique<TransportSocket>(connected_fd, nullptr);
  }

  SSL *ssl = ::SSL_new(tls_ctx->ctx());
  if (ssl == nullptr) {
    ::close(connected_fd);
    return RpcError(RpcErrorCode::kInternal, "SSL_new failed");
  }
  ::SSL_set_fd(ssl, connected_fd);

  const std::string sni_host =
      !tls_ctx->options().server_name_override.empty()
          ? tls_ctx->options().server_name_override
          : (!default_sni_host.empty() ? std::string(default_sni_host)
                                       : host_str);
  if (!sni_host.empty() && !IsIpAddressLiteral(sni_host)) {
    ::SSL_set_tlsext_host_name(ssl, sni_host.c_str());
  }

  if (!tls_ctx->options().insecure_skip_verify && !sni_host.empty()) {
    X509_VERIFY_PARAM *vparam = ::SSL_get0_param(ssl);
    if (IsIpAddressLiteral(sni_host)) {
      ::X509_VERIFY_PARAM_set1_ip_asc(vparam, sni_host.c_str());
    } else {
      ::X509_VERIFY_PARAM_set1_host(vparam, sni_host.c_str(), sni_host.size());
    }
  }

  for (;;) {
    ::ERR_clear_error();
    const int rc = ::SSL_connect(ssl);
    if (rc == 1) {
      const std::string alpn = ExtractNegotiatedAlpn(ssl);
      if (!alpn.empty() && alpn != "h2") {
        ::SSL_free(ssl);
        ::close(connected_fd);
        return RpcError(RpcErrorCode::kUnavailable,
                        absl::StrCat("TLS server negotiated unsupported ALPN '",
                                     alpn, "' instead of 'h2'"));
      }
      auto sock = std::make_unique<TransportSocket>(connected_fd, ssl);
      sock->set_alpn_protocol(alpn);
      sock->set_peer_subject(ExtractPeerSubject(ssl));
      return sock;
    }
    const int ssl_err = ::SSL_get_error(ssl, rc);
    short want = 0;
    if (ssl_err == SSL_ERROR_WANT_READ) {
      want = POLLIN;
    } else if (ssl_err == SSL_ERROR_WANT_WRITE) {
      want = POLLOUT;
    } else {
      const std::string msg = LastOpenSslError();
      ::SSL_free(ssl);
      ::close(connected_fd);
      return RpcError(RpcErrorCode::kUnavailable,
                      absl::StrCat("TLS client handshake failed: ", msg));
    }
    RpcResult<void> w =
        WaitSocketFd(connected_fd, want, deadline, cancel_token);
    if (!w.ok()) {
      ::SSL_free(ssl);
      ::close(connected_fd);
      return w.error();
    }
  }
}

} // namespace internal
} // namespace rpc
} // namespace skir
