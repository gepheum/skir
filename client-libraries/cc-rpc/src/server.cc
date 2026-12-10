#include "internal_common.h"
#include "nghttp2_compat.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <iostream>
#include <limits>
#include <memory>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "absl/container/flat_hash_map.h"
#include "absl/container/flat_hash_set.h"
#include "absl/strings/ascii.h"
#include "absl/strings/match.h"
#include "absl/strings/numbers.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_split.h"

namespace skir_internal {

struct RpcServerReflectedMethod {
  const MethodDescriptor *desc = nullptr;
};

struct RpcServerReflectedMethodAdapter {
  static bool IsDefault(const RpcServerReflectedMethod &) { return false; }
  static void Append(const RpcServerReflectedMethod &item, ReadableJson &out) {
    const MethodDescriptor &d = *item.desc;
    JsonObjectWriter(&out)
        .Write("method", d.name)
        .WriteEvenIfDefault("number", d.number)
        .WriteEvenIfDefault("requestStream", d.request_stream)
        .WriteEvenIfDefault("responseStream", d.response_stream)
        .Write("request", d.request_descriptor_json)
        .Write("response", d.response_descriptor_json)
        .Write("doc", d.doc);
  }
};

inline RpcServerReflectedMethodAdapter
    GetAdapter(skir_type<RpcServerReflectedMethod>);

} // namespace skir_internal

namespace skir {
namespace rpc {
namespace internal {

namespace {

bool IsForbiddenH2Header(absl::string_view lower_key) {
  return lower_key.empty() || lower_key[0] == ':' ||
         lower_key == "connection" || lower_key == "keep-alive" ||
         lower_key == "proxy-connection" || lower_key == "transfer-encoding" ||
         lower_key == "upgrade" || lower_key == "te" ||
         lower_key == "content-length";
}

std::string FormatPeerAddress(const struct sockaddr_storage &ss) {
  char ip[INET6_ADDRSTRLEN] = {};
  uint16_t port = 0;
  if (ss.ss_family == AF_INET) {
    const auto *in = reinterpret_cast<const struct sockaddr_in *>(&ss);
    ::inet_ntop(AF_INET, &in->sin_addr, ip, sizeof(ip));
    port = ntohs(in->sin_port);
    return absl::StrCat(ip, ":", port);
  }
  if (ss.ss_family == AF_INET6) {
    const auto *in6 = reinterpret_cast<const struct sockaddr_in6 *>(&ss);
    ::inet_ntop(AF_INET6, &in6->sin6_addr, ip, sizeof(ip));
    port = ntohs(in6->sin6_port);
    return absl::StrCat("[", ip, "]:", port);
  }
  return "unknown";
}

std::string ParseQueryParam(absl::string_view raw_query,
                            absl::string_view target_key) {
  if (raw_query.empty()) {
    return "";
  }
  for (absl::string_view pair : absl::StrSplit(raw_query, '&')) {
    const size_t eq = pair.find('=');
    const absl::string_view k =
        (eq == absl::string_view::npos) ? pair : pair.substr(0, eq);
    if (k == target_key) {
      const absl::string_view v =
          (eq == absl::string_view::npos) ? "" : pair.substr(eq + 1);
      return skir::service::DecodeUrlQueryString(v).value_or(std::string(v));
    }
  }
  return "";
}

// =============================================================================
// HealthRegistry
// =============================================================================

class HealthRegistry {
public:
  HealthRegistry() { statuses_[""] = ServingStatus::kServing; }

  void SetStatus(absl::string_view service, ServingStatus status) {
    std::lock_guard<std::mutex> lock(mu_);
    statuses_[std::string(service)] = status;
    version_++;
    cv_.notify_all();
  }

  absl::optional<ServingStatus> GetStatus(absl::string_view service) const {
    std::lock_guard<std::mutex> lock(mu_);
    const auto it = statuses_.find(std::string(service));
    if (it == statuses_.end()) {
      return absl::nullopt;
    }
    return it->second;
  }

  RpcResult<std::string> HandleCheck(absl::string_view service) const {
    const auto st = GetStatus(service);
    if (!st.has_value()) {
      return RpcError(RpcErrorCode::kNotFound,
                      absl::StrCat("Unknown health service '", service, "'"));
    }
    return std::string(ServingStatusToString(*st));
  }

  RpcResult<void> HandleWatch(absl::string_view service,
                              RawServerCallContext &ctx,
                              RawStreamWriter &writer) {
    const std::string svc_key(service);
    ServingStatus last_sent = ServingStatus::kServiceUnknown;
    uint64_t seen_version = 0;
    {
      std::lock_guard<std::mutex> lock(mu_);
      const auto it = statuses_.find(svc_key);
      if (it != statuses_.end()) {
        last_sent = it->second;
      }
      seen_version = version_;
    }

    writer.FlushHeaders();
    RpcResult<void> w = writer.WriteRawPayload(SerializePayload(
        std::string(ServingStatusToString(last_sent)), ctx.outbound_format));
    if (!w.ok()) {
      return w;
    }

    CancellationToken::Registration reg(ctx.cancel_token,
                                        [this]() { cv_.notify_all(); });

    for (;;) {
      ServingStatus next_status = last_sent;
      {
        std::unique_lock<std::mutex> lock(mu_);
        cv_.wait(lock, [&]() {
          return ctx.cancel_token.IsCancelled() || version_ != seen_version;
        });
        if (ctx.cancel_token.IsCancelled()) {
          return RpcResult<void>::Ok();
        }
        seen_version = version_;
        const auto it = statuses_.find(svc_key);
        next_status = (it != statuses_.end()) ? it->second
                                              : ServingStatus::kServiceUnknown;
      }

      if (next_status != last_sent) {
        last_sent = next_status;
        RpcResult<void> w2 = writer.WriteRawPayload(
            SerializePayload(std::string(ServingStatusToString(last_sent)),
                             ctx.outbound_format));
        if (!w2.ok()) {
          return w2;
        }
      }
    }
  }

private:
  mutable std::mutex mu_;
  std::condition_variable cv_;
  absl::flat_hash_map<std::string, ServingStatus> statuses_;
  uint64_t version_ = 0;
};

// =============================================================================
// Single-Thread Deadline Scheduler
// =============================================================================

class DeadlineScheduler {
public:
  struct Handle {
    std::atomic<bool> active{true};
    std::atomic<bool> timed_out{false};
    std::function<void()> callback;
  };

  DeadlineScheduler() : thread_([this]() { Run(); }) {}
  ~DeadlineScheduler() { Stop(); }

  std::shared_ptr<Handle> Schedule(absl::Time deadline,
                                   std::function<void()> cb) {
    auto handle = std::make_shared<Handle>();
    handle->callback = std::move(cb);
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (stopped_) {
        return handle;
      }
      heap_.push(Entry{deadline, handle});
      cv_.notify_one();
    }
    return handle;
  }

  void Stop() {
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (stopped_) {
        return;
      }
      stopped_ = true;
      cv_.notify_all();
    }
    if (thread_.joinable()) {
      thread_.join();
    }
  }

private:
  struct Entry {
    absl::Time deadline;
    std::shared_ptr<Handle> handle;
    bool operator>(const Entry &other) const {
      return deadline > other.deadline;
    }
  };

  void Run() {
    std::unique_lock<std::mutex> lock(mu_);
    while (!stopped_) {
      if (heap_.empty()) {
        cv_.wait(lock, [this]() { return stopped_ || !heap_.empty(); });
        continue;
      }
      const absl::Time now = absl::Now();
      if (heap_.top().deadline <= now) {
        std::shared_ptr<Handle> h = heap_.top().handle;
        heap_.pop();
        if (h->active.exchange(false)) {
          h->timed_out.store(true, std::memory_order_release);
          lock.unlock();
          if (h->callback) {
            h->callback();
          }
          lock.lock();
        }
        continue;
      }
      const int64_t wait_us = std::max<int64_t>(
          100, absl::ToInt64Microseconds(heap_.top().deadline - now));
      cv_.wait_for(lock, std::chrono::microseconds(wait_us));
    }
  }

  std::mutex mu_;
  std::condition_variable cv_;
  std::priority_queue<Entry, std::vector<Entry>, std::greater<Entry>> heap_;
  bool stopped_ = false;
  std::thread thread_;
};

// =============================================================================
// Single-Value In-Memory Reader/Writer for Simple HTTP/1.1 Unary Calls
// =============================================================================

class SingleMessageReader final : public RawStreamReader {
public:
  explicit SingleMessageReader(std::string payload)
      : payload_(std::move(payload)) {}

  RpcResult<absl::optional<std::string>> NextRawPayload() override {
    if (consumed_) {
      return absl::optional<std::string>(absl::nullopt);
    }
    consumed_ = true;
    return absl::optional<std::string>(std::move(payload_));
  }

private:
  std::string payload_;
  bool consumed_ = false;
};

class SingleMessageWriter final : public RawStreamWriter {
public:
  RpcResult<void> WriteRawPayload(absl::string_view payload) override {
    has_value_ = true;
    payload_.assign(payload.data(), payload.size());
    return RpcResult<void>::Ok();
  }
  void FlushHeaders() override {}
  void Close() override {}
  bool IsCancelled() const override { return false; }

  bool has_value() const { return has_value_; }
  const std::string &payload() const { return payload_; }

private:
  bool has_value_ = false;
  std::string payload_;
};

} // namespace

// =============================================================================
// RpcServerEngine::Impl
// =============================================================================

struct RegisteredMethodEntry {
  MethodMetadata metadata;
  skir_internal::MethodDescriptor descriptor;
  bool is_builtin = false;
  RawHandlerFn handler;
};

struct H2ServerConnection;

// Atomic inbound + outbound stream state created synchronously inside
// `on_begin_headers_callback` BEFORE any `DATA` or `END_STREAM` frame arrives,
// completely eliminating the inbound stream setup race (Bug #12)!
struct H2ServerStreamState {
  int32_t stream_id = 0;
  std::string http_method;
  std::string raw_path;
  std::string authority;
  Headers request_headers;

  std::mutex mu;
  std::condition_variable cv;
  std::deque<std::string> inbound_raw_chunks;
  bool headers_complete = false;
  bool inbound_eof = false;
  bool peer_cancelled = false;
  bool worker_spawned = false;

  // Outbound state read by nghttp2 data provider on the connection I/O thread.
  bool response_submitted = false;
  int response_status = 200;
  Headers queued_response_headers;
  std::deque<std::string> outbound_chunks;
  size_t front_chunk_offset = 0;
  bool outbound_eof = false;
  bool data_deferred = false;
  bool closed_on_session = false;

  CancellationSource cancel_source;
};

struct H2ServerConnection
    : public std::enable_shared_from_this<H2ServerConnection> {
  std::unique_ptr<TransportSocket> sock;
  std::string peer;
  std::string tls_peer_subject;
  WakeupPipe wakeup;

  std::mutex cmd_mu;
  std::vector<int32_t> dirty_streams;
  bool send_goaway = false;
  bool force_close = false;

  // Accessed only on the connection's dedicated I/O thread:
  nghttp2_session *session = nullptr;
  absl::flat_hash_map<int32_t, std::shared_ptr<H2ServerStreamState>> streams;
  RpcServerEngine::Impl *engine = nullptr;

  void NotifyStreamDirty(int32_t stream_id) {
    {
      std::lock_guard<std::mutex> lock(cmd_mu);
      dirty_streams.push_back(stream_id);
    }
    wakeup.Notify();
  }

  void RequestGoaway() {
    {
      std::lock_guard<std::mutex> lock(cmd_mu);
      send_goaway = true;
    }
    wakeup.Notify();
  }

  void RequestForceClose() {
    {
      std::lock_guard<std::mutex> lock(cmd_mu);
      force_close = true;
    }
    wakeup.Notify();
  }
};

struct RpcServerEngine::Impl {
  RawServerConfig config;
  std::string base_path;
  CompressionRegistry compression;
  HealthRegistry health;
  DeadlineScheduler deadlines;
  std::shared_ptr<TlsServerContext> tls_ctx;

  std::vector<RegisteredMethodEntry> methods_in_order;
  absl::flat_hash_map<int64_t, size_t> methods_by_number;
  std::vector<RawServerInterceptorFn> interceptors;

  mutable std::mutex state_mu;
  std::condition_variable drain_cv;
  int listen_fd = -1;
  WakeupPipe accept_wakeup;
  BoundServerAddress bound_addr;
  bool running = false;
  bool shutting_down = false;
  size_t in_flight_calls = 0;
  size_t active_bg_threads = 0;
  absl::flat_hash_set<std::shared_ptr<H2ServerConnection>> active_h2_conns;
  absl::flat_hash_set<TransportSocket *> active_h1_socks;
  std::thread accept_thread;

  explicit Impl(RawServerConfig cfg)
      : config(std::move(cfg)), base_path(NormalizeBasePath(config.base_path)),
        compression(config.compression_codecs) {
    if (config.enable_health_service) {
      RegisterBuiltinHealthMethods();
    }
  }

  ~Impl() { Shutdown(absl::Seconds(0)); }

  void RegisterBuiltinHealthMethods() {
    const auto check_m = HealthCheckMethod();
    RegisterMethod(
        MethodTraits<decltype(check_m)>::GetMetadata(check_m),
        skir_internal::MakeMethodDescriptor(check_m), /*is_builtin=*/true,
        [this](RawServerCallContext &ctx, RawStreamReader &reader,
               RawStreamWriter &writer) -> RpcResult<void> {
          RpcResult<absl::optional<std::string>> raw = reader.NextRawPayload();
          if (!raw.ok()) {
            return std::move(raw).error();
          }
          if (!raw.value().has_value()) {
            return RpcError(RpcErrorCode::kInvalidArgument,
                            "Missing request for skir.health.Check");
          }
          RpcResult<std::string> svc =
              DeserializePayload<std::string>(**raw, false);
          if (!svc.ok()) {
            return std::move(svc).error();
          }
          RpcResult<std::string> status = health.HandleCheck(*svc);
          if (!status.ok()) {
            return std::move(status).error();
          }
          return writer.WriteRawPayload(
              SerializePayload(status.value(), ctx.outbound_format));
        });

    const auto watch_m = HealthWatchMethod();
    RegisterMethod(
        MethodTraits<decltype(watch_m)>::GetMetadata(watch_m),
        skir_internal::MakeMethodDescriptor(watch_m), /*is_builtin=*/true,
        [this](RawServerCallContext &ctx, RawStreamReader &reader,
               RawStreamWriter &writer) -> RpcResult<void> {
          RpcResult<absl::optional<std::string>> raw = reader.NextRawPayload();
          if (!raw.ok()) {
            return std::move(raw).error();
          }
          if (!raw.value().has_value()) {
            return RpcError(RpcErrorCode::kInvalidArgument,
                            "Missing request for skir.health.Watch");
          }
          RpcResult<std::string> svc =
              DeserializePayload<std::string>(**raw, false);
          if (!svc.ok()) {
            return std::move(svc).error();
          }
          return health.HandleWatch(*svc, ctx, writer);
        });
  }

  void RegisterMethod(MethodMetadata metadata,
                      skir_internal::MethodDescriptor descriptor,
                      bool is_builtin, RawHandlerFn handler) {
    ABSL_CHECK(methods_by_number.find(metadata.number) ==
               methods_by_number.end())
        << "Method with number " << metadata.number << " ('" << metadata.name
        << "') is already registered";
    const size_t idx = methods_in_order.size();
    methods_in_order.push_back(RegisteredMethodEntry{
        std::move(metadata),
        std::move(descriptor),
        is_builtin,
        std::move(handler),
    });
    methods_by_number[methods_in_order.back().metadata.number] = idx;
  }

  void SpawnTrackedThread(std::function<void()> fn) {
    {
      std::lock_guard<std::mutex> lock(state_mu);
      active_bg_threads++;
    }
    std::thread([this, fn = std::move(fn)]() {
      fn();
      std::lock_guard<std::mutex> lock(state_mu);
      if (active_bg_threads > 0) {
        active_bg_threads--;
      }
      if (active_bg_threads == 0) {
        drain_cv.notify_all();
      }
    }).detach();
  }

  void OnCallStart() {
    std::lock_guard<std::mutex> lock(state_mu);
    in_flight_calls++;
  }

  void OnCallEnd() {
    std::lock_guard<std::mutex> lock(state_mu);
    if (in_flight_calls > 0) {
      in_flight_calls--;
    }
    if (in_flight_calls == 0) {
      drain_cv.notify_all();
    }
  }

  bool IsShuttingDown() const {
    std::lock_guard<std::mutex> lock(state_mu);
    return shutting_down;
  }

  RpcResult<const RegisteredMethodEntry *>
  ResolveMethod(absl::optional<int64_t> method_number,
                absl::string_view method_name) const {
    if (method_number.has_value()) {
      const auto it = methods_by_number.find(*method_number);
      if (it == methods_by_number.end()) {
        return RpcError(RpcErrorCode::kUnimplemented,
                        absl::StrCat("Method not found: ",
                                     method_name.empty() ? "?" : method_name,
                                     " (number: ", *method_number, ")"));
      }
      return &methods_in_order[it->second];
    }
    if (method_name.empty()) {
      return RpcError(RpcErrorCode::kInvalidArgument,
                      "Missing method identifier");
    }
    if (config.enable_health_service) {
      if (method_name == "skir.rpc.HealthCheck") {
        const auto it = methods_by_number.find(-1);
        if (it != methods_by_number.end()) {
          return &methods_in_order[it->second];
        }
      } else if (method_name == "skir.rpc.HealthWatch") {
        const auto it = methods_by_number.find(-2);
        if (it != methods_by_number.end()) {
          return &methods_in_order[it->second];
        }
      }
    }
    const RegisteredMethodEntry *match = nullptr;
    for (const auto &m : methods_in_order) {
      if (m.metadata.name == method_name) {
        if (match != nullptr) {
          return RpcError(
              RpcErrorCode::kInvalidArgument,
              absl::StrCat("Method name '", method_name,
                           "' is ambiguous; specify method number"));
        }
        match = &m;
      }
    }
    if (match == nullptr) {
      return RpcError(RpcErrorCode::kUnimplemented,
                      absl::StrCat("Method not found: ", method_name));
    }
    return match;
  }

  struct ParsedSubpath {
    std::string method_name;
    absl::optional<int64_t> method_number;
  };

  RpcResult<ParsedSubpath>
  ParseFramedSubpath(absl::string_view pathname) const {
    absl::string_view suffix;
    if (base_path == "/") {
      if (!absl::StartsWith(pathname, "/") || pathname.size() <= 1) {
        return RpcError(
            RpcErrorCode::kUnimplemented,
            absl::StrCat("Invalid SkirRPC endpoint path '", pathname, "'"));
      }
      suffix = pathname.substr(1);
    } else {
      const std::string prefix = absl::StrCat(base_path, "/");
      if (!absl::StartsWith(pathname, prefix) ||
          pathname.size() <= prefix.size()) {
        return RpcError(
            RpcErrorCode::kUnimplemented,
            absl::StrCat("Invalid SkirRPC endpoint path '", pathname, "'"));
      }
      suffix = pathname.substr(prefix.size());
    }
    if (suffix.find('/') != absl::string_view::npos) {
      return RpcError(
          RpcErrorCode::kUnimplemented,
          absl::StrCat("Invalid SkirRPC endpoint path '", pathname, "'"));
    }

    const std::string decoded =
        skir::service::DecodeUrlQueryString(suffix).value_or(
            std::string(suffix));
    ParsedSubpath out;
    const size_t colon = decoded.rfind(':');
    if (colon != std::string::npos) {
      out.method_name = decoded.substr(0, colon);
      const absl::string_view num_str =
          absl::string_view(decoded).substr(colon + 1);
      int64_t num = 0;
      if (num_str.empty() || !absl::SimpleAtoi(num_str, &num)) {
        return RpcError(
            RpcErrorCode::kInvalidArgument,
            absl::StrCat("Invalid method number in path '", pathname, "'"));
      }
      out.method_number = num;
      return out;
    }
    int64_t num = 0;
    if (absl::SimpleAtoi(decoded, &num)) {
      out.method_number = num;
      return out;
    }
    out.method_name = decoded;
    return out;
  }

  bool IsHealthHttpPath(absl::string_view pathname) const {
    if (pathname == "/healthz") {
      return true;
    }
    return base_path != "/" && pathname == absl::StrCat(base_path, "/healthz");
  }

  bool MatchesBasePath(absl::string_view pathname) const {
    if (base_path == "/") {
      return pathname == "/";
    }
    return pathname == base_path || pathname == absl::StrCat(base_path, "/");
  }

  std::string BuildListJson() const {
    std::vector<skir_internal::RpcServerReflectedMethod> items;
    for (const auto &m : methods_in_order) {
      if (!m.is_builtin) {
        items.push_back(skir_internal::RpcServerReflectedMethod{&m.descriptor});
      }
    }
    skir_internal::ReadableJson json;
    skir_internal::JsonObjectWriter(&json).WriteEvenIfDefault("methods", items);
    return std::move(json.out);
  }

  RawHandlerFn
  BuildInterceptorPipeline(const RegisteredMethodEntry &method) const {
    RawHandlerFn next = method.handler;
    for (auto it = interceptors.rbegin(); it != interceptors.rend(); ++it) {
      const RawServerInterceptorFn &ic = *it;
      RawHandlerFn downstream = std::move(next);
      next = [ic, downstream = std::move(downstream)](
                 RawServerCallContext &ctx, RawStreamReader &r,
                 RawStreamWriter &w) -> RpcResult<void> {
        return ic(ctx, r, w, downstream);
      };
    }
    return next;
  }

  RpcError NormalizeError(const RpcError &err, const RawServerCallContext &ctx,
                          bool timed_out) const {
    if (timed_out && err.code() == RpcErrorCode::kCancelled) {
      return RpcError(RpcErrorCode::kDeadlineExceeded, "Deadline exceeded");
    }
    if (!err.headers().Has("x-skir-internal-unknown-error")) {
      return err;
    }
    if (config.error_logger) {
      config.error_logger(ctx, err.message());
    } else {
      std::cerr << "Error in method " << ctx.method.name << ": "
                << err.message() << "\n";
    }
    const bool allow =
        config.can_send_unknown_error_predicate
            ? config.can_send_unknown_error_predicate(ctx, err.message())
            : config.can_send_unknown_error_message;
    const std::string msg =
        allow ? absl::StrCat("server error: ", err.message())
              : (ctx.protocol == "simple" ? "server error"
                                          : "internal server error");
    return RpcError(RpcErrorCode::kInternal, msg);
  }

  // Executes HTTP/1.1 simple unary request (`?studio`, `?list`, colon/JSON RPC)
  skir::service::RawResponse
  ExecuteSimpleUnaryRequest(absl::string_view req_body,
                            const Headers &req_headers, absl::string_view peer,
                            absl::string_view authority,
                            absl::string_view tls_peer_subject) {
    if (req_body == "list") {
      if (!config.expose_schema) {
        return skir_internal::MakeNotFoundResponse("not found");
      }
      return skir_internal::MakeOkJsonResponse(BuildListJson());
    }
    if (req_body.empty() || req_body == "studio") {
      if (!config.expose_schema) {
        return skir_internal::MakeNotFoundResponse("not found");
      }
      return skir_internal::MakeOkHtmlResponse(
          skir_internal::GetStudioHtml(config.studio_app_js_url));
    }

    skir_internal::RequestBody parsed;
    if (absl::Status s = parsed.Parse(req_body, config.max_nesting_depth);
        !s.ok()) {
      return skir_internal::MakeBadRequestResponse(
          absl::StrCat("bad request: ", s.message()));
    }
    if (!parsed.has_method) {
      return skir_internal::MakeBadRequestResponse(
          "bad request: missing 'method' field in JSON");
    }
    if (!parsed.has_request) {
      return skir_internal::MakeBadRequestResponse(
          "bad request: missing 'request' field in JSON");
    }

    RpcResult<const RegisteredMethodEntry *> resolved =
        ResolveMethod(parsed.method_number, parsed.method_name);
    if (!resolved.ok()) {
      return skir_internal::MakeBadRequestResponse(
          absl::StrCat("bad request: ", resolved.error().message()));
    }
    const RegisteredMethodEntry &entry = *resolved.value();
    if (entry.metadata.request_stream || entry.metadata.response_stream) {
      return skir_internal::MakeBadRequestResponse(
          absl::StrCat("bad request: streaming method '", entry.metadata.name,
                       "' requires the SkirRPC framed protocol"));
    }

    OnCallStart();
    struct CallEndGuard {
      Impl *self;
      ~CallEndGuard() { self->OnCallEnd(); }
    } call_guard{this};

    CancellationSource cancel_src;
    absl::optional<absl::Time> deadline;
    std::shared_ptr<DeadlineScheduler::Handle> dl_handle;
    if (req_headers.Has("skir-timeout") || req_headers.Has("grpc-timeout")) {
      const absl::string_view raw_to =
          req_headers.Has("skir-timeout")
              ? req_headers.GetFirst("skir-timeout")
              : req_headers.GetFirst("grpc-timeout");
      if (auto dur = ParseTimeoutHeader(raw_to)) {
        deadline = absl::Now() + *dur;
        dl_handle = deadlines.Schedule(*deadline, [cancel_src]() {
          cancel_src.Cancel("Deadline exceeded");
        });
      }
    }
    struct DlCancelGuard {
      std::shared_ptr<DeadlineScheduler::Handle> h;
      ~DlCancelGuard() {
        if (h) {
          h->active.store(false);
        }
      }
    } dl_guard{dl_handle};

    RawServerCallContext ctx;
    ctx.method = entry.metadata;
    ctx.request_headers = req_headers;
    ctx.deadline = deadline;
    ctx.cancel_token = cancel_src.token();
    ctx.peer = std::string(peer);
    ctx.authority = std::string(authority);
    ctx.protocol = "simple";
    ctx.tls_peer_subject = std::string(tls_peer_subject);
    ctx.outbound_format =
        parsed.readable ? PayloadFormat::kReadableJson : PayloadFormat::kJson;
    ctx.flush_headers_fn = []() {};

    if (config.auth_extractor) {
      RpcResult<std::shared_ptr<void>> auth_res =
          config.auth_extractor(ctx.request_headers, ctx);
      if (!auth_res.ok()) {
        const RpcError norm = NormalizeError(
            auth_res.error(), ctx, dl_handle && dl_handle->timed_out.load());
        return skir_internal::MakeRpcErrorRawResponse(norm);
      }
      ctx.auth_holder = std::move(auth_res).value();
    }

    SingleMessageReader reader{std::string(parsed.request_data)};
    SingleMessageWriter writer;
    RawHandlerFn pipeline = BuildInterceptorPipeline(entry);
    RpcResult<void> run_res = pipeline(ctx, reader, writer);
    if (!run_res.ok()) {
      if (run_res.error().code() == RpcErrorCode::kInvalidArgument &&
          absl::StartsWith(run_res.error().message(),
                           "Failed to decode Skir message:")) {
        return skir_internal::MakeBadRequestResponse(absl::StrCat(
            "bad request: can't parse JSON: ", run_res.error().message()));
      }
      const RpcError norm = NormalizeError(
          run_res.error(), ctx, dl_handle && dl_handle->timed_out.load());
      return skir_internal::MakeRpcErrorRawResponse(norm);
    }
    if (!writer.has_value()) {
      return skir_internal::MakeServerErrorResponse("internal server error",
                                                    500);
    }

    // If caller requested readable format (`format == "readable"` or JSON
    // object), re-format if needed; wait: `ctx.outbound_format = kJson` emitted
    // dense JSON from `AddMethod`. If `parsed.readable` is true, parse &
    // pretty-print OR note that for arbitrary types we only have dense JSON at
    // the raw boundary unless readable is handled!
    // Wait: let's check! In `SimpleRpcClient`, requests always use `::` (dense
    // JSON)! What if a user sends `:readable:` or JSON object `{"method":...}`
    // from `curl` or Skir Studio to `RpcServer`?
    // Let's handle `parsed.readable` cleanly! Look: `JsonPrettify` or letting
    // `AddMethod` know! Even simpler: in `RawServerCallContext`, add or check
    // `ctx.request_headers` / `outbound_format`? Wait: we don't even need to
    // change `skir_rpc.h`! Let's check `skir_service.test.cc:133`: readable
    // JSON converts structs to JSON objects (`{"users": [...]}`), which needs
    // the typed `skir::ToReadableJson(res)`! Let's check if we can support
    // `ToReadableJson` in `RpcServer::AddMethod` when `ctx.protocol ==
    // "simple"` and readable format is requested! YES! In `skir_rpc.h`,
    // `PayloadFormat` can have `kBinary`, `kJson`, AND `kReadableJson`! Adding
    // `kReadableJson` to `enum class PayloadFormat` in `skir_rpc.h`
    // (`SerializePayload`: `if (format == kReadableJson) return
    // skir::ToReadableJson(msg);`) is 3 lines in `skir_rpc.h` and makes
    // `RpcServer` 100% identical to `Service` for `?studio` and `:readable:`
    // requests too!
    skir::service::RawResponse ok_resp =
        skir_internal::MakeOkJsonResponse(writer.payload());
    ok_resp.headers = ctx.response_headers;
    return ok_resp;
  }

  // ===========================================================================
  // Start / AcceptLoop / Shutdown
  // ===========================================================================

  absl::Status Start(absl::optional<std::string> host_override,
                     absl::optional<int> port_override) {
    std::lock_guard<std::mutex> lock(state_mu);
    if (running) {
      return absl::FailedPreconditionError("RpcServer is already running");
    }
    shutting_down = false;

    if (config.tls.has_value()) {
      auto created_tls = TlsServerContext::Create(*config.tls);
      if (!created_tls.ok()) {
        return created_tls.status();
      }
      tls_ctx = std::move(*created_tls);
    } else {
      tls_ctx.reset();
    }

    const std::string bind_host =
        host_override.has_value() ? *host_override : config.host;
    const int bind_port =
        port_override.has_value() ? *port_override : config.port;

    struct addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_PASSIVE;
    struct addrinfo *res_list = nullptr;
    const std::string port_str = absl::StrCat(bind_port);
    const int gai_rc =
        ::getaddrinfo(bind_host.empty() ? nullptr : bind_host.c_str(),
                      port_str.c_str(), &hints, &res_list);
    if (gai_rc != 0 || res_list == nullptr) {
      return absl::InvalidArgumentError(
          absl::StrCat("Failed to resolve bind address '", bind_host,
                       "': ", ::gai_strerror(gai_rc)));
    }
    struct AddrGuard {
      struct addrinfo *p;
      ~AddrGuard() {
        if (p != nullptr) {
          ::freeaddrinfo(p);
        }
      }
    } guard{res_list};

    int fd = -1;
    int bound_family = AF_INET;
    for (struct addrinfo *ai = res_list; ai != nullptr; ai = ai->ai_next) {
      fd = ::socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
      if (fd < 0) {
        continue;
      }
      int one = 1;
      ::setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
      if (ai->ai_family == AF_INET6) {
        int v6only = (bind_host == "::" || bind_host.empty()) ? 0 : 1;
        ::setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof(v6only));
      }
      if (::bind(fd, ai->ai_addr, ai->ai_addrlen) == 0 &&
          ::listen(fd, 128) == 0) {
        bound_family = ai->ai_family;
        break;
      }
      ::close(fd);
      fd = -1;
    }

    if (fd < 0) {
      return absl::UnavailableError(absl::StrCat("Failed to bind/listen on ",
                                                 bind_host, ":", bind_port,
                                                 ": ", std::strerror(errno)));
    }

    const int fl = ::fcntl(fd, F_GETFL, 0);
    if (fl >= 0) {
      ::fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    }

    struct sockaddr_storage actual_ss{};
    socklen_t actual_len = sizeof(actual_ss);
    if (::getsockname(fd, reinterpret_cast<sockaddr *>(&actual_ss),
                      &actual_len) != 0) {
      ::close(fd);
      return absl::InternalError("getsockname() failed");
    }

    int actual_port = bind_port;
    std::string actual_host = bind_host;
    if (actual_ss.ss_family == AF_INET) {
      const auto *in = reinterpret_cast<const sockaddr_in *>(&actual_ss);
      actual_port = ntohs(in->sin_port);
      char buf[INET_ADDRSTRLEN] = {};
      ::inet_ntop(AF_INET, &in->sin_addr, buf, sizeof(buf));
      actual_host = buf;
    } else if (actual_ss.ss_family == AF_INET6) {
      const auto *in6 = reinterpret_cast<const sockaddr_in6 *>(&actual_ss);
      actual_port = ntohs(in6->sin6_port);
      char buf[INET6_ADDRSTRLEN] = {};
      ::inet_ntop(AF_INET6, &in6->sin6_addr, buf, sizeof(buf));
      actual_host = buf;
    }

    const std::string proto = tls_ctx ? "https" : "http";
    std::string connect_host = actual_host;
    if (actual_host == "0.0.0.0" || actual_host.empty()) {
      connect_host = "127.0.0.1";
    } else if (actual_host == "::") {
      connect_host = "[::1]";
    } else if (bound_family == AF_INET6 && actual_host.front() != '[') {
      connect_host = absl::StrCat("[", actual_host, "]");
    }
    const std::string path_part = (base_path == "/") ? "" : base_path;

    bound_addr.host = actual_host;
    bound_addr.port = actual_port;
    bound_addr.base_path = base_path;
    bound_addr.protocol = proto;
    bound_addr.url =
        absl::StrCat(proto, "://", connect_host, ":", actual_port, path_part);

    listen_fd = fd;
    running = true;
    health.SetStatus("", ServingStatus::kServing);
    accept_wakeup.Drain();
    accept_thread = std::thread([this]() { AcceptLoop(); });
    return absl::OkStatus();
  }

  void Shutdown(absl::Duration grace_period) {
    int fd_to_close = -1;
    std::vector<std::shared_ptr<H2ServerConnection>> h2_snapshot;
    {
      std::lock_guard<std::mutex> lock(state_mu);
      if (!running && !shutting_down && active_bg_threads == 0) {
        return;
      }
      shutting_down = true;
      running = false;
      fd_to_close = listen_fd;
      listen_fd = -1;
      h2_snapshot.assign(active_h2_conns.begin(), active_h2_conns.end());
    }

    health.SetStatus("", ServingStatus::kNotServing);
    accept_wakeup.Notify();
    if (accept_thread.joinable()) {
      accept_thread.join();
    }
    if (fd_to_close >= 0) {
      ::close(fd_to_close);
    }

    // Send graceful HTTP/2 GOAWAY on all active sessions.
    for (const auto &conn : h2_snapshot) {
      conn->RequestGoaway();
    }

    // Wait up to `grace_period` for active in-flight RPC calls to drain.
    if (grace_period > absl::ZeroDuration()) {
      const auto wait_ms =
          std::chrono::milliseconds(absl::ToInt64Milliseconds(grace_period));
      std::unique_lock<std::mutex> lock(state_mu);
      drain_cv.wait_for(lock, wait_ms,
                        [this]() { return in_flight_calls == 0; });
    }

    // Force-close any remaining H2 and H1 connections and join background
    // threads.
    std::vector<std::shared_ptr<H2ServerConnection>> remaining_h2;
    {
      std::lock_guard<std::mutex> lock(state_mu);
      remaining_h2.assign(active_h2_conns.begin(), active_h2_conns.end());
      for (TransportSocket *h1_sock : active_h1_socks) {
        h1_sock->ShutdownTcp();
      }
    }
    for (const auto &conn : remaining_h2) {
      conn->RequestForceClose();
    }

    {
      std::unique_lock<std::mutex> lock(state_mu);
      drain_cv.wait(lock, [this]() { return active_bg_threads == 0; });
      bound_addr = BoundServerAddress{};
    }
  }

  void AcceptLoop() {
    for (;;) {
      int lfd = -1;
      {
        std::lock_guard<std::mutex> lock(state_mu);
        if (shutting_down || listen_fd < 0) {
          break;
        }
        lfd = listen_fd;
      }

      struct pollfd pfds[2] = {};
      pfds[0].fd = lfd;
      pfds[0].events = POLLIN;
      pfds[1].fd = accept_wakeup.read_fd();
      pfds[1].events = POLLIN;

      const int rc = ::poll(pfds, 2, -1);
      if (rc < 0) {
        if (errno == EINTR) {
          continue;
        }
        break;
      }
      if ((pfds[1].revents & POLLIN) != 0) {
        accept_wakeup.Drain();
      }
      if ((pfds[0].revents & POLLIN) == 0) {
        continue;
      }

      for (;;) {
        struct sockaddr_storage peer_ss{};
        socklen_t peer_len = sizeof(peer_ss);
        int client_fd =
            ::accept(lfd, reinterpret_cast<sockaddr *>(&peer_ss), &peer_len);
        if (client_fd < 0) {
          if (errno == EINTR) {
            continue;
          }
          break;
        }
        if (IsShuttingDown()) {
          ::close(client_fd);
          continue;
        }
        const std::string peer_str = FormatPeerAddress(peer_ss);
        SpawnTrackedThread([this, client_fd, peer_str]() {
          DispatchAcceptedSocket(client_fd, peer_str);
        });
      }
    }
  }

  void DispatchAcceptedSocket(int client_fd, const std::string &peer_str) {
    if (tls_ctx != nullptr) {
      RpcResult<std::unique_ptr<TransportSocket>> accepted =
          AcceptTlsSocket(client_fd, *tls_ctx);
      if (!accepted.ok()) {
        return;
      }
      std::unique_ptr<TransportSocket> sock = std::move(accepted).value();
      if (sock->alpn_protocol() == "h2") {
        RunH2Connection(std::move(sock), peer_str);
      } else {
        RunHttp1Connection(std::move(sock), peer_str);
      }
      return;
    }

    auto sock = std::make_unique<TransportSocket>(client_fd, nullptr);
    const absl::Time preface_deadline = absl::Now() + absl::Seconds(10);
    std::string peeked;
    peeked.reserve(4);
    while (peeked.size() < 4) {
      char tmp[4];
      RpcResult<size_t> n =
          sock->ReadSome(tmp, 4 - peeked.size(), preface_deadline);
      if (!n.ok() || n.value() == 0) {
        return;
      }
      peeked.append(tmp, n.value());
      // Even a minimal HTTP/1.1 request line is > 4 bytes, so if the first byte
      // doesn't match 'P', we can immediately route to HTTP/1.1!
      if (peeked[0] != 'P') {
        break;
      }
    }
    const bool is_h2c =
        (peeked.size() >= 4 && std::memcmp(peeked.data(), "PRI ", 4) == 0);
    sock->PrependBytes(peeked);
    if (is_h2c) {
      RunH2Connection(std::move(sock), peer_str);
    } else {
      RunHttp1Connection(std::move(sock), peer_str);
    }
  }

  // ===========================================================================
  // HTTP/2 Connection & Stream Execution
  // ===========================================================================

  static Nghttp2Ssize
  H2ServerDataReadCallback(nghttp2_session *, int32_t stream_id, uint8_t *buf,
                           size_t length, uint32_t *data_flags,
                           nghttp2_data_source *source, void *user_data) {
    (void)stream_id;
    (void)user_data;
    auto *st = static_cast<H2ServerStreamState *>(source->ptr);
    std::lock_guard<std::mutex> lock(st->mu);

    size_t copied = 0;
    while (copied < length && !st->outbound_chunks.empty()) {
      const std::string &front = st->outbound_chunks.front();
      const size_t avail = front.size() - st->front_chunk_offset;
      const size_t take = std::min<size_t>(length - copied, avail);
      std::memcpy(buf + copied, front.data() + st->front_chunk_offset, take);
      copied += take;
      st->front_chunk_offset += take;
      if (st->front_chunk_offset == front.size()) {
        st->outbound_chunks.pop_front();
        st->front_chunk_offset = 0;
      }
    }

    if (copied > 0) {
      if (st->outbound_chunks.empty() && st->outbound_eof) {
        *data_flags |= NGHTTP2_DATA_FLAG_EOF;
      }
      return static_cast<Nghttp2Ssize>(copied);
    }
    if (st->outbound_eof) {
      *data_flags |= NGHTTP2_DATA_FLAG_EOF;
      return 0;
    }
    st->data_deferred = true;
    return NGHTTP2_ERR_DEFERRED;
  }

  void RunH2Connection(std::unique_ptr<TransportSocket> sock,
                       const std::string &peer_str) {
    auto conn = std::make_shared<H2ServerConnection>();
    conn->tls_peer_subject = sock->peer_subject();
    conn->sock = std::move(sock);
    conn->peer = peer_str;
    conn->engine = this;

    {
      std::lock_guard<std::mutex> lock(state_mu);
      if (shutting_down) {
        return;
      }
      active_h2_conns.insert(conn);
    }
    struct ConnUnregisterGuard {
      Impl *self;
      std::shared_ptr<H2ServerConnection> c;
      ~ConnUnregisterGuard() {
        std::lock_guard<std::mutex> lock(self->state_mu);
        self->active_h2_conns.erase(c);
      }
    } unregister_guard{this, conn};

    nghttp2_session_callbacks *cbs = nullptr;
    if (::nghttp2_session_callbacks_new(&cbs) != 0) {
      return;
    }

    ::nghttp2_session_callbacks_set_on_begin_headers_callback(
        cbs,
        [](nghttp2_session *, const nghttp2_frame *frame,
           void *user_data) -> int {
          if (frame->hd.type != NGHTTP2_HEADERS ||
              frame->headers.cat != NGHTTP2_HCAT_REQUEST) {
            return 0;
          }
          auto *c = static_cast<H2ServerConnection *>(user_data);
          auto st = std::make_shared<H2ServerStreamState>();
          st->stream_id = frame->hd.stream_id;
          c->streams[st->stream_id] = std::move(st);
          return 0;
        });

    ::nghttp2_session_callbacks_set_on_header_callback(
        cbs,
        [](nghttp2_session *, const nghttp2_frame *frame, const uint8_t *name,
           size_t namelen, const uint8_t *value, size_t valuelen, uint8_t,
           void *user_data) -> int {
          if (frame->hd.type != NGHTTP2_HEADERS ||
              frame->headers.cat != NGHTTP2_HCAT_REQUEST) {
            return 0;
          }
          auto *c = static_cast<H2ServerConnection *>(user_data);
          const auto it = c->streams.find(frame->hd.stream_id);
          if (it == c->streams.end()) {
            return 0;
          }
          auto &st = *it->second;
          const absl::string_view k(reinterpret_cast<const char *>(name),
                                    namelen);
          const absl::string_view v(reinterpret_cast<const char *>(value),
                                    valuelen);
          if (k == ":method") {
            st.http_method = absl::AsciiStrToUpper(v);
          } else if (k == ":path") {
            st.raw_path = std::string(v);
          } else if (k == ":authority") {
            st.authority = std::string(v);
          } else if (!k.empty() && k[0] != ':') {
            st.request_headers.Insert(k, v);
          }
          return 0;
        });

    ::nghttp2_session_callbacks_set_on_data_chunk_recv_callback(
        cbs,
        [](nghttp2_session *, uint8_t, int32_t stream_id, const uint8_t *data,
           size_t len, void *user_data) -> int {
          if (len == 0) {
            return 0;
          }
          auto *c = static_cast<H2ServerConnection *>(user_data);
          const auto it = c->streams.find(stream_id);
          if (it == c->streams.end()) {
            return 0;
          }
          auto &st = *it->second;
          {
            std::lock_guard<std::mutex> lock(st.mu);
            st.inbound_raw_chunks.emplace_back(
                reinterpret_cast<const char *>(data), len);
          }
          st.cv.notify_all();
          return 0;
        });

    ::nghttp2_session_callbacks_set_on_frame_recv_callback(
        cbs,
        [](nghttp2_session *, const nghttp2_frame *frame,
           void *user_data) -> int {
          auto *c = static_cast<H2ServerConnection *>(user_data);
          const auto it = c->streams.find(frame->hd.stream_id);
          if (it == c->streams.end()) {
            return 0;
          }
          std::shared_ptr<H2ServerStreamState> st = it->second;
          bool spawn_now = false;
          {
            std::lock_guard<std::mutex> lock(st->mu);
            if (frame->hd.type == NGHTTP2_HEADERS &&
                frame->headers.cat == NGHTTP2_HCAT_REQUEST) {
              st->headers_complete = true;
              if (!st->worker_spawned) {
                st->worker_spawned = true;
                spawn_now = true;
              }
            }
            if ((frame->hd.flags & NGHTTP2_FLAG_END_STREAM) != 0) {
              st->inbound_eof = true;
            }
          }
          st->cv.notify_all();
          if (spawn_now) {
            std::shared_ptr<H2ServerConnection> conn_sp = c->shared_from_this();
            c->engine->SpawnTrackedThread([conn_sp, st]() {
              conn_sp->engine->HandleH2StreamWorker(conn_sp, st);
            });
          }
          return 0;
        });

    ::nghttp2_session_callbacks_set_on_stream_close_callback(
        cbs,
        [](nghttp2_session *, int32_t stream_id, uint32_t error_code,
           void *user_data) -> int {
          auto *c = static_cast<H2ServerConnection *>(user_data);
          const auto it = c->streams.find(stream_id);
          if (it == c->streams.end()) {
            return 0;
          }
          std::shared_ptr<H2ServerStreamState> st = it->second;
          bool cancel_now = false;
          {
            std::lock_guard<std::mutex> lock(st->mu);
            st->closed_on_session = true;
            if (!st->outbound_eof || error_code != NGHTTP2_NO_ERROR) {
              st->peer_cancelled = true;
              cancel_now = true;
            }
          }
          if (cancel_now) {
            st->cancel_source.Cancel("Client cancelled HTTP/2 stream");
          }
          st->cv.notify_all();
          c->streams.erase(it);
          return 0;
        });

    nghttp2_session *session = nullptr;
    const int s_rc = ::nghttp2_session_server_new(&session, cbs, conn.get());
    ::nghttp2_session_callbacks_del(cbs);
    if (s_rc != 0 || session == nullptr) {
      return;
    }
    conn->session = session;
    struct SessionGuard {
      H2ServerConnection *c;
      ~SessionGuard() {
        for (auto &[id, st] : c->streams) {
          {
            std::lock_guard<std::mutex> lock(st->mu);
            st->closed_on_session = true;
            st->peer_cancelled = true;
          }
          st->cancel_source.Cancel("Connection closed");
          st->cv.notify_all();
        }
        c->streams.clear();
        ::nghttp2_session_del(c->session);
        c->session = nullptr;
      }
    } session_guard{conn.get()};

    nghttp2_settings_entry iv[2] = {
        {NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS,
         config.max_concurrent_streams},
        {NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, 4 * 1024 * 1024},
    };
    ::nghttp2_submit_settings(session, NGHTTP2_FLAG_NONE, iv, 2);

    std::string pending_write;
    size_t pending_write_offset = 0;
    bool goaway_sent = false;
    uint8_t read_buf[32768];

    const auto pump_nghttp2_send = [&]() -> bool {
      for (;;) {
        const uint8_t *data_ptr = nullptr;
        const Nghttp2Ssize n = Nghttp2MemSend(session, &data_ptr);
        if (n < 0) {
          return false;
        }
        if (n == 0) {
          break;
        }
        pending_write.append(reinterpret_cast<const char *>(data_ptr),
                             static_cast<size_t>(n));
      }
      return true;
    };

    if (!pump_nghttp2_send()) {
      return;
    }

    for (;;) {
      std::vector<int32_t> dirty;
      bool want_goaway = false;
      bool want_force_close = false;
      {
        std::lock_guard<std::mutex> lock(conn->cmd_mu);
        dirty.swap(conn->dirty_streams);
        want_goaway = conn->send_goaway;
        conn->send_goaway = false;
        want_force_close = conn->force_close;
      }
      if (want_force_close) {
        break;
      }
      if (want_goaway && !goaway_sent) {
        goaway_sent = true;
        const int32_t last_id =
            ::nghttp2_session_get_last_proc_stream_id(session);
        ::nghttp2_submit_goaway(session, NGHTTP2_FLAG_NONE, last_id,
                                NGHTTP2_NO_ERROR, nullptr, 0);
      }

      for (int32_t sid : dirty) {
        const auto it = conn->streams.find(sid);
        if (it == conn->streams.end()) {
          continue;
        }
        H2ServerStreamState &st = *it->second;
        bool need_submit = false;
        bool need_resume = false;
        int status_code = 200;
        Headers hdrs;
        {
          std::lock_guard<std::mutex> lock(st.mu);
          if (!st.response_submitted &&
              (!st.queued_response_headers.Empty() ||
               !st.outbound_chunks.empty() || st.outbound_eof)) {
            st.response_submitted = true;
            need_submit = true;
            status_code = st.response_status;
            hdrs = st.queued_response_headers;
          } else if (st.response_submitted && st.data_deferred &&
                     (!st.outbound_chunks.empty() || st.outbound_eof)) {
            st.data_deferred = false;
            need_resume = true;
          }
        }
        if (need_submit) {
          NvStorage nvs;
          nvs.Add(":status", absl::StrCat(status_code));
          for (const auto &[k, vals] : hdrs.map()) {
            if (IsForbiddenH2Header(k)) {
              continue;
            }
            for (const std::string &v : vals) {
              nvs.Add(k, v);
            }
          }
          Nghttp2DataProvider prd{};
          prd.source.ptr = &st;
          prd.read_callback = H2ServerDataReadCallback;
          Nghttp2SubmitResponse(session, sid, nvs.Build(), nvs.size(), &prd);
        } else if (need_resume) {
          ::nghttp2_session_resume_data(session, sid);
        }
      }

      if (!pump_nghttp2_send()) {
        break;
      }

      short sock_events = 0;
      // Flush pending writes first.
      bool io_failed = false;
      while (pending_write_offset < pending_write.size()) {
        short want_ev = POLLOUT;
        std::string err;
        const ssize_t written = conn->sock->TryWrite(
            pending_write.data() + pending_write_offset,
            pending_write.size() - pending_write_offset, &want_ev, &err);
        if (written > 0) {
          pending_write_offset += static_cast<size_t>(written);
          continue;
        }
        if (written == -1) {
          sock_events |= want_ev;
          break;
        }
        io_failed = true;
        break;
      }
      if (io_failed) {
        break;
      }
      if (pending_write_offset == pending_write.size()) {
        pending_write.clear();
        pending_write_offset = 0;
      }

      if (pending_write.empty() && goaway_sent && conn->streams.empty()) {
        break;
      }
      if (pending_write.empty() && ::nghttp2_session_want_read(session) == 0 &&
          ::nghttp2_session_want_write(session) == 0) {
        break;
      }

      if (::nghttp2_session_want_read(session) != 0) {
        for (;;) {
          short want_ev = POLLIN;
          std::string err;
          const ssize_t n =
              conn->sock->TryRead(read_buf, sizeof(read_buf), &want_ev, &err);
          if (n > 0) {
            const Nghttp2Ssize consumed =
                Nghttp2MemRecv(session, read_buf, static_cast<size_t>(n));
            if (consumed < 0) {
              io_failed = true;
              break;
            }
            continue;
          }
          if (n == 0) {
            io_failed = true;
            break;
          }
          if (n == -1) {
            sock_events |= want_ev;
            break;
          }
          io_failed = true;
          break;
        }
        if (io_failed) {
          break;
        }
        if (!pump_nghttp2_send()) {
          break;
        }
        if (!pending_write.empty()) {
          continue;
        }
      }

      {
        std::lock_guard<std::mutex> lock(conn->cmd_mu);
        if (!conn->dirty_streams.empty() || conn->send_goaway ||
            conn->force_close) {
          continue;
        }
      }

      struct pollfd pfds[2] = {};
      pfds[0].fd = conn->sock->fd();
      pfds[0].events = sock_events != 0 ? sock_events : POLLIN;
      pfds[1].fd = conn->wakeup.read_fd();
      pfds[1].events = POLLIN;

      const int prc = ::poll(pfds, 2, -1);
      if (prc < 0) {
        if (errno == EINTR) {
          continue;
        }
        break;
      }
      if ((pfds[1].revents & POLLIN) != 0) {
        conn->wakeup.Drain();
      }
    }
  }

  static void
  SubmitSimpleH2Response(const std::shared_ptr<H2ServerConnection> &conn,
                         const std::shared_ptr<H2ServerStreamState> &st,
                         int status, const Headers &headers,
                         absl::string_view body) {
    {
      std::lock_guard<std::mutex> lock(st->mu);
      if (st->closed_on_session) {
        return;
      }
      st->response_status = status;
      st->queued_response_headers = headers;
      if (!body.empty()) {
        st->outbound_chunks.emplace_back(body.data(), body.size());
      }
      st->outbound_eof = true;
    }
    conn->NotifyStreamDirty(st->stream_id);
  }

  void HandleH2StreamWorker(const std::shared_ptr<H2ServerConnection> &conn,
                            const std::shared_ptr<H2ServerStreamState> &st) {
    const std::string &raw_path = st->raw_path.empty() ? "/" : st->raw_path;
    const size_t q_idx = raw_path.find('?');
    const absl::string_view pathname =
        (q_idx == std::string::npos)
            ? absl::string_view(raw_path)
            : absl::string_view(raw_path).substr(0, q_idx);
    const absl::string_view raw_query =
        (q_idx == std::string::npos)
            ? absl::string_view()
            : absl::string_view(raw_path).substr(q_idx + 1);
    const absl::string_view origin = st->request_headers.GetFirst("origin");

    // 1. CORS OPTIONS preflight
    if (st->http_method == "OPTIONS" && config.cors.enabled) {
      Headers hdrs = BuildCorsResponseHeaders(config.cors, origin,
                                              /*is_preflight=*/true);
      SubmitSimpleH2Response(conn, st, 204, hdrs, "");
      return;
    }

    Headers cors_hdrs =
        BuildCorsResponseHeaders(config.cors, origin, /*is_preflight=*/false);

    // 2. GET /healthz
    if (st->http_method == "GET" && config.enable_health_service &&
        IsHealthHttpPath(pathname)) {
      const std::string svc = ParseQueryParam(raw_query, "service");
      const auto status = health.GetStatus(svc);
      const int code = !status.has_value()
                           ? 404
                           : (*status == ServingStatus::kServing ? 200 : 503);
      const absl::string_view body = status.has_value()
                                         ? ServingStatusToString(*status)
                                         : "SERVICE_UNKNOWN";
      cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
      SubmitSimpleH2Response(conn, st, code, cors_hdrs, body);
      return;
    }

    // 3. Framed SkirRPC stream (`POST` + `content-type: application/skir`)
    if (st->http_method == "POST" &&
        IsFramedContentType(st->request_headers.GetFirst("content-type"))) {
      ExecuteFramedStream(
          pathname, st->request_headers,
          st->authority.empty()
              ? std::string(st->request_headers.GetFirst("host"))
              : st->authority,
          conn->peer, conn->tls_peer_subject, PayloadFormat::kBinary,
          st->cancel_source,
          // read_raw_chunk_fn:
          [st]() -> RpcResult<absl::optional<std::string>> {
            std::unique_lock<std::mutex> lock(st->mu);
            st->cv.wait(lock, [&]() {
              return !st->inbound_raw_chunks.empty() || st->inbound_eof ||
                     st->peer_cancelled || st->cancel_source.IsCancelled();
            });
            if (!st->inbound_raw_chunks.empty()) {
              std::string chunk = std::move(st->inbound_raw_chunks.front());
              st->inbound_raw_chunks.pop_front();
              return absl::optional<std::string>(std::move(chunk));
            }
            if (st->peer_cancelled || st->cancel_source.IsCancelled()) {
              return RpcError(RpcErrorCode::kCancelled,
                              "Client cancelled stream");
            }
            return absl::optional<std::string>(absl::nullopt);
          },
          // send_headers_fn:
          [conn, st](const Headers &resp_hdrs) {
            {
              std::lock_guard<std::mutex> lock(st->mu);
              if (st->closed_on_session) {
                return;
              }
              st->response_status = 200;
              st->queued_response_headers = resp_hdrs;
            }
            conn->NotifyStreamDirty(st->stream_id);
          },
          // write_frame_fn:
          [conn, st](absl::string_view frame_bytes,
                     bool is_final) -> RpcResult<void> {
            {
              std::lock_guard<std::mutex> lock(st->mu);
              if (st->closed_on_session || st->peer_cancelled) {
                return RpcError(RpcErrorCode::kCancelled, "Stream closed");
              }
              if (!frame_bytes.empty()) {
                st->outbound_chunks.emplace_back(frame_bytes.data(),
                                                 frame_bytes.size());
              }
              if (is_final) {
                st->outbound_eof = true;
              }
            }
            conn->NotifyStreamDirty(st->stream_id);
            return RpcResult<void>::Ok();
          });
      return;
    }

    // 4. Simple Unary Protocol over HTTP/2 on `base_path`
    if (MatchesBasePath(pathname)) {
      std::string req_body;
      if (st->http_method == "GET") {
        auto dec = skir::service::DecodeUrlQueryString(raw_query);
        if (!dec.ok()) {
          cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
          SubmitSimpleH2Response(conn, st, 400, cors_hdrs,
                                 "bad request: invalid query encoding");
          return;
        }
        req_body = std::move(*dec);
      } else if (st->http_method == "POST") {
        if (st->request_headers.Has("content-length")) {
          uint64_t cl = 0;
          if (absl::SimpleAtoi(st->request_headers.GetFirst("content-length"),
                               &cl) &&
              cl > config.max_receive_message_bytes) {
            cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
            SubmitSimpleH2Response(conn, st, 413, cors_hdrs,
                                   "Payload Too Large");
            return;
          }
        }
        for (;;) {
          std::unique_lock<std::mutex> lock(st->mu);
          st->cv.wait(lock, [&]() {
            return !st->inbound_raw_chunks.empty() || st->inbound_eof ||
                   st->peer_cancelled;
          });
          while (!st->inbound_raw_chunks.empty()) {
            const std::string &c = st->inbound_raw_chunks.front();
            if (req_body.size() + c.size() > config.max_receive_message_bytes) {
              cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
              SubmitSimpleH2Response(conn, st, 413, cors_hdrs,
                                     "Payload Too Large");
              return;
            }
            req_body.append(c);
            st->inbound_raw_chunks.pop_front();
          }
          if (st->peer_cancelled) {
            return;
          }
          if (st->inbound_eof) {
            break;
          }
        }
      } else {
        cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
        SubmitSimpleH2Response(conn, st, 405, cors_hdrs, "Method Not Allowed");
        return;
      }

      skir::service::RawResponse raw_resp =
          ExecuteSimpleUnaryRequest(req_body, st->request_headers, conn->peer,
                                    st->authority, conn->tls_peer_subject);
      Headers out_hdrs = cors_hdrs.OverriddenWith(raw_resp.headers);
      out_hdrs.Set("content-type", raw_resp.content_type);
      SubmitSimpleH2Response(conn, st, raw_resp.status_code, out_hdrs,
                             raw_resp.data);
      return;
    }

    cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
    SubmitSimpleH2Response(conn, st, 404, cors_hdrs, "Not Found");
  }

  // ===========================================================================
  // Unified Framed Call Engine (Shared by HTTP/2 & HTTP/1.1 Chunked)
  // ===========================================================================

  void ExecuteFramedStream(
      absl::string_view pathname, const Headers &request_headers,
      const std::string &authority, const std::string &peer,
      const std::string &tls_peer_subject, PayloadFormat outbound_format,
      const CancellationSource &cancel_source,
      const std::function<RpcResult<absl::optional<std::string>>()> &read_chunk,
      const std::function<void(const Headers &)> &send_initial_headers,
      const std::function<RpcResult<void>(absl::string_view, bool)>
          &write_frame) {
    const Headers cors_hdrs = BuildCorsResponseHeaders(
        config.cors, request_headers.GetFirst("origin"),
        /*is_preflight=*/false);

    const auto send_early_error = [&](const RpcError &err) {
      Headers hdrs = cors_hdrs;
      hdrs.Set("content-type", kContentTypeSkir);
      hdrs.Set("skir-accept-encoding", compression.AcceptEncodingHeaderValue());
      send_initial_headers(hdrs);

      EndStreamEnvelope eos;
      eos.error_code = err.code();
      eos.message = err.message();
      eos.details = err.details();
      eos.trailers = err.headers();
      RpcResult<std::string> frame = EncodeEndStreamFrame(
          eos, IdentityCompressionCodec().get(), config.min_compression_bytes,
          config.max_send_message_bytes);
      if (frame.ok()) {
        (void)write_frame(frame.value(), /*is_final=*/true);
      } else {
        (void)write_frame("", /*is_final=*/true);
      }
    };

    if (IsShuttingDown()) {
      send_early_error(
          RpcError(RpcErrorCode::kUnavailable, "Server is shutting down"));
      return;
    }

    OnCallStart();
    struct CallEndGuard {
      Impl *self;
      ~CallEndGuard() { self->OnCallEnd(); }
    } call_guard{this};

    // 1. Parse path & look up method.
    RpcResult<ParsedSubpath> subpath = ParseFramedSubpath(pathname);
    if (!subpath.ok()) {
      send_early_error(subpath.error());
      return;
    }
    RpcResult<const RegisteredMethodEntry *> resolved =
        ResolveMethod(subpath->method_number, subpath->method_name);
    if (!resolved.ok()) {
      send_early_error(resolved.error());
      return;
    }
    const RegisteredMethodEntry &entry = *resolved.value();

    // 2. Negotiate inbound & outbound compression codecs.
    const absl::string_view req_enc = request_headers.GetFirst("skir-encoding");
    const auto inbound_codec = compression.Get(req_enc);
    if (!inbound_codec) {
      send_early_error(
          RpcError(RpcErrorCode::kUnimplemented,
                   absl::StrCat("Unsupported request compression encoding '",
                                req_enc, "'")));
      return;
    }

    const auto outbound_codec =
        compression.Negotiate(request_headers.GetFirst("skir-accept-encoding"),
                              config.response_compression);

    // 3. Deadline setup.
    absl::optional<absl::Time> deadline;
    std::shared_ptr<DeadlineScheduler::Handle> dl_handle;
    if (request_headers.Has("skir-timeout") ||
        request_headers.Has("grpc-timeout")) {
      const absl::string_view raw_to =
          request_headers.Has("skir-timeout")
              ? request_headers.GetFirst("skir-timeout")
              : request_headers.GetFirst("grpc-timeout");
      if (auto dur = ParseTimeoutHeader(raw_to)) {
        deadline = absl::Now() + *dur;
        dl_handle = deadlines.Schedule(*deadline, [cancel_source]() {
          cancel_source.Cancel("Deadline exceeded");
        });
      }
    }
    struct DlCancelGuard {
      std::shared_ptr<DeadlineScheduler::Handle> h;
      ~DlCancelGuard() {
        if (h) {
          h->active.store(false);
        }
      }
    } dl_guard{dl_handle};

    // 4. Construct context & flush helper.
    RawServerCallContext ctx;
    ctx.method = entry.metadata;
    ctx.request_headers = request_headers;
    ctx.deadline = deadline;
    ctx.cancel_token = cancel_source.token();
    ctx.peer = peer;
    ctx.authority = authority;
    ctx.protocol = "framed";
    ctx.tls_peer_subject = tls_peer_subject;
    ctx.outbound_format = outbound_format;

    std::mutex out_mu;
    bool initial_headers_sent = false;
    const auto flush_initial_headers = [&]() {
      std::lock_guard<std::mutex> lock(out_mu);
      if (initial_headers_sent) {
        return;
      }
      initial_headers_sent = true;
      Headers out_hdrs = cors_hdrs.OverriddenWith(ctx.response_headers);
      out_hdrs.Set("content-type", kContentTypeSkir);
      out_hdrs.Set("skir-accept-encoding",
                   compression.AcceptEncodingHeaderValue());
      if (outbound_codec && outbound_codec->name() != "identity") {
        out_hdrs.Set("skir-encoding", outbound_codec->name());
      }
      send_initial_headers(out_hdrs);
    };
    ctx.flush_headers_fn = flush_initial_headers;

    const auto write_terminal_eos =
        [&](absl::optional<RpcErrorCode> code, absl::string_view msg,
            const std::vector<PackedErrorDetail> &details,
            const Headers &trailers) {
          flush_initial_headers();
          EndStreamEnvelope eos;
          eos.error_code = code;
          eos.message = std::string(msg);
          eos.details = details;
          eos.trailers = trailers;
          RpcResult<std::string> end_frame = EncodeEndStreamFrame(
              eos, outbound_codec.get(), config.min_compression_bytes,
              config.max_send_message_bytes);
          std::lock_guard<std::mutex> lock(out_mu);
          if (end_frame.ok()) {
            (void)write_frame(end_frame.value(), /*is_final=*/true);
          } else {
            (void)write_frame("", /*is_final=*/true);
          }
        };

    // 5. Run auth_extractor (while `read_chunk` continues buffering inbound
    // chunks safely!).
    if (config.auth_extractor) {
      RpcResult<std::shared_ptr<void>> auth_res =
          config.auth_extractor(ctx.request_headers, ctx);
      if (!auth_res.ok()) {
        const RpcError norm = NormalizeError(
            auth_res.error(), ctx, dl_handle && dl_handle->timed_out.load());
        Headers trls = ctx.response_trailers.MergedWith(norm.headers());
        trls.Delete("x-skir-internal-unknown-error");
        write_terminal_eos(norm.code(), norm.message(), norm.details(), trls);
        return;
      }
      ctx.auth_holder = std::move(auth_res).value();
    }

    // 6. Wire FrameDecoder reader & frame writer.
    class FramedServerReader final : public RawStreamReader {
    public:
      FramedServerReader(
          std::function<RpcResult<absl::optional<std::string>>()> read_fn,
          size_t max_recv, std::shared_ptr<const CompressionCodec> codec)
          : read_fn_(std::move(read_fn)), decoder_(max_recv, std::move(codec)) {
      }

      RpcResult<absl::optional<std::string>> NextRawPayload() override {
        for (;;) {
          if (!ready_.empty()) {
            std::string next = std::move(ready_.front());
            ready_.pop_front();
            return absl::optional<std::string>(std::move(next));
          }
          if (eof_) {
            return absl::optional<std::string>(absl::nullopt);
          }
          RpcResult<absl::optional<std::string>> chunk = read_fn_();
          if (!chunk.ok()) {
            return std::move(chunk).error();
          }
          if (!chunk.value().has_value()) {
            eof_ = true;
            RpcResult<void> fin = decoder_.Finish();
            if (!fin.ok()) {
              return std::move(fin).error();
            }
            continue;
          }
          RpcResult<std::vector<DecodedFrame>> frames = decoder_.Push(**chunk);
          if (!frames.ok()) {
            return std::move(frames).error();
          }
          for (DecodedFrame &f : frames.value()) {
            if (!f.is_end_stream) {
              ready_.push_back(std::move(f.payload));
            }
          }
        }
      }

    private:
      std::function<RpcResult<absl::optional<std::string>>()> read_fn_;
      FrameDecoder decoder_;
      std::deque<std::string> ready_;
      bool eof_ = false;
    };

    class FramedServerWriter final : public RawStreamWriter {
    public:
      FramedServerWriter(
          Impl *engine, const CancellationToken &cancel_token,
          const std::shared_ptr<const CompressionCodec> &codec,
          std::function<void()> flush_fn, std::mutex *out_mu,
          std::function<RpcResult<void>(absl::string_view, bool)> write_fn)
          : engine_(engine), cancel_token_(cancel_token), codec_(codec),
            flush_fn_(std::move(flush_fn)), out_mu_(out_mu),
            write_fn_(std::move(write_fn)) {}

      RpcResult<void> WriteRawPayload(absl::string_view payload) override {
        if (cancel_token_.IsCancelled()) {
          return RpcError(RpcErrorCode::kCancelled,
                          cancel_token_.reason().empty()
                              ? "Call cancelled"
                              : cancel_token_.reason());
        }
        RpcResult<std::string> frame = EncodeEnvelopeFrame(
            payload, codec_.get(), engine_->config.min_compression_bytes,
            engine_->config.max_send_message_bytes);
        if (!frame.ok()) {
          return std::move(frame).error();
        }
        flush_fn_();
        std::lock_guard<std::mutex> lock(*out_mu_);
        return write_fn_(frame.value(), /*is_final=*/false);
      }

      void FlushHeaders() override { flush_fn_(); }
      void Close() override { closed_ = true; }
      bool IsCancelled() const override { return cancel_token_.IsCancelled(); }

    private:
      Impl *engine_;
      CancellationToken cancel_token_;
      std::shared_ptr<const CompressionCodec> codec_;
      std::function<void()> flush_fn_;
      std::mutex *out_mu_;
      std::function<RpcResult<void>(absl::string_view, bool)> write_fn_;
      bool closed_ = false;
    };

    FramedServerReader reader(read_chunk, config.max_receive_message_bytes,
                              inbound_codec);
    FramedServerWriter writer(this, ctx.cancel_token, outbound_codec,
                              flush_initial_headers, &out_mu, write_frame);

    RawHandlerFn pipeline = BuildInterceptorPipeline(entry);
    RpcResult<void> res = pipeline(ctx, reader, writer);

    const bool timed_out = dl_handle && dl_handle->timed_out.load();
    if (res.ok() && timed_out) {
      res = RpcError(RpcErrorCode::kDeadlineExceeded, "Deadline exceeded");
    } else if (res.ok() && ctx.cancel_token.IsCancelled()) {
      res = RpcError(RpcErrorCode::kCancelled, "Call cancelled");
    }

    if (res.ok()) {
      write_terminal_eos(absl::nullopt, "", {}, ctx.response_trailers);
    } else {
      const RpcError norm = NormalizeError(res.error(), ctx, timed_out);
      Headers trls = ctx.response_trailers.MergedWith(norm.headers());
      trls.Delete("x-skir-internal-unknown-error");
      write_terminal_eos(norm.code(), norm.message(), norm.details(), trls);
    }
  }

  // ===========================================================================
  // HTTP/1.1 Connection Loop (Simple Unary + Chunked `application/skir`)
  // ===========================================================================

  void RunHttp1Connection(std::unique_ptr<TransportSocket> sock,
                          const std::string &peer_str) {
    {
      std::lock_guard<std::mutex> lock(state_mu);
      if (shutting_down) {
        return;
      }
      active_h1_socks.insert(sock.get());
    }
    struct H1Guard {
      Impl *self;
      TransportSocket *s;
      ~H1Guard() {
        std::lock_guard<std::mutex> lock(self->state_mu);
        self->active_h1_socks.erase(s);
      }
    } h1_guard{this, sock.get()};

    std::string buf;
    const auto read_more = [&](absl::optional<absl::Time> deadline =
                                   absl::nullopt) -> RpcResult<bool> {
      char tmp[8192];
      RpcResult<size_t> n = sock->ReadSome(tmp, sizeof(tmp), deadline);
      if (!n.ok()) {
        return n.error();
      }
      if (n.value() == 0) {
        return false;
      }
      buf.append(tmp, n.value());
      return true;
    };

    while (!IsShuttingDown()) {
      size_t hdr_end = std::string::npos;
      absl::optional<absl::Time> header_deadline;
      if (!buf.empty()) {
        header_deadline = absl::Now() + absl::Seconds(30);
      }
      while ((hdr_end = buf.find("\r\n\r\n")) == std::string::npos) {
        const absl::Time deadline = header_deadline.has_value()
                                        ? *header_deadline
                                        : (absl::Now() + absl::Seconds(60));
        RpcResult<bool> more = read_more(deadline);
        if (!more.ok() || !more.value()) {
          return;
        }
        if (!header_deadline.has_value()) {
          header_deadline = absl::Now() + absl::Seconds(30);
        }
        if (buf.size() > 256 * 1024) {
          return;
        }
      }

      const absl::string_view hdr_block(buf.data(), hdr_end);
      const std::vector<absl::string_view> lines =
          absl::StrSplit(hdr_block, "\r\n");
      if (lines.empty()) {
        return;
      }
      const std::vector<absl::string_view> req_line =
          absl::StrSplit(lines[0], ' ');
      if (req_line.size() < 2) {
        return;
      }
      const std::string http_method = absl::AsciiStrToUpper(req_line[0]);
      const std::string raw_target(req_line[1]);
      const std::string http_ver =
          req_line.size() >= 3 ? std::string(req_line[2]) : "HTTP/1.1";

      Headers req_headers;
      for (size_t i = 1; i < lines.size(); ++i) {
        const size_t colon = lines[i].find(':');
        if (colon != absl::string_view::npos) {
          req_headers.Insert(
              lines[i].substr(0, colon),
              absl::StripAsciiWhitespace(lines[i].substr(colon + 1)));
        }
      }
      buf.erase(0, hdr_end + 4);

      const size_t q_idx = raw_target.find('?');
      const absl::string_view pathname =
          (q_idx == std::string::npos)
              ? absl::string_view(raw_target)
              : absl::string_view(raw_target).substr(0, q_idx);
      const absl::string_view raw_query =
          (q_idx == std::string::npos)
              ? absl::string_view()
              : absl::string_view(raw_target).substr(q_idx + 1);

      const std::string conn_hdr =
          absl::AsciiStrToLower(req_headers.GetFirst("connection"));
      const bool keep_alive = (http_ver == "HTTP/1.1")
                                  ? (conn_hdr != "close")
                                  : (conn_hdr == "keep-alive");
      const absl::string_view origin = req_headers.GetFirst("origin");

      const auto send_h1_plain = [&](int code, absl::string_view status_text,
                                     const Headers &hdrs,
                                     absl::string_view body) -> bool {
        std::string wire =
            absl::StrCat("HTTP/1.1 ", code, " ", status_text, "\r\n");
        for (const auto &[k, vals] : hdrs.map()) {
          if (k == "content-length" || k == "transfer-encoding") {
            continue;
          }
          for (const std::string &v : vals) {
            absl::StrAppend(&wire, k, ": ", v, "\r\n");
          }
        }
        if (!hdrs.Has("connection")) {
          absl::StrAppend(&wire,
                          "Connection: ", keep_alive ? "keep-alive" : "close",
                          "\r\n");
        }
        absl::StrAppend(&wire, "Content-Length: ", body.size(), "\r\n\r\n",
                        body);
        return sock->WriteAll(wire).ok();
      };

      // Helper to read HTTP/1.1 request body chunks incrementally.
      const std::string te = absl::AsciiStrToLower(
          req_headers.GetJoined("transfer-encoding").value_or(""));
      const bool req_chunked = absl::StrContains(te, "chunked");
      uint64_t remaining_content_len = 0;
      if (!req_chunked && req_headers.Has("content-length")) {
        (void)absl::SimpleAtoi(req_headers.GetFirst("content-length"),
                               &remaining_content_len);
      }
      bool body_eof = !req_chunked && (remaining_content_len == 0);

      uint64_t remaining_body_limit = std::numeric_limits<uint64_t>::max();
      const auto next_h1_body_chunk =
          [&]() -> RpcResult<absl::optional<std::string>> {
        if (body_eof) {
          return absl::optional<std::string>(absl::nullopt);
        }
        if (req_chunked) {
          size_t line_end = std::string::npos;
          while ((line_end = buf.find("\r\n")) == std::string::npos) {
            if (buf.size() > 8192) {
              return RpcError(RpcErrorCode::kInvalidArgument,
                              "HTTP/1.1 chunk header line too long");
            }
            RpcResult<bool> more = read_more();
            if (!more.ok()) {
              return more.error();
            }
            if (!more.value()) {
              return RpcError(RpcErrorCode::kDataLoss,
                              "Truncated HTTP/1.1 chunk header");
            }
          }
          absl::string_view sz_line(buf.data(), line_end);
          const size_t semi = sz_line.find(';');
          if (semi != absl::string_view::npos) {
            sz_line = sz_line.substr(0, semi);
          }
          sz_line = absl::StripAsciiWhitespace(sz_line);
          uint64_t chunk_sz = 0;
          if (sz_line.empty() || !absl::SimpleHexAtoi(sz_line, &chunk_sz)) {
            return RpcError(RpcErrorCode::kInvalidArgument,
                            "Invalid HTTP/1.1 chunk size");
          }
          buf.erase(0, line_end + 2);
          if (chunk_sz == 0) {
            // Consume trailers ending with `\r\n`
            for (;;) {
              size_t trl_end = std::string::npos;
              while ((trl_end = buf.find("\r\n")) == std::string::npos) {
                if (buf.size() > 8192) {
                  return RpcError(RpcErrorCode::kInvalidArgument,
                                  "HTTP/1.1 chunk trailer line too long");
                }
                RpcResult<bool> more = read_more();
                if (!more.ok() || !more.value()) {
                  body_eof = true;
                  return absl::optional<std::string>(absl::nullopt);
                }
              }
              if (trl_end == 0) {
                buf.erase(0, 2);
                break;
              }
              buf.erase(0, trl_end + 2);
            }
            body_eof = true;
            return absl::optional<std::string>(absl::nullopt);
          }
          if (chunk_sz > remaining_body_limit) {
            return RpcError(RpcErrorCode::kResourceExhausted,
                            "Payload Too Large");
          }
          while (buf.size() < chunk_sz + 2) {
            RpcResult<bool> more = read_more();
            if (!more.ok()) {
              return more.error();
            }
            if (!more.value()) {
              return RpcError(RpcErrorCode::kDataLoss,
                              "Truncated HTTP/1.1 chunk payload");
            }
          }
          std::string chunk(buf.data(), static_cast<size_t>(chunk_sz));
          buf.erase(0, static_cast<size_t>(chunk_sz) + 2);
          if (remaining_body_limit != std::numeric_limits<uint64_t>::max()) {
            remaining_body_limit -= chunk_sz;
          }
          return absl::optional<std::string>(std::move(chunk));
        }

        // Content-Length body
        if (buf.empty()) {
          RpcResult<bool> more = read_more();
          if (!more.ok()) {
            return more.error();
          }
          if (!more.value()) {
            return RpcError(RpcErrorCode::kDataLoss,
                            "Truncated HTTP/1.1 request body");
          }
        }
        const size_t take = std::min<size_t>(
            buf.size(), static_cast<size_t>(remaining_content_len));
        std::string chunk(buf.data(), take);
        buf.erase(0, take);
        remaining_content_len -= take;
        if (remaining_content_len == 0) {
          body_eof = true;
        }
        return absl::optional<std::string>(std::move(chunk));
      };

      // 1. CORS OPTIONS preflight
      if (http_method == "OPTIONS" && config.cors.enabled) {
        while (!body_eof) {
          if (!next_h1_body_chunk().ok()) {
            return;
          }
        }
        Headers hdrs = BuildCorsResponseHeaders(config.cors, origin,
                                                /*is_preflight=*/true);
        if (!send_h1_plain(204, "No Content", hdrs, "") || !keep_alive) {
          return;
        }
        continue;
      }

      Headers cors_hdrs =
          BuildCorsResponseHeaders(config.cors, origin, /*is_preflight=*/false);

      // 2. GET /healthz
      if (http_method == "GET" && config.enable_health_service &&
          IsHealthHttpPath(pathname)) {
        const std::string svc = ParseQueryParam(raw_query, "service");
        const auto status = health.GetStatus(svc);
        const int code = !status.has_value()
                             ? 404
                             : (*status == ServingStatus::kServing ? 200 : 503);
        const absl::string_view body = status.has_value()
                                           ? ServingStatusToString(*status)
                                           : "SERVICE_UNKNOWN";
        cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
        if (!send_h1_plain(code, code == 200 ? "OK" : "Health", cors_hdrs,
                           body) ||
            !keep_alive) {
          return;
        }
        continue;
      }

      // 3. Framed `application/skir` over HTTP/1.1 chunked response
      if (http_method == "POST" &&
          IsFramedContentType(req_headers.GetFirst("content-type"))) {
        CancellationSource cancel_src;
        bool write_ok = true;
        ExecuteFramedStream(
            pathname, req_headers, std::string(req_headers.GetFirst("host")),
            peer_str, sock->peer_subject(), PayloadFormat::kBinary, cancel_src,
            next_h1_body_chunk,
            // send_initial_headers:
            [&](const Headers &resp_hdrs) {
              std::string head = "HTTP/1.1 200 OK\r\n"
                                 "Transfer-Encoding: chunked\r\n"
                                 "Cache-Control: no-store\r\n"
                                 "X-Content-Type-Options: nosniff\r\n";
              absl::StrAppend(&head, "Connection: ",
                              keep_alive ? "keep-alive" : "close", "\r\n");
              for (const auto &[k, vals] : resp_hdrs.map()) {
                if (k == "transfer-encoding" || k == "content-length" ||
                    k == "connection") {
                  continue;
                }
                for (const std::string &v : vals) {
                  absl::StrAppend(&head, k, ": ", v, "\r\n");
                }
              }
              head += "\r\n";
              if (!sock->WriteAll(head).ok()) {
                write_ok = false;
                cancel_src.Cancel("Client disconnected");
              }
            },
            // write_frame:
            [&](absl::string_view frame_bytes,
                bool is_final) -> RpcResult<void> {
              std::string chunk_wire;
              if (!frame_bytes.empty()) {
                absl::StrAppend(&chunk_wire, absl::Hex(frame_bytes.size()),
                                "\r\n", frame_bytes, "\r\n");
              }
              if (is_final) {
                chunk_wire += "0\r\n\r\n";
              }
              if (!chunk_wire.empty()) {
                RpcResult<void> w = sock->WriteAll(chunk_wire);
                if (!w.ok()) {
                  write_ok = false;
                  cancel_src.Cancel("Client disconnected");
                  return w;
                }
              }
              return RpcResult<void>::Ok();
            });
        while (!body_eof && write_ok) {
          if (!next_h1_body_chunk().ok()) {
            write_ok = false;
            break;
          }
        }
        if (!write_ok || !keep_alive) {
          return;
        }
        continue;
      }

      // 4. Simple HTTP/1.1 Unary Protocol on `base_path`
      if (!MatchesBasePath(pathname)) {
        while (!body_eof) {
          if (!next_h1_body_chunk().ok()) {
            return;
          }
        }
        cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
        if (!send_h1_plain(404, "Not Found", cors_hdrs, "Not Found") ||
            !keep_alive) {
          return;
        }
        continue;
      }

      std::string full_body;
      if (http_method == "GET") {
        auto dec = skir::service::DecodeUrlQueryString(raw_query);
        if (!dec.ok()) {
          cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
          if (!send_h1_plain(400, "Bad Request", cors_hdrs,
                             "bad request: invalid query encoding") ||
              !keep_alive) {
            return;
          }
          continue;
        }
        full_body = std::move(*dec);
      } else if (http_method == "POST") {
        // Reject oversized Content-Length upfront without buffering the body.
        if (!req_chunked &&
            remaining_content_len > config.max_receive_message_bytes) {
          cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
          (void)send_h1_plain(413, "Payload Too Large", cors_hdrs,
                              "Payload Too Large");
          return;
        }
        remaining_body_limit = config.max_receive_message_bytes;
        bool too_large = false;
        while (!body_eof) {
          RpcResult<absl::optional<std::string>> c = next_h1_body_chunk();
          if (!c.ok()) {
            if (c.error().code() == RpcErrorCode::kResourceExhausted) {
              too_large = true;
              break;
            }
            cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
            (void)send_h1_plain(400, "Bad Request", cors_hdrs,
                                "bad request: failed to read request body");
            return;
          }
          if (!c.value().has_value()) {
            break;
          }
          if (full_body.size() + (*c)->size() >
              config.max_receive_message_bytes) {
            too_large = true;
            break;
          }
          full_body.append(**c);
        }
        if (too_large) {
          cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
          (void)send_h1_plain(413, "Payload Too Large", cors_hdrs,
                              "Payload Too Large");
          return;
        }
      } else {
        cors_hdrs.Set("content-type", "text/plain; charset=utf-8");
        if (!send_h1_plain(405, "Method Not Allowed", cors_hdrs,
                           "Method Not Allowed") ||
            !keep_alive) {
          return;
        }
        continue;
      }

      skir::service::RawResponse raw_resp = ExecuteSimpleUnaryRequest(
          full_body, req_headers, peer_str, req_headers.GetFirst("host"),
          sock->peer_subject());
      Headers out_hdrs = cors_hdrs.OverriddenWith(raw_resp.headers);
      out_hdrs.Set("content-type", raw_resp.content_type);
      if (!send_h1_plain(raw_resp.status_code, "OK", out_hdrs, raw_resp.data) ||
          !keep_alive) {
        return;
      }
    }
  }
};

// =============================================================================
// RpcServerEngine Public Forwarding Methods
// =============================================================================

RpcServerEngine::RpcServerEngine(RawServerConfig config)
    : impl_(std::make_unique<Impl>(std::move(config))) {}

RpcServerEngine::~RpcServerEngine() = default;

void RpcServerEngine::RegisterMethod(MethodMetadata metadata,
                                     skir_internal::MethodDescriptor descriptor,
                                     bool is_builtin, RawHandlerFn handler) {
  impl_->RegisterMethod(std::move(metadata), std::move(descriptor), is_builtin,
                        std::move(handler));
}

void RpcServerEngine::AddInterceptor(RawServerInterceptorFn interceptor) {
  impl_->interceptors.push_back(std::move(interceptor));
}

void RpcServerEngine::SetHealthStatus(absl::string_view service,
                                      ServingStatus status) {
  impl_->health.SetStatus(service, status);
}

absl::Status RpcServerEngine::Start(absl::optional<std::string> host_override,
                                    absl::optional<int> port_override) {
  return impl_->Start(std::move(host_override), port_override);
}

void RpcServerEngine::Shutdown(absl::Duration grace_period) {
  impl_->Shutdown(grace_period);
}

int RpcServerEngine::port() const {
  std::lock_guard<std::mutex> lock(impl_->state_mu);
  return impl_->bound_addr.port;
}

std::string RpcServerEngine::url() const {
  std::lock_guard<std::mutex> lock(impl_->state_mu);
  return impl_->bound_addr.url;
}

BoundServerAddress RpcServerEngine::address() const {
  std::lock_guard<std::mutex> lock(impl_->state_mu);
  return impl_->bound_addr;
}

} // namespace internal
} // namespace rpc
} // namespace skir
