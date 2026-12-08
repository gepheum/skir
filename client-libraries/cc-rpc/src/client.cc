#include "internal_common.h"
#include "nghttp2_compat.h"

#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/types.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <queue>
#include <random>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "absl/container/flat_hash_map.h"
#include "absl/container/flat_hash_set.h"
#include "absl/strings/ascii.h"
#include "absl/strings/numbers.h"
#include "absl/strings/str_cat.h"

namespace skir {
namespace rpc {

namespace {

using internal::CompressionRegistry;
using internal::DecodeStatusMessage;
using internal::Nghttp2DataProvider;
using internal::Nghttp2MemRecv;
using internal::Nghttp2MemSend;
using internal::Nghttp2Ssize;
using internal::Nghttp2SubmitRequest;
using internal::NvStorage;
using internal::ParsedEndpoint;
using internal::ParseEndpointUrl;
using internal::RawClientStreamHandle;
using internal::TlsClientContext;
using internal::TransportSocket;
using internal::WakeupPipe;

bool IsForbiddenClientH2Header(absl::string_view lower_key) {
  return lower_key.empty() || lower_key[0] == ':' || lower_key == "host" ||
         lower_key == "connection" || lower_key == "keep-alive" ||
         lower_key == "proxy-connection" || lower_key == "transfer-encoding" ||
         lower_key == "upgrade" || lower_key == "content-length" ||
         lower_key == "content-type" || lower_key == "te" ||
         lower_key == "skir-encoding" || lower_key == "skir-accept-encoding";
}

// Single-thread min-heap deadline scheduler shared across client streams.
class ClientDeadlineScheduler {
public:
  struct Handle {
    std::atomic<bool> active{true};
    std::atomic<bool> timed_out{false};
    std::function<void()> callback;
  };

  ClientDeadlineScheduler() : thread_([this]() { Run(); }) {}
  ~ClientDeadlineScheduler() { Stop(); }

  std::shared_ptr<Handle> Schedule(absl::Time deadline,
                                   std::function<void()> cb) {
    auto h = std::make_shared<Handle>();
    h->callback = std::move(cb);
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (stopped_) {
        return h;
      }
      heap_.push(Entry{deadline, h});
      cv_.notify_one();
    }
    return h;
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
    bool operator>(const Entry &o) const { return deadline > o.deadline; }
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
        auto h = heap_.top().handle;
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

// Interruptible sleep respecting cancellation token and optional deadline.
RpcResult<void> SleepInterruptible(absl::Duration duration,
                                   const CancellationToken &cancel_token,
                                   absl::optional<absl::Time> deadline) {
  if (cancel_token.IsCancelled()) {
    return RpcError(RpcErrorCode::kCancelled, "Call cancelled");
  }
  absl::Time wake_at = absl::Now() + duration;
  if (deadline.has_value() && *deadline < wake_at) {
    wake_at = *deadline;
  }
  std::mutex mu;
  std::condition_variable cv;
  bool woken = false;
  CancellationToken::Registration reg(cancel_token, [&]() {
    {
      std::lock_guard<std::mutex> lock(mu);
      woken = true;
    }
    cv.notify_all();
  });

  std::unique_lock<std::mutex> lock(mu);
  while (!woken && !cancel_token.IsCancelled()) {
    const absl::Time now = absl::Now();
    if (now >= wake_at) {
      break;
    }
    const int64_t wait_us =
        std::max<int64_t>(100, absl::ToInt64Microseconds(wake_at - now));
    cv.wait_for(lock, std::chrono::microseconds(wait_us));
  }

  if (cancel_token.IsCancelled()) {
    return RpcError(RpcErrorCode::kCancelled, "Call cancelled");
  }
  if (deadline.has_value() && absl::Now() >= *deadline) {
    return RpcError(RpcErrorCode::kDeadlineExceeded, "Deadline exceeded");
  }
  return RpcResult<void>::Ok();
}

RpcResult<std::vector<ResolvedEndpointAddress>>
DefaultPosixDnsResolve(absl::string_view hostname) {
  struct addrinfo hints{};
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  struct addrinfo *res_list = nullptr;
  const std::string host_str(hostname);
  const int rc = ::getaddrinfo(host_str.c_str(), nullptr, &hints, &res_list);
  if (rc != 0 || res_list == nullptr) {
    return RpcError(RpcErrorCode::kUnavailable,
                    absl::StrCat("DNS lookup failed for '", hostname,
                                 "': ", ::gai_strerror(rc)));
  }
  struct Guard {
    struct addrinfo *p;
    ~Guard() {
      if (p != nullptr) {
        ::freeaddrinfo(p);
      }
    }
  } guard{res_list};

  std::vector<ResolvedEndpointAddress> out;
  absl::flat_hash_set<std::string> seen;
  for (struct addrinfo *ai = res_list; ai != nullptr; ai = ai->ai_next) {
    char ip[INET6_ADDRSTRLEN] = {};
    bool is_v6 = false;
    if (ai->ai_family == AF_INET) {
      const auto *in = reinterpret_cast<const sockaddr_in *>(ai->ai_addr);
      if (::inet_ntop(AF_INET, &in->sin_addr, ip, sizeof(ip)) == nullptr) {
        continue;
      }
    } else if (ai->ai_family == AF_INET6) {
      const auto *in6 = reinterpret_cast<const sockaddr_in6 *>(ai->ai_addr);
      if (::inet_ntop(AF_INET6, &in6->sin6_addr, ip, sizeof(ip)) == nullptr) {
        continue;
      }
      is_v6 = true;
    } else {
      continue;
    }
    std::string addr_str(ip);
    if (seen.insert(addr_str).second) {
      out.push_back(ResolvedEndpointAddress{std::move(addr_str), is_v6, 0});
    }
  }
  if (out.empty()) {
    return RpcError(
        RpcErrorCode::kUnavailable,
        absl::StrCat("DNS lookup returned no addresses for '", hostname, "'"));
  }
  return out;
}

// =============================================================================
// H2ClientConnection & H2ClientStreamState
// =============================================================================

struct H2ClientConnection;

struct H2ClientStreamState {
  // Outgoing request spec populated before opening stream:
  std::string scheme;
  std::string authority;
  std::string path;
  std::string content_type;
  std::string accept_encoding;
  Headers outgoing_headers;
  std::shared_ptr<const CompressionCodec> outbound_codec;
  size_t min_compression_bytes = kDefaultCompressionMinBytes;
  size_t max_send_message_bytes = kDefaultMaxMessageBytes;
  size_t max_receive_message_bytes = kDefaultMaxMessageBytes;
  const CompressionRegistry *compression_registry = nullptr;
  std::function<void(const Headers &)> on_headers_cb;
  std::function<void(const Headers &)> on_trailers_cb;

  mutable std::mutex mu;
  std::condition_variable cv;
  int32_t stream_id = -1;
  bool open_failed = false;
  RpcError open_error{RpcErrorCode::kUnavailable, "Failed to open stream"};

  // Outbound frames read by nghttp2 data provider:
  std::deque<std::string> outbound_chunks;
  size_t front_chunk_offset = 0;
  bool outbound_eof = false;
  bool data_deferred = false;

  // Inbound HTTP/2 response state:
  int http_status = 200;
  bool response_headers_received = false;
  bool on_headers_fired = false;
  bool on_trailers_fired = false;
  Headers initial_headers;
  Headers trailing_http_headers;
  std::shared_ptr<const CompressionCodec> inbound_codec;
  bool unsupported_inbound_codec = false;
  std::string unsupported_codec_name;

  std::deque<std::string> inbound_raw_chunks;
  bool inbound_eof = false;
  bool stream_closed = false;
  uint32_t rst_error_code = 0;
  absl::optional<RpcError> transport_error;

  // Protected by caller-side `decode_mu`:
  std::mutex decode_mu;
  std::unique_ptr<FrameDecoder> decoder;
  std::deque<std::string> decoded_messages;
  absl::optional<EndStreamEnvelope> eos_envelope;
  absl::optional<RpcError> terminal_error;
  Headers final_trailers;
  bool trailers_settled = false;
  std::atomic<bool> finished{false};
};

class H2ClientConnection
    : public std::enable_shared_from_this<H2ClientConnection> {
public:
  H2ClientConnection(std::unique_ptr<TransportSocket> sock,
                     absl::optional<absl::Duration> keepalive_interval,
                     absl::Duration keepalive_timeout,
                     std::function<void()> on_slot_freed)
      : sock_(std::move(sock)), keepalive_interval_(keepalive_interval),
        keepalive_timeout_(keepalive_timeout),
        on_slot_freed_(std::move(on_slot_freed)) {}

  ~H2ClientConnection() { CloseImmediate(); }

  void StartIoThread() {
    io_thread_ = std::thread([this]() { RunIoLoop(); });
  }

  bool IsHealthyForNewStreams() const {
    return healthy_.load(std::memory_order_acquire) &&
           !draining_.load(std::memory_order_acquire);
  }

  bool IsAlive() const { return healthy_.load(std::memory_order_acquire); }

  uint32_t remote_max_streams() const {
    return remote_max_streams_.load(std::memory_order_acquire);
  }

  size_t active_streams() const {
    return active_streams_.load(std::memory_order_acquire);
  }

  bool TryReserveStreamSlot() {
    for (;;) {
      if (!IsHealthyForNewStreams()) {
        return false;
      }
      size_t cur = active_streams_.load(std::memory_order_acquire);
      const uint32_t limit =
          remote_max_streams_.load(std::memory_order_acquire);
      if (cur >= limit) {
        return false;
      }
      if (active_streams_.compare_exchange_weak(cur, cur + 1,
                                                std::memory_order_acq_rel)) {
        return true;
      }
    }
  }

  void ReleaseStreamSlot() {
    const size_t prev = active_streams_.fetch_sub(1, std::memory_order_acq_rel);
    (void)prev;
    if (on_slot_freed_) {
      on_slot_freed_();
    }
  }

  RpcResult<int32_t>
  OpenStream(const std::shared_ptr<H2ClientStreamState> &st) {
    {
      std::lock_guard<std::mutex> lock(cmd_mu_);
      if (!healthy_.load(std::memory_order_relaxed)) {
        return RpcError(RpcErrorCode::kUnavailable, "HTTP/2 session is closed");
      }
      pending_opens_.push_back(st);
    }
    wakeup_.Notify();

    std::unique_lock<std::mutex> lock(st->mu);
    st->cv.wait(lock, [&]() { return st->stream_id > 0 || st->open_failed; });
    if (st->open_failed) {
      return st->open_error;
    }
    return st->stream_id;
  }

  void NotifyStreamDirty(int32_t stream_id) {
    if (stream_id <= 0) {
      return;
    }
    {
      std::lock_guard<std::mutex> lock(cmd_mu_);
      dirty_streams_.push_back(stream_id);
    }
    wakeup_.Notify();
  }

  void ResetStream(int32_t stream_id, uint32_t error_code) {
    if (stream_id <= 0) {
      return;
    }
    {
      std::lock_guard<std::mutex> lock(cmd_mu_);
      pending_resets_.emplace_back(stream_id, error_code);
    }
    wakeup_.Notify();
  }

  void StartGracefulDrain() {
    draining_.store(true, std::memory_order_release);
    wakeup_.Notify();
  }

  void CloseImmediate() {
    healthy_.store(false, std::memory_order_release);
    draining_.store(true, std::memory_order_release);
    {
      std::lock_guard<std::mutex> lock(cmd_mu_);
      stop_requested_ = true;
    }
    wakeup_.Notify();
    if (io_thread_.joinable()) {
      if (io_thread_.get_id() == std::this_thread::get_id()) {
        io_thread_.detach();
      } else {
        io_thread_.join();
      }
    }
  }

private:
  static Nghttp2Ssize ClientDataReadCallback(nghttp2_session *, int32_t,
                                             uint8_t *buf, size_t length,
                                             uint32_t *data_flags,
                                             nghttp2_data_source *source,
                                             void *) {
    auto *st = static_cast<H2ClientStreamState *>(source->ptr);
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

  void FailAllOpenStreams(const RpcError &err, nghttp2_session *) {
    healthy_.store(false, std::memory_order_release);
    draining_.store(true, std::memory_order_release);

    std::deque<std::shared_ptr<H2ClientStreamState>> opens;
    {
      std::lock_guard<std::mutex> lock(cmd_mu_);
      opens.swap(pending_opens_);
    }
    for (auto &st : opens) {
      {
        std::lock_guard<std::mutex> lock(st->mu);
        st->open_failed = true;
        st->open_error = err;
        st->stream_closed = true;
        st->transport_error = err;
      }
      st->cv.notify_all();
    }

    for (auto &[sid, st] : streams_) {
      {
        std::lock_guard<std::mutex> lock(st->mu);
        st->stream_closed = true;
        if (!st->transport_error.has_value()) {
          st->transport_error = err;
        }
      }
      st->cv.notify_all();
    }
    streams_.clear();
  }

  void RunIoLoop() {
    nghttp2_session_callbacks *cbs = nullptr;
    if (::nghttp2_session_callbacks_new(&cbs) != 0) {
      FailAllOpenStreams(
          RpcError(RpcErrorCode::kInternal, "nghttp2_session_callbacks_new"),
          nullptr);
      return;
    }

    ::nghttp2_session_callbacks_set_on_header_callback(
        cbs,
        [](nghttp2_session *, const nghttp2_frame *frame, const uint8_t *name,
           size_t namelen, const uint8_t *value, size_t valuelen, uint8_t,
           void *user_data) -> int {
          if (frame->hd.type != NGHTTP2_HEADERS) {
            return 0;
          }
          auto *c = static_cast<H2ClientConnection *>(user_data);
          const auto it = c->streams_.find(frame->hd.stream_id);
          if (it == c->streams_.end()) {
            return 0;
          }
          auto &st = *it->second;
          const absl::string_view k(reinterpret_cast<const char *>(name),
                                    namelen);
          const absl::string_view v(reinterpret_cast<const char *>(value),
                                    valuelen);
          std::lock_guard<std::mutex> lock(st.mu);
          if (frame->headers.cat == NGHTTP2_HCAT_RESPONSE ||
              !st.response_headers_received) {
            if (k == ":status") {
              (void)absl::SimpleAtoi(v, &st.http_status);
            } else if (!k.empty() && k[0] != ':') {
              st.initial_headers.Insert(k, v);
            }
          } else {
            if (!k.empty() && k[0] != ':') {
              st.trailing_http_headers.Insert(k, v);
            }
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
          auto *c = static_cast<H2ClientConnection *>(user_data);
          const auto it = c->streams_.find(stream_id);
          if (it == c->streams_.end()) {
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
        [](nghttp2_session *sess, const nghttp2_frame *frame,
           void *user_data) -> int {
          auto *c = static_cast<H2ClientConnection *>(user_data);
          if (frame->hd.type == NGHTTP2_SETTINGS &&
              (frame->hd.flags & NGHTTP2_FLAG_ACK) == 0) {
            for (size_t i = 0; i < frame->settings.niv; ++i) {
              if (frame->settings.iv[i].settings_id ==
                  NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS) {
                const uint32_t v = frame->settings.iv[i].value;
                if (v > 0 && v < 0x7fffffffU) {
                  c->remote_max_streams_.store(v, std::memory_order_release);
                  if (c->on_slot_freed_) {
                    c->on_slot_freed_();
                  }
                }
              }
            }
            return 0;
          }
          if (frame->hd.type == NGHTTP2_GOAWAY) {
            c->draining_.store(true, std::memory_order_release);
            if (c->on_slot_freed_) {
              c->on_slot_freed_();
            }
            return 0;
          }
          if (frame->hd.type == NGHTTP2_PING &&
              (frame->hd.flags & NGHTTP2_FLAG_ACK) != 0) {
            c->awaiting_ping_ack_ = false;
            if (c->keepalive_interval_.has_value()) {
              c->next_ping_at_ = absl::Now() + *c->keepalive_interval_;
            }
            return 0;
          }

          const auto it = c->streams_.find(frame->hd.stream_id);
          if (it == c->streams_.end()) {
            return 0;
          }
          auto &st = *it->second;
          std::function<void(const Headers &)> headers_cb;
          Headers headers_copy;
          bool bad_codec = false;
          {
            std::lock_guard<std::mutex> lock(st.mu);
            if (frame->hd.type == NGHTTP2_HEADERS &&
                !st.response_headers_received) {
              st.response_headers_received = true;
              const absl::string_view resp_enc =
                  st.initial_headers.GetFirst("skir-encoding");
              st.inbound_codec = st.compression_registry->Get(resp_enc);
              if (!st.inbound_codec) {
                st.unsupported_inbound_codec = true;
                st.unsupported_codec_name = std::string(resp_enc);
                bad_codec = true;
              } else if (st.http_status == 200 &&
                         !st.initial_headers.Has("skir-status") &&
                         st.on_headers_cb && !st.on_headers_fired) {
                st.on_headers_fired = true;
                headers_cb = st.on_headers_cb;
                headers_copy = st.initial_headers;
              }
            }
            if ((frame->hd.flags & NGHTTP2_FLAG_END_STREAM) != 0) {
              st.inbound_eof = true;
            }
          }
          if (bad_codec) {
            ::nghttp2_submit_rst_stream(sess, NGHTTP2_FLAG_NONE,
                                        frame->hd.stream_id,
                                        NGHTTP2_INTERNAL_ERROR);
          }
          if (headers_cb) {
            headers_cb(headers_copy);
          }
          st.cv.notify_all();
          return 0;
        });

    ::nghttp2_session_callbacks_set_on_stream_close_callback(
        cbs,
        [](nghttp2_session *, int32_t stream_id, uint32_t error_code,
           void *user_data) -> int {
          auto *c = static_cast<H2ClientConnection *>(user_data);
          const auto it = c->streams_.find(stream_id);
          if (it == c->streams_.end()) {
            return 0;
          }
          std::shared_ptr<H2ClientStreamState> st = it->second;
          {
            std::lock_guard<std::mutex> lock(st->mu);
            st->stream_closed = true;
            st->rst_error_code = error_code;
            if (!st->inbound_eof && !st->transport_error.has_value()) {
              if (error_code == NGHTTP2_CANCEL) {
                st->transport_error =
                    RpcError(RpcErrorCode::kCancelled, "Stream cancelled");
              } else {
                st->transport_error = RpcError(
                    RpcErrorCode::kUnavailable,
                    absl::StrCat("HTTP/2 stream reset (error_code=", error_code,
                                 ")"));
              }
            }
          }
          st->cv.notify_all();
          c->streams_.erase(it);
          return 0;
        });

    nghttp2_session *session = nullptr;
    const int s_rc = ::nghttp2_session_client_new(&session, cbs, this);
    ::nghttp2_session_callbacks_del(cbs);
    if (s_rc != 0 || session == nullptr) {
      FailAllOpenStreams(
          RpcError(RpcErrorCode::kInternal, "nghttp2_session_client_new"),
          nullptr);
      return;
    }

    nghttp2_settings_entry iv[1] = {
        {NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, 4 * 1024 * 1024},
    };
    ::nghttp2_submit_settings(session, NGHTTP2_FLAG_NONE, iv, 1);

    if (keepalive_interval_.has_value()) {
      next_ping_at_ = absl::Now() + *keepalive_interval_;
    }

    std::string pending_write;
    size_t pending_write_offset = 0;
    uint8_t read_buf[32768];
    RpcError disconnect_err(RpcErrorCode::kUnavailable,
                            "HTTP/2 connection closed");

    const auto pump_send = [&]() -> bool {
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

    if (!pump_send()) {
      FailAllOpenStreams(disconnect_err, session);
      ::nghttp2_session_del(session);
      return;
    }

    for (;;) {
      std::deque<std::shared_ptr<H2ClientStreamState>> opens;
      std::vector<int32_t> dirty;
      std::vector<std::pair<int32_t, uint32_t>> resets;
      bool stop = false;
      {
        std::lock_guard<std::mutex> lock(cmd_mu_);
        opens.swap(pending_opens_);
        dirty.swap(dirty_streams_);
        resets.swap(pending_resets_);
        stop = stop_requested_;
      }

      if (stop) {
        disconnect_err =
            RpcError(RpcErrorCode::kCancelled, "StreamingRpcClient closed");
        break;
      }

      // 1. Open new HTTP/2 streams.
      for (auto &st : opens) {
        NvStorage nvs;
        nvs.Add(":method", "POST");
        nvs.Add(":scheme", st->scheme);
        nvs.Add(":authority", st->authority);
        nvs.Add(":path", st->path);
        nvs.Add("content-type", st->content_type);
        nvs.Add("te", "trailers");
        nvs.Add("skir-accept-encoding", st->accept_encoding);
        if (st->outbound_codec && st->outbound_codec->name() != "identity") {
          nvs.Add("skir-encoding", st->outbound_codec->name());
        }
        for (const auto &[k, vals] : st->outgoing_headers.map()) {
          if (IsForbiddenClientH2Header(k)) {
            continue;
          }
          for (const std::string &v : vals) {
            nvs.Add(k, v);
          }
        }

        Nghttp2DataProvider prd{};
        prd.source.ptr = st.get();
        prd.read_callback = ClientDataReadCallback;
        const int32_t sid = Nghttp2SubmitRequest(session, nullptr, nvs.Build(),
                                                 nvs.size(), &prd, st.get());
        if (sid <= 0) {
          {
            std::lock_guard<std::mutex> lock(st->mu);
            st->open_failed = true;
            st->open_error =
                RpcError(RpcErrorCode::kUnavailable,
                         absl::StrCat("nghttp2_submit_request failed: ",
                                      ::nghttp2_strerror(sid)));
          }
          st->cv.notify_all();
        } else {
          streams_[sid] = st;
          {
            std::lock_guard<std::mutex> lock(st->mu);
            st->stream_id = sid;
          }
          st->cv.notify_all();
        }
      }

      // 2. Resume deferred outbound stream data.
      for (int32_t sid : dirty) {
        const auto it = streams_.find(sid);
        if (it == streams_.end()) {
          continue;
        }
        bool resume = false;
        {
          std::lock_guard<std::mutex> lock(it->second->mu);
          if (it->second->data_deferred &&
              (!it->second->outbound_chunks.empty() ||
               it->second->outbound_eof)) {
            it->second->data_deferred = false;
            resume = true;
          }
        }
        if (resume) {
          ::nghttp2_session_resume_data(session, sid);
        }
      }

      // 3. Send stream resets (cancels).
      for (const auto &[sid, code] : resets) {
        if (streams_.find(sid) != streams_.end()) {
          ::nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, sid, code);
        }
      }

      // 4. Keepalive PING timer check.
      if (keepalive_interval_.has_value()) {
        const absl::Time now = absl::Now();
        if (awaiting_ping_ack_) {
          if (now >= ping_ack_deadline_) {
            disconnect_err = RpcError(RpcErrorCode::kUnavailable,
                                      "HTTP/2 keepalive PING timed out");
            break;
          }
        } else if (now >= next_ping_at_) {
          uint8_t ping_payload[8] = {'s', 'k', 'i', 'r', 'p', 'i', 'n', 'g'};
          ::nghttp2_submit_ping(session, NGHTTP2_FLAG_NONE, ping_payload);
          awaiting_ping_ack_ = true;
          ping_ack_deadline_ = now + keepalive_timeout_;
        }
      }

      if (!pump_send()) {
        break;
      }

      short sock_events = 0;
      bool io_failed = false;
      while (pending_write_offset < pending_write.size()) {
        short want_ev = POLLOUT;
        std::string err;
        const ssize_t w = sock_->TryWrite(
            pending_write.data() + pending_write_offset,
            pending_write.size() - pending_write_offset, &want_ev, &err);
        if (w > 0) {
          pending_write_offset += static_cast<size_t>(w);
          continue;
        }
        if (w == -1) {
          sock_events |= want_ev;
          break;
        }
        disconnect_err = RpcError(RpcErrorCode::kUnavailable,
                                  absl::StrCat("HTTP/2 write failed: ", err));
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

      if (draining_.load(std::memory_order_acquire) && streams_.empty() &&
          pending_write.empty()) {
        break;
      }

      if (::nghttp2_session_want_read(session) != 0) {
        for (;;) {
          short want_ev = POLLIN;
          std::string err;
          const ssize_t n =
              sock_->TryRead(read_buf, sizeof(read_buf), &want_ev, &err);
          if (n > 0) {
            const Nghttp2Ssize consumed =
                Nghttp2MemRecv(session, read_buf, static_cast<size_t>(n));
            if (consumed < 0) {
              disconnect_err = RpcError(
                  RpcErrorCode::kUnavailable,
                  absl::StrCat("HTTP/2 protocol error: ",
                               ::nghttp2_strerror(static_cast<int>(consumed))));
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
          disconnect_err = RpcError(RpcErrorCode::kUnavailable,
                                    absl::StrCat("HTTP/2 read failed: ", err));
          io_failed = true;
          break;
        }
        if (io_failed) {
          break;
        }
        if (!pump_send()) {
          break;
        }
        if (!pending_write.empty()) {
          continue;
        }
      }

      {
        std::lock_guard<std::mutex> lock(cmd_mu_);
        if (!pending_opens_.empty() || !dirty_streams_.empty() ||
            !pending_resets_.empty() || stop_requested_) {
          continue;
        }
      }

      int poll_timeout_ms = -1;
      if (keepalive_interval_.has_value()) {
        const absl::Time target =
            awaiting_ping_ack_ ? ping_ack_deadline_ : next_ping_at_;
        const absl::Duration rem = target - absl::Now();
        poll_timeout_ms = static_cast<int>(std::min<int64_t>(
            std::max<int64_t>(1, absl::ToInt64Milliseconds(rem)), 60000));
      }

      struct pollfd pfds[2] = {};
      pfds[0].fd = sock_->fd();
      pfds[0].events = sock_events != 0 ? sock_events : POLLIN;
      pfds[1].fd = wakeup_.read_fd();
      pfds[1].events = POLLIN;

      const int prc = ::poll(pfds, 2, poll_timeout_ms);
      if (prc < 0) {
        if (errno == EINTR) {
          continue;
        }
        break;
      }
      if ((pfds[1].revents & POLLIN) != 0) {
        wakeup_.Drain();
      }
    }

    FailAllOpenStreams(disconnect_err, session);
    ::nghttp2_session_del(session);
    sock_->Close();
    if (on_slot_freed_) {
      on_slot_freed_();
    }
  }

  std::unique_ptr<TransportSocket> sock_;
  absl::optional<absl::Duration> keepalive_interval_;
  absl::Duration keepalive_timeout_;
  std::function<void()> on_slot_freed_;

  WakeupPipe wakeup_;
  std::mutex cmd_mu_;
  std::deque<std::shared_ptr<H2ClientStreamState>> pending_opens_;
  std::vector<int32_t> dirty_streams_;
  std::vector<std::pair<int32_t, uint32_t>> pending_resets_;
  bool stop_requested_ = false;

  std::atomic<bool> healthy_{true};
  std::atomic<bool> draining_{false};
  std::atomic<uint32_t> remote_max_streams_{100};
  std::atomic<size_t> active_streams_{0};

  // Used exclusively on io_thread_:
  absl::flat_hash_map<int32_t, std::shared_ptr<H2ClientStreamState>> streams_;
  bool awaiting_ping_ack_ = false;
  absl::Time next_ping_at_ = absl::InfiniteFuture();
  absl::Time ping_ack_deadline_ = absl::InfiniteFuture();
  std::thread io_thread_;
};

// =============================================================================
// ClientStreamHandleImpl (`RawClientStreamHandle`)
// =============================================================================

class ClientStreamHandleImpl final : public RawClientStreamHandle {
public:
  ClientStreamHandleImpl(
      std::shared_ptr<H2ClientConnection> conn,
      std::shared_ptr<H2ClientStreamState> state,
      CancellationToken external_cancel_token,
      std::shared_ptr<ClientDeadlineScheduler::Handle> dl_handle)
      : conn_(std::move(conn)), state_(std::move(state)),
        dl_handle_(std::move(dl_handle)) {
    if (external_cancel_token.HasState()) {
      std::weak_ptr<H2ClientConnection> weak_conn = conn_;
      std::weak_ptr<H2ClientStreamState> weak_st = state_;
      cancel_reg_ = CancellationToken::Registration(
          external_cancel_token, [weak_conn, weak_st, external_cancel_token]() {
            auto st = weak_st.lock();
            if (!st || st->finished.load(std::memory_order_acquire)) {
              return;
            }
            int32_t sid = -1;
            {
              std::lock_guard<std::mutex> lock(st->mu);
              sid = st->stream_id;
              if (!st->transport_error.has_value()) {
                st->transport_error =
                    RpcError(RpcErrorCode::kCancelled,
                             external_cancel_token.reason().empty()
                                 ? "Call cancelled"
                                 : external_cancel_token.reason());
              }
            }
            st->cv.notify_all();
            if (auto c = weak_conn.lock()) {
              c->ResetStream(sid, NGHTTP2_CANCEL);
            }
          });
    }
  }

  ~ClientStreamHandleImpl() override {
    if (dl_handle_) {
      dl_handle_->active.store(false);
    }
    cancel_reg_.Reset();
    ReleaseSlotOnce();
  }

  RpcResult<void>
  WriteMessage(absl::string_view uncompressed_payload) override {
    if (state_->finished.load(std::memory_order_acquire)) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "Stream is already finished");
    }
    RpcResult<std::string> frame = EncodeEnvelopeFrame(
        uncompressed_payload, state_->outbound_codec.get(),
        state_->min_compression_bytes, state_->max_send_message_bytes);
    if (!frame.ok()) {
      Cancel(frame.error().message());
      return std::move(frame).error();
    }

    int32_t sid = -1;
    {
      std::lock_guard<std::mutex> lock(state_->mu);
      if (state_->outbound_eof) {
        return RpcError(RpcErrorCode::kFailedPrecondition,
                        "WriteMessage called after CloseSend");
      }
      if (state_->transport_error.has_value()) {
        return NormalizeTimeoutError(*state_->transport_error);
      }
      if (state_->stream_closed) {
        return RpcError(RpcErrorCode::kUnavailable, "Stream closed by peer");
      }
      state_->outbound_chunks.push_back(std::move(frame).value());
      sid = state_->stream_id;
    }
    conn_->NotifyStreamDirty(sid);
    return RpcResult<void>::Ok();
  }

  RpcResult<void> CloseSend() override {
    int32_t sid = -1;
    {
      std::lock_guard<std::mutex> lock(state_->mu);
      if (state_->outbound_eof) {
        return RpcResult<void>::Ok();
      }
      state_->outbound_eof = true;
      sid = state_->stream_id;
    }
    conn_->NotifyStreamDirty(sid);
    return RpcResult<void>::Ok();
  }

  RpcResult<absl::optional<std::string>> NextMessage() override {
    std::lock_guard<std::mutex> decode_lock(state_->decode_mu);

    for (;;) {
      if (!state_->decoded_messages.empty()) {
        std::string msg = std::move(state_->decoded_messages.front());
        state_->decoded_messages.pop_front();
        return absl::optional<std::string>(std::move(msg));
      }
      if (state_->terminal_error.has_value()) {
        MarkFinished();
        return *state_->terminal_error;
      }
      if (state_->eos_envelope.has_value()) {
        MarkFinished();
        return absl::optional<std::string>(absl::nullopt);
      }

      std::deque<std::string> raw_chunks;
      bool eof = false;
      bool closed = false;
      absl::optional<RpcError> transport_err;
      int http_status = 200;
      bool unsupported_codec = false;
      std::string unsupported_codec_name;
      std::shared_ptr<const CompressionCodec> in_codec;
      Headers init_hdrs;
      Headers trl_hdrs;

      {
        std::unique_lock<std::mutex> lock(state_->mu);
        state_->cv.wait(lock, [&]() {
          return !state_->inbound_raw_chunks.empty() || state_->inbound_eof ||
                 state_->stream_closed || state_->transport_error.has_value() ||
                 state_->unsupported_inbound_codec;
        });
        raw_chunks.swap(state_->inbound_raw_chunks);
        eof = state_->inbound_eof;
        closed = state_->stream_closed;
        transport_err = state_->transport_error;
        http_status = state_->http_status;
        unsupported_codec = state_->unsupported_inbound_codec;
        unsupported_codec_name = state_->unsupported_codec_name;
        in_codec = state_->inbound_codec;
        if (eof || closed) {
          init_hdrs = state_->initial_headers;
          trl_hdrs = state_->trailing_http_headers;
        }
      }

      if (unsupported_codec) {
        RpcError err(RpcErrorCode::kInternal,
                     absl::StrCat("Server responded with unsupported "
                                  "compression '",
                                  unsupported_codec_name, "'"));
        state_->terminal_error = err;
        MarkFinished();
        return err;
      }

      if (!state_->decoder) {
        state_->decoder = std::make_unique<FrameDecoder>(
            state_->max_receive_message_bytes,
            in_codec ? in_codec : IdentityCompressionCodec());
      }

      if (http_status == 200 && !raw_chunks.empty()) {
        for (const std::string &chunk : raw_chunks) {
          RpcResult<std::vector<DecodedFrame>> pushed =
              state_->decoder->Push(chunk);
          if (!pushed.ok()) {
            state_->terminal_error = pushed.error();
            conn_->ResetStream(state_->stream_id, NGHTTP2_CANCEL);
            MarkFinished();
            return pushed.error();
          }
          for (DecodedFrame &f : pushed.value()) {
            if (!f.is_end_stream) {
              state_->decoded_messages.push_back(std::move(f.payload));
            } else {
              Headers merged_trls = trl_hdrs.MergedWith(f.end_stream.trailers);
              SettleTrailers(merged_trls);
              if (f.end_stream.ok()) {
                state_->eos_envelope = std::move(f.end_stream);
              } else {
                RpcError err = RpcError(*f.end_stream.error_code,
                                        f.end_stream.message, merged_trls)
                                   .WithPackedDetails(f.end_stream.details);
                state_->terminal_error = NormalizeTimeoutError(err);
              }
            }
          }
        }
        continue;
      }

      if (transport_err.has_value()) {
        RpcError err = NormalizeTimeoutError(*transport_err);
        state_->terminal_error = err;
        MarkFinished();
        return err;
      }

      if (eof || closed) {
        if (http_status == 200) {
          RpcResult<void> fin = state_->decoder->Finish();
          if (!fin.ok()) {
            state_->terminal_error = fin.error();
            MarkFinished();
            return fin.error();
          }
        }
        if (state_->eos_envelope.has_value() ||
            state_->terminal_error.has_value()) {
          continue;
        }

        // Fallback for HTTP/2 Trailers-Only or non-200 HTTP responses.
        const Headers &status_src = !trl_hdrs.Empty() ? trl_hdrs : init_hdrs;
        SettleTrailers(status_src);

        if (status_src.Has("skir-status") ||
            status_src.Has("x-skir-rpc-code")) {
          const absl::string_view raw_st =
              status_src.Has("skir-status")
                  ? status_src.GetFirst("skir-status")
                  : status_src.GetFirst("x-skir-rpc-code");
          if (raw_st == "0" || absl::EqualsIgnoreCase(raw_st, "ok")) {
            EndStreamEnvelope ok_env;
            ok_env.trailers = status_src;
            state_->eos_envelope = std::move(ok_env);
            continue;
          }
          const RpcErrorCode code =
              ParseRpcErrorCode(raw_st).value_or(RpcErrorCode::kUnknown);
          const std::string msg =
              status_src.Has("skir-message")
                  ? DecodeStatusMessage(status_src.GetFirst("skir-message"))
                  : std::string(RpcErrorCodeToString(code));
          RpcError err(code, msg, status_src);
          const absl::string_view det_b64 =
              status_src.Has("skir-status-details-bin")
                  ? status_src.GetFirst("skir-status-details-bin")
                  : status_src.GetFirst("skir-error-details-bin");
          if (!det_b64.empty()) {
            if (auto dets = skir::service::DecodeErrorDetailsBase64(det_b64)) {
              err = std::move(err).WithPackedDetails(std::move(*dets));
            }
          }
          state_->terminal_error = NormalizeTimeoutError(err);
          MarkFinished();
          return *state_->terminal_error;
        }

        if (http_status != 200) {
          RpcError err(HttpStatusToRpcErrorCode(http_status),
                       absl::StrCat("HTTP status ", http_status), status_src);
          state_->terminal_error = err;
          MarkFinished();
          return err;
        }

        RpcError premature(
            RpcErrorCode::kUnavailable,
            "Stream closed before receiving SkirRPC end-of-stream frame",
            status_src);
        state_->terminal_error = premature;
        MarkFinished();
        return premature;
      }
    }
  }

  RpcResult<Headers> WaitInitialHeaders() override {
    std::unique_lock<std::mutex> lock(state_->mu);
    state_->cv.wait(lock, [&]() {
      return state_->response_headers_received || state_->stream_closed ||
             state_->transport_error.has_value();
    });
    if (state_->response_headers_received) {
      return state_->initial_headers;
    }
    if (state_->transport_error.has_value()) {
      return NormalizeTimeoutError(*state_->transport_error);
    }
    return RpcError(RpcErrorCode::kUnavailable,
                    "Stream closed before receiving initial headers");
  }

  RpcResult<Headers> WaitTrailers() override {
    // Wait until EOS settles trailers or stream terminates.
    {
      std::lock_guard<std::mutex> decode_lock(state_->decode_mu);
      if (state_->trailers_settled) {
        return state_->final_trailers;
      }
      if (state_->terminal_error.has_value()) {
        return *state_->terminal_error;
      }
    }
    std::unique_lock<std::mutex> lock(state_->mu);
    state_->cv.wait(lock, [&]() {
      return state_->finished.load(std::memory_order_acquire) ||
             state_->stream_closed || state_->inbound_eof ||
             state_->transport_error.has_value();
    });
    lock.unlock();

    std::lock_guard<std::mutex> decode_lock(state_->decode_mu);
    if (state_->trailers_settled) {
      return state_->final_trailers;
    }
    if (state_->terminal_error.has_value()) {
      return *state_->terminal_error;
    }
    return state_->trailing_http_headers;
  }

  void Cancel(absl::string_view reason) override {
    if (state_->finished.exchange(true, std::memory_order_acq_rel)) {
      ReleaseSlotOnce();
      return;
    }
    int32_t sid = -1;
    {
      std::lock_guard<std::mutex> lock(state_->mu);
      sid = state_->stream_id;
      if (!state_->transport_error.has_value()) {
        state_->transport_error = RpcError(
            RpcErrorCode::kCancelled,
            reason.empty() ? "Client cancelled stream" : std::string(reason));
      }
    }
    state_->cv.notify_all();
    conn_->ResetStream(sid, NGHTTP2_CANCEL);
    ReleaseSlotOnce();
  }

  bool IsFinished() const override {
    return state_->finished.load(std::memory_order_acquire);
  }

private:
  RpcError NormalizeTimeoutError(const RpcError &err) const {
    if (dl_handle_ && dl_handle_->timed_out.load(std::memory_order_acquire) &&
        err.code() == RpcErrorCode::kCancelled) {
      return RpcError(RpcErrorCode::kDeadlineExceeded, "Deadline exceeded",
                      err.headers());
    }
    return err;
  }

  void SettleTrailers(const Headers &trls) {
    state_->final_trailers = trls;
    state_->trailers_settled = true;
    std::function<void(const Headers &)> cb;
    {
      std::lock_guard<std::mutex> lock(state_->mu);
      if (state_->on_trailers_cb && !state_->on_trailers_fired) {
        state_->on_trailers_fired = true;
        cb = state_->on_trailers_cb;
      }
    }
    if (cb) {
      cb(trls);
    }
  }

  void MarkFinished() {
    if (dl_handle_) {
      dl_handle_->active.store(false);
    }
    state_->finished.store(true, std::memory_order_release);
    state_->cv.notify_all();
    ReleaseSlotOnce();
  }

  void ReleaseSlotOnce() {
    if (!slot_released_.exchange(true, std::memory_order_acq_rel)) {
      conn_->ReleaseStreamSlot();
    }
  }

  std::shared_ptr<H2ClientConnection> conn_;
  std::shared_ptr<H2ClientStreamState> state_;
  std::shared_ptr<ClientDeadlineScheduler::Handle> dl_handle_;
  CancellationToken::Registration cancel_reg_;
  std::atomic<bool> slot_released_{false};
};

// =============================================================================
// EndpointSubchannel
// =============================================================================

struct EndpointSubchannel {
  ParsedEndpoint endpoint;
  std::string sni_host;      // Logical hostname for TLS SNI / `:authority`
  std::string authority_hdr; // Logical `:authority`

  std::mutex mu;
  std::vector<std::shared_ptr<H2ClientConnection>> connections;
  size_t pending_dials = 0;
  bool evicted = false;

  void PruneDeadLocked() {
    connections.erase(
        std::remove_if(connections.begin(), connections.end(),
                       [](const std::shared_ptr<H2ClientConnection> &c) {
                         return !c->IsAlive();
                       }),
        connections.end());
  }
};

} // namespace

// =============================================================================
// StreamingRpcClient::Impl
// =============================================================================

struct StreamingRpcClient::Impl {
  StreamingRpcClientOptions options;
  CompressionRegistry compression;
  ClientDeadlineScheduler deadlines;
  std::shared_ptr<TlsClientContext> tls_ctx;
  absl::optional<RpcError> init_error;

  bool is_dns_target = false;
  ParsedEndpoint dns_template;

  mutable std::mutex pool_mu;
  std::condition_variable slot_cv;
  absl::flat_hash_map<std::string, std::shared_ptr<EndpointSubchannel>>
      subchannels_by_origin;
  std::vector<std::shared_ptr<EndpointSubchannel>> subchannels;
  std::atomic<size_t> rr_cursor{0};
  bool closed = false;

  std::mutex interceptor_mu;
  std::vector<std::shared_ptr<ClientInterceptor>> interceptors;

  std::mutex dns_timer_mu;
  std::condition_variable dns_timer_cv;
  bool dns_timer_running = false;
  std::thread dns_refresh_thread;

  Impl(const std::vector<std::string> &targets, StreamingRpcClientOptions opts)
      : options(std::move(opts)), compression(options.compression_codecs),
        interceptors(options.interceptors) {
    if (targets.empty()) {
      init_error =
          RpcError(RpcErrorCode::kInvalidArgument,
                   "StreamingRpcClient targets list must not be empty");
      return;
    }

    bool any_secure = false;
    if (targets.size() == 1) {
      RpcResult<ParsedEndpoint> ep = ParseEndpointUrl(targets[0]);
      if (!ep.ok()) {
        init_error = ep.error();
        return;
      }
      any_secure = ep->is_secure;
      if (ep->is_dns_scheme) {
        is_dns_target = true;
        dns_template = std::move(ep).value();
      } else {
        auto sc = MakeSubchannel(ep.value(), ep->host, ep->host_header);
        subchannels_by_origin[sc->endpoint.origin_key] = sc;
        subchannels.push_back(sc);
      }
    } else {
      for (const std::string &u : targets) {
        RpcResult<ParsedEndpoint> ep = ParseEndpointUrl(u);
        if (!ep.ok()) {
          init_error = ep.error();
          return;
        }
        if (ep->is_dns_scheme) {
          init_error = RpcError(
              RpcErrorCode::kInvalidArgument,
              "dns:/// scheme cannot be mixed inside a multi-target vector");
          return;
        }
        any_secure = any_secure || ep->is_secure;
        auto it = subchannels_by_origin.find(ep->origin_key);
        std::shared_ptr<EndpointSubchannel> sc;
        if (it == subchannels_by_origin.end()) {
          sc = MakeSubchannel(ep.value(), ep->host, ep->host_header);
          subchannels_by_origin[ep->origin_key] = sc;
        } else {
          sc = it->second;
        }
        subchannels.push_back(sc);
      }
    }

    if (any_secure) {
      RpcResult<std::shared_ptr<TlsClientContext>> created =
          TlsClientContext::Create(options.tls);
      if (!created.ok()) {
        init_error = created.error();
        return;
      }
      tls_ctx = std::move(created).value();
    }

    if (is_dns_target && options.dns_refresh_interval > absl::ZeroDuration()) {
      dns_timer_running = true;
      dns_refresh_thread = std::thread([this]() { DnsRefreshLoop(); });
    }
  }

  ~Impl() { Close(); }

  std::shared_ptr<EndpointSubchannel>
  MakeSubchannel(const ParsedEndpoint &ep, absl::string_view sni,
                 absl::string_view authority) {
    auto sc = std::make_shared<EndpointSubchannel>();
    sc->endpoint = ep;
    sc->sni_host = std::string(sni);
    sc->authority_hdr = std::string(authority);
    return sc;
  }

  void DnsRefreshLoop() {
    const auto interval_ms = std::chrono::milliseconds(std::max<int64_t>(
        10, absl::ToInt64Milliseconds(options.dns_refresh_interval)));
    std::unique_lock<std::mutex> lock(dns_timer_mu);
    while (dns_timer_running) {
      dns_timer_cv.wait_for(lock, interval_ms,
                            [this]() { return !dns_timer_running; });
      if (!dns_timer_running) {
        break;
      }
      lock.unlock();
      (void)PerformDnsRefresh();
      lock.lock();
    }
  }

  RpcResult<std::vector<std::shared_ptr<EndpointSubchannel>>>
  EnsureSubchannels() {
    {
      std::lock_guard<std::mutex> lock(pool_mu);
      if (closed) {
        return RpcError(RpcErrorCode::kFailedPrecondition,
                        "StreamingRpcClient is closed");
      }
      if (!subchannels.empty()) {
        return subchannels;
      }
    }
    return PerformDnsRefresh();
  }

  RpcResult<std::vector<std::shared_ptr<EndpointSubchannel>>>
  PerformDnsRefresh() {
    if (!is_dns_target) {
      std::lock_guard<std::mutex> lock(pool_mu);
      return subchannels;
    }

    const DnsResolverFn resolver =
        options.dns_resolver ? options.dns_resolver : DefaultPosixDnsResolve;
    RpcResult<std::vector<ResolvedEndpointAddress>> records =
        resolver(dns_template.host);
    if (!records.ok() || records->empty()) {
      std::lock_guard<std::mutex> lock(pool_mu);
      if (!subchannels.empty()) {
        return subchannels;
      }
      return !records.ok()
                 ? records.error()
                 : RpcError(RpcErrorCode::kUnavailable,
                            absl::StrCat("DNS returned no addresses for '",
                                         dns_template.host, "'"));
    }

    std::vector<std::shared_ptr<H2ClientConnection>> to_drain;
    std::vector<std::shared_ptr<EndpointSubchannel>> next_list;
    {
      std::lock_guard<std::mutex> lock(pool_mu);
      if (closed) {
        return RpcError(RpcErrorCode::kFailedPrecondition,
                        "StreamingRpcClient is closed");
      }

      const std::string scheme = dns_template.is_secure ? "https" : "http";
      const std::string path_part =
          dns_template.base_path == "/" ? "" : dns_template.base_path;
      absl::flat_hash_set<std::string> next_origins;

      for (const ResolvedEndpointAddress &rec : records.value()) {
        const int port = rec.port > 0 ? rec.port : dns_template.port;
        const std::string host_lit =
            (rec.is_ipv6 && (rec.address.empty() || rec.address.front() != '['))
                ? absl::StrCat("[", rec.address, "]")
                : rec.address;
        RpcResult<ParsedEndpoint> ep = ParseEndpointUrl(
            absl::StrCat(scheme, "://", host_lit, ":", port, path_part));
        if (!ep.ok()) {
          continue;
        }
        if (!next_origins.insert(ep->origin_key).second) {
          continue;
        }
        auto it = subchannels_by_origin.find(ep->origin_key);
        std::shared_ptr<EndpointSubchannel> sc;
        if (it == subchannels_by_origin.end()) {
          sc = MakeSubchannel(ep.value(), dns_template.host,
                              dns_template.host_header);
          subchannels_by_origin[ep->origin_key] = sc;
        } else {
          sc = it->second;
        }
        next_list.push_back(std::move(sc));
      }

      if (next_list.empty()) {
        if (!subchannels.empty()) {
          return subchannels;
        }
        return RpcError(RpcErrorCode::kUnavailable,
                        "DNS returned no valid endpoint addresses");
      }

      // Gracefully drain subchannels evicted from DNS while preserving kept
      // healthy sessions!
      for (auto it = subchannels_by_origin.begin();
           it != subchannels_by_origin.end();) {
        if (!next_origins.contains(it->first)) {
          auto evicted_sc = it->second;
          subchannels_by_origin.erase(it++);
          std::lock_guard<std::mutex> sc_lock(evicted_sc->mu);
          evicted_sc->evicted = true;
          for (auto &c : evicted_sc->connections) {
            to_drain.push_back(c);
          }
          evicted_sc->connections.clear();
        } else {
          ++it;
        }
      }

      subchannels = next_list;
    }

    for (auto &c : to_drain) {
      c->StartGracefulDrain();
    }
    slot_cv.notify_all();
    return next_list;
  }

  struct AcquiredSessionSlot {
    std::shared_ptr<H2ClientConnection> conn;
    std::shared_ptr<EndpointSubchannel> subchannel;
  };

  RpcResult<std::shared_ptr<H2ClientConnection>>
  TryAcquireOnSubchannel(const std::shared_ptr<EndpointSubchannel> &sc,
                         absl::optional<absl::Time> deadline,
                         const CancellationToken &cancel_token) {
    const size_t max_sessions =
        std::max<size_t>(1, options.max_sessions_per_endpoint);

    for (;;) {
      if (cancel_token.IsCancelled()) {
        return RpcError(RpcErrorCode::kCancelled, "Call cancelled");
      }
      if (deadline.has_value() && absl::Now() >= *deadline) {
        return RpcError(RpcErrorCode::kDeadlineExceeded, "Deadline exceeded");
      }

      bool should_dial = false;
      bool wait_for_slot = false;
      {
        std::lock_guard<std::mutex> sc_lock(sc->mu);
        if (sc->evicted) {
          return RpcError(RpcErrorCode::kUnavailable, "Subchannel evicted");
        }
        sc->PruneDeadLocked();

        std::shared_ptr<H2ClientConnection> best;
        size_t best_load = std::numeric_limits<size_t>::max();
        for (const auto &conn : sc->connections) {
          if (conn->IsHealthyForNewStreams()) {
            const size_t load = conn->active_streams();
            if (load < conn->remote_max_streams() && load < best_load) {
              best = conn;
              best_load = load;
            }
          }
        }
        if (best && best->TryReserveStreamSlot()) {
          return best;
        }

        if (sc->connections.size() + sc->pending_dials < max_sessions) {
          sc->pending_dials++;
          should_dial = true;
        } else {
          wait_for_slot = true;
        }
      }

      if (should_dial) {
        RpcResult<std::unique_ptr<TransportSocket>> dialed =
            internal::ConnectTransportSocket(
                sc->endpoint.host, sc->endpoint.port,
                sc->endpoint.is_secure ? tls_ctx.get() : nullptr, sc->sni_host,
                deadline, cancel_token);
        if (!dialed.ok()) {
          {
            std::lock_guard<std::mutex> sc_lock(sc->mu);
            if (sc->pending_dials > 0) {
              sc->pending_dials--;
            }
          }
          slot_cv.notify_all();
          return std::move(dialed).error();
        }

        auto conn = std::make_shared<H2ClientConnection>(
            std::move(dialed).value(), options.keepalive_interval,
            options.keepalive_timeout, [this]() { slot_cv.notify_all(); });
        const bool reserved = conn->TryReserveStreamSlot();
        conn->StartIoThread();

        {
          std::lock_guard<std::mutex> sc_lock(sc->mu);
          if (sc->pending_dials > 0) {
            sc->pending_dials--;
          }
          if (!sc->evicted) {
            sc->connections.push_back(conn);
          } else {
            conn->StartGracefulDrain();
          }
        }
        slot_cv.notify_all();
        if (reserved) {
          return conn;
        }
        continue;
      }

      if (wait_for_slot) {
        std::unique_lock<std::mutex> lock(pool_mu);
        if (closed) {
          return RpcError(RpcErrorCode::kFailedPrecondition,
                          "StreamingRpcClient is closed");
        }
        int64_t wait_ms = 20;
        if (deadline.has_value()) {
          const absl::Duration rem = *deadline - absl::Now();
          if (rem <= absl::ZeroDuration()) {
            return RpcError(RpcErrorCode::kDeadlineExceeded,
                            "Deadline exceeded waiting for HTTP/2 stream slot");
          }
          wait_ms = std::min<int64_t>(
              wait_ms, std::max<int64_t>(1, absl::ToInt64Milliseconds(rem)));
        }
        slot_cv.wait_for(lock, std::chrono::milliseconds(wait_ms));
      }
    }
  }

  RpcResult<AcquiredSessionSlot>
  AcquireSessionSlot(bool wait_for_ready, absl::optional<absl::Time> deadline,
                     const CancellationToken &cancel_token) {
    absl::Duration backoff = absl::Milliseconds(20);
    const absl::Duration max_backoff = absl::Milliseconds(250);

    for (;;) {
      RpcResult<std::vector<std::shared_ptr<EndpointSubchannel>>> entries =
          EnsureSubchannels();
      if (entries.ok() && !entries->empty()) {
        const size_t n = entries->size();
        const size_t start =
            (options.load_balancing_policy == LoadBalancingPolicy::kRoundRobin)
                ? (rr_cursor.fetch_add(1, std::memory_order_relaxed) % n)
                : 0;

        RpcError last_err(RpcErrorCode::kUnavailable,
                          "No reachable HTTP/2 endpoints");
        for (size_t offset = 0; offset < n; ++offset) {
          const auto &sc = (*entries)[(start + offset) % n];
          RpcResult<std::shared_ptr<H2ClientConnection>> acq =
              TryAcquireOnSubchannel(sc, deadline, cancel_token);
          if (acq.ok()) {
            return AcquiredSessionSlot{std::move(acq).value(), sc};
          }
          if (acq.error().code() == RpcErrorCode::kCancelled ||
              acq.error().code() == RpcErrorCode::kDeadlineExceeded) {
            return acq.error();
          }
          last_err = acq.error();
        }

        if (!wait_for_ready) {
          return last_err;
        }
      } else if (!entries.ok()) {
        if (entries.error().code() == RpcErrorCode::kFailedPrecondition ||
            !wait_for_ready) {
          return entries.error();
        }
      }

      RpcResult<void> sl = SleepInterruptible(backoff, cancel_token, deadline);
      if (!sl.ok()) {
        return sl.error();
      }
      backoff = std::min(max_backoff, backoff * 1.6);
      if (is_dns_target) {
        (void)PerformDnsRefresh();
      }
    }
  }

  void Close() {
    {
      std::lock_guard<std::mutex> lock(dns_timer_mu);
      dns_timer_running = false;
    }
    dns_timer_cv.notify_all();
    if (dns_refresh_thread.joinable()) {
      dns_refresh_thread.join();
    }

    std::vector<std::shared_ptr<H2ClientConnection>> all_conns;
    {
      std::lock_guard<std::mutex> lock(pool_mu);
      if (closed) {
        return;
      }
      closed = true;
      for (auto &[origin, sc] : subchannels_by_origin) {
        std::lock_guard<std::mutex> sc_lock(sc->mu);
        sc->evicted = true;
        for (auto &c : sc->connections) {
          all_conns.push_back(c);
        }
        sc->connections.clear();
      }
      subchannels_by_origin.clear();
      subchannels.clear();
    }
    slot_cv.notify_all();

    for (auto &c : all_conns) {
      c->CloseImmediate();
    }
    deadlines.Stop();
  }
};

// =============================================================================
// StreamingRpcClient Public Methods
// =============================================================================

StreamingRpcClient::StreamingRpcClient(absl::string_view target,
                                       StreamingRpcClientOptions options)
    : impl_(std::make_unique<Impl>(
          std::vector<std::string>{std::string(target)}, std::move(options))) {}

StreamingRpcClient::StreamingRpcClient(std::vector<std::string> targets,
                                       StreamingRpcClientOptions options)
    : impl_(std::make_unique<Impl>(std::move(targets), std::move(options))) {}

StreamingRpcClient::~StreamingRpcClient() = default;

PayloadFormat StreamingRpcClient::payload_format() const {
  return impl_->options.payload_format;
}

bool StreamingRpcClient::keep_unrecognized_values() const {
  return impl_->options.keep_unrecognized_values;
}

StreamingRpcClient &
StreamingRpcClient::Use(std::shared_ptr<ClientInterceptor> interceptor) {
  if (interceptor) {
    std::lock_guard<std::mutex> lock(impl_->interceptor_mu);
    impl_->interceptors.push_back(std::move(interceptor));
  }
  return *this;
}

size_t StreamingRpcClient::active_session_count() const {
  size_t count = 0;
  std::lock_guard<std::mutex> lock(impl_->pool_mu);
  for (const auto &[origin, sc] : impl_->subchannels_by_origin) {
    std::lock_guard<std::mutex> sc_lock(sc->mu);
    for (const auto &c : sc->connections) {
      if (c->IsHealthyForNewStreams()) {
        count++;
      }
    }
  }
  return count;
}

RpcResult<void> StreamingRpcClient::Connect(const CallOptions &options) {
  if (impl_->init_error.has_value()) {
    return *impl_->init_error;
  }
  {
    std::lock_guard<std::mutex> lock(impl_->pool_mu);
    if (impl_->closed) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "StreamingRpcClient is closed");
    }
  }

  if (options.cancel_token.IsCancelled()) {
    return RpcError(RpcErrorCode::kCancelled,
                    options.cancel_token.reason().empty()
                        ? "Connect cancelled before start"
                        : options.cancel_token.reason());
  }
  if (options.parent_context.has_value() &&
      options.parent_context->cancel_token.IsCancelled()) {
    return RpcError(RpcErrorCode::kCancelled,
                    "Parent call context already cancelled");
  }

  absl::optional<absl::Time> effective_deadline = options.deadline;
  if (options.parent_context.has_value() &&
      options.parent_context->deadline.has_value()) {
    effective_deadline =
        effective_deadline.has_value()
            ? std::min(*effective_deadline, *options.parent_context->deadline)
            : options.parent_context->deadline;
  }
  const absl::optional<absl::Duration> effective_timeout =
      options.timeout.has_value() ? options.timeout
                                  : impl_->options.default_timeout;
  if (effective_timeout.has_value()) {
    const absl::Time d = absl::Now() + *effective_timeout;
    effective_deadline =
        effective_deadline.has_value() ? std::min(*effective_deadline, d) : d;
  }
  if (effective_deadline.has_value() && absl::Now() >= *effective_deadline) {
    return RpcError(RpcErrorCode::kDeadlineExceeded,
                    "Deadline exceeded before Connect()");
  }

  CancellationSource cancel_src;
  CancellationToken::Registration user_reg;
  CancellationToken::Registration parent_reg;
  if (options.cancel_token.HasState()) {
    CancellationToken ut = options.cancel_token;
    user_reg = CancellationToken::Registration(ut, [cancel_src, ut]() {
      cancel_src.Cancel(ut.reason().empty() ? "Connect cancelled"
                                            : ut.reason());
    });
  }
  if (options.parent_context.has_value() &&
      options.parent_context->cancel_token.HasState()) {
    CancellationToken pt = options.parent_context->cancel_token;
    parent_reg = CancellationToken::Registration(pt, [cancel_src, pt]() {
      cancel_src.Cancel(pt.reason().empty() ? "Parent context cancelled"
                                            : pt.reason());
    });
  }

  const bool wait_for_ready = options.wait_for_ready.has_value()
                                  ? *options.wait_for_ready
                                  : impl_->options.wait_for_ready;
  RpcResult<Impl::AcquiredSessionSlot> slot = impl_->AcquireSessionSlot(
      wait_for_ready, effective_deadline, cancel_src.token());
  if (!slot.ok()) {
    return std::move(slot).error();
  }
  slot->conn->ReleaseStreamSlot();
  return RpcResult<void>::Ok();
}

RpcResult<void> StreamingRpcClient::RefreshDns() {
  auto res = impl_->PerformDnsRefresh();
  if (!res.ok()) {
    return res.error();
  }
  return RpcResult<void>::Ok();
}

void StreamingRpcClient::Close() { impl_->Close(); }

RpcResult<ServingStatus>
StreamingRpcClient::CheckHealth(absl::string_view service,
                                const CallOptions &options) {
  RpcResult<std::string> raw =
      InvokeRemote(HealthCheckMethod(), std::string(service), options);
  if (!raw.ok()) {
    return std::move(raw).error();
  }
  return ParseServingStatus(*raw).value_or(ServingStatus::kUnknown);
}

ServerStreamingCall<ServingStatus>
StreamingRpcClient::WatchHealth(absl::string_view service,
                                const CallOptions &options) {
  const auto method = HealthWatchMethod();
  const MethodMetadata meta =
      MethodTraits<decltype(method)>::GetMetadata(method);
  const std::string req_payload =
      internal::SerializePayload(std::string(service), payload_format());
  RpcResult<std::shared_ptr<internal::RawClientStreamHandle>> handle =
      StartRawStream(meta, options, req_payload, /*close_send_initial=*/true);
  if (!handle.ok()) {
    return ServerStreamingCall<ServingStatus>(
        nullptr, keep_unrecognized_values(), std::move(handle).error());
  }
  return ServerStreamingCall<ServingStatus>(std::move(handle).value(),
                                            keep_unrecognized_values());
}

RpcResult<std::shared_ptr<internal::RawClientStreamHandle>>
StreamingRpcClient::StartRawStream(
    const MethodMetadata &method, const CallOptions &options,
    absl::optional<absl::string_view> initial_message,
    bool close_send_initial) {
  if (impl_->init_error.has_value()) {
    return *impl_->init_error;
  }
  {
    std::lock_guard<std::mutex> lock(impl_->pool_mu);
    if (impl_->closed) {
      return RpcError(RpcErrorCode::kFailedPrecondition,
                      "StreamingRpcClient is closed");
    }
  }

  // 1. Check upstream & explicit cancellation before starting.
  if (options.cancel_token.IsCancelled()) {
    return RpcError(RpcErrorCode::kCancelled,
                    options.cancel_token.reason().empty()
                        ? "Call cancelled before start"
                        : options.cancel_token.reason());
  }
  if (options.parent_context.has_value() &&
      options.parent_context->cancel_token.IsCancelled()) {
    return RpcError(RpcErrorCode::kCancelled,
                    "Parent call context already cancelled");
  }

  // 2. Compute effective deadline (`min(deadline, now + timeout,
  // parent_context.deadline)`).
  absl::optional<absl::Time> effective_deadline = options.deadline;
  if (options.parent_context.has_value() &&
      options.parent_context->deadline.has_value()) {
    effective_deadline =
        effective_deadline.has_value()
            ? std::min(*effective_deadline, *options.parent_context->deadline)
            : options.parent_context->deadline;
  }
  const absl::optional<absl::Duration> effective_timeout =
      options.timeout.has_value() ? options.timeout
                                  : impl_->options.default_timeout;
  if (effective_timeout.has_value()) {
    const absl::Time d = absl::Now() + *effective_timeout;
    effective_deadline =
        effective_deadline.has_value() ? std::min(*effective_deadline, d) : d;
  }
  if (effective_deadline.has_value() && absl::Now() >= *effective_deadline) {
    return RpcError(
        RpcErrorCode::kDeadlineExceeded,
        absl::StrCat("Deadline exceeded before calling ", method.name));
  }

  // 3. Combine cancellation tokens (`options.cancel_token`,
  // `parent_context.cancel_token`, and deadline scheduler).
  struct CombinedCancelHolder {
    CancellationSource src;
    CancellationToken::Registration user_reg;
    CancellationToken::Registration parent_reg;
  };
  auto cancel_holder = std::make_shared<CombinedCancelHolder>();
  if (options.cancel_token.HasState()) {
    CancellationSource s = cancel_holder->src;
    CancellationToken ut = options.cancel_token;
    cancel_holder->user_reg = CancellationToken::Registration(ut, [s, ut]() {
      s.Cancel(ut.reason().empty() ? "Call cancelled" : ut.reason());
    });
  }
  if (options.parent_context.has_value() &&
      options.parent_context->cancel_token.HasState()) {
    CancellationSource s = cancel_holder->src;
    CancellationToken pt = options.parent_context->cancel_token;
    cancel_holder->parent_reg = CancellationToken::Registration(pt, [s, pt]() {
      s.Cancel(pt.reason().empty() ? "Parent context cancelled" : pt.reason());
    });
  }

  // 4. Build outgoing headers.
  Headers merged_headers =
      impl_->options.default_headers.OverriddenWith(options.headers);

  ClientInterceptCall intercept_call;
  intercept_call.method = method;
  intercept_call.headers = std::move(merged_headers);
  intercept_call.deadline = effective_deadline;
  intercept_call.cancel_token = cancel_holder->src.token();
  intercept_call.request_compression = options.request_compression.has_value()
                                           ? *options.request_compression
                                           : impl_->options.request_compression;
  intercept_call.wait_for_ready = options.wait_for_ready.has_value()
                                      ? *options.wait_for_ready
                                      : impl_->options.wait_for_ready;
  intercept_call.payload_format = impl_->options.payload_format;

  // 5. Build terminal transport opener + client interceptor pipeline.
  std::vector<std::shared_ptr<ClientInterceptor>> interceptors_snapshot;
  {
    std::lock_guard<std::mutex> lock(impl_->interceptor_mu);
    interceptors_snapshot = impl_->interceptors;
  }

  ClientInterceptor::NextFn transport_open =
      [this, &options, initial_message, close_send_initial,
       cancel_holder](ClientInterceptCall &c)
      -> RpcResult<std::shared_ptr<RawClientStreamHandle>> {
    const auto out_codec = impl_->compression.Get(c.request_compression);
    if (!out_codec) {
      return RpcError(RpcErrorCode::kInvalidArgument,
                      absl::StrCat("Unknown request compression codec '",
                                   c.request_compression, "'"));
    }

    std::string initial_frame;
    if (initial_message.has_value()) {
      RpcResult<std::string> enc =
          EncodeEnvelopeFrame(*initial_message, out_codec.get(),
                              impl_->options.min_compression_bytes,
                              impl_->options.max_send_message_bytes);
      if (!enc.ok()) {
        return std::move(enc).error();
      }
      initial_frame = std::move(enc).value();
    }

    RpcResult<Impl::AcquiredSessionSlot> slot =
        impl_->AcquireSessionSlot(c.wait_for_ready, c.deadline, c.cancel_token);
    if (!slot.ok()) {
      return std::move(slot).error();
    }

    const ParsedEndpoint &ep = slot->subchannel->endpoint;
    const std::string prefix = ep.base_path == "/" ? "" : ep.base_path;
    const std::string req_path = absl::StrCat(
        prefix, "/", skir::service::EncodeUrlQueryComponent(c.method.name), ":",
        c.method.number);

    Headers final_hdrs = c.headers;
    if (c.deadline.has_value() && !final_hdrs.Has("skir-timeout")) {
      const absl::Duration rem = *c.deadline - absl::Now();
      if (rem <= absl::ZeroDuration()) {
        slot->conn->ReleaseStreamSlot();
        return RpcError(RpcErrorCode::kDeadlineExceeded,
                        "Deadline expired while acquiring session");
      }
      final_hdrs.Set("skir-timeout", FormatTimeoutHeader(rem));
    }

    auto st = std::make_shared<H2ClientStreamState>();
    st->scheme = ep.is_secure ? "https" : "http";
    st->authority = slot->subchannel->authority_hdr;
    st->path = req_path;
    st->content_type = (c.payload_format == PayloadFormat::kJson)
                           ? "application/skir; format=json"
                           : std::string(kContentTypeSkir);
    st->accept_encoding = impl_->compression.AcceptEncodingHeaderValue();
    st->outgoing_headers = std::move(final_hdrs);
    st->outbound_codec = out_codec;
    st->min_compression_bytes = impl_->options.min_compression_bytes;
    st->max_send_message_bytes = impl_->options.max_send_message_bytes;
    st->max_receive_message_bytes = impl_->options.max_receive_message_bytes;
    st->compression_registry = &impl_->compression;
    st->on_headers_cb = options.on_headers;
    st->on_trailers_cb = options.on_trailers;

    if (!initial_frame.empty()) {
      st->outbound_chunks.push_back(std::move(initial_frame));
    }
    if (close_send_initial) {
      st->outbound_eof = true;
    }

    std::shared_ptr<ClientDeadlineScheduler::Handle> dl_handle;
    if (c.deadline.has_value()) {
      CancellationSource s = cancel_holder->src;
      dl_handle = impl_->deadlines.Schedule(
          *c.deadline, [s]() { s.Cancel("Deadline exceeded"); });
    }

    RpcResult<int32_t> sid = slot->conn->OpenStream(st);
    if (!sid.ok()) {
      if (dl_handle) {
        dl_handle->active.store(false);
      }
      slot->conn->ReleaseStreamSlot();
      return std::move(sid).error();
    }

    // Keep `cancel_holder` alive for the lifetime of the returned stream handle
    // by capturing it inside a custom `shared_ptr` aliasing wrapper.
    auto raw_handle = std::make_shared<ClientStreamHandleImpl>(
        slot->conn, st, cancel_holder->src.token(), dl_handle);
    struct LifetimeBundle {
      std::shared_ptr<ClientStreamHandleImpl> handle;
      std::shared_ptr<CombinedCancelHolder> cancel_holder;
    };
    auto bundle = std::make_shared<LifetimeBundle>(
        LifetimeBundle{raw_handle, cancel_holder});
    return std::shared_ptr<RawClientStreamHandle>(bundle, bundle->handle.get());
  };

  ClientInterceptor::NextFn pipeline = std::move(transport_open);
  for (auto it = interceptors_snapshot.rbegin();
       it != interceptors_snapshot.rend(); ++it) {
    const auto &ic = *it;
    ClientInterceptor::NextFn downstream = std::move(pipeline);
    pipeline = [ic, downstream = std::move(downstream)](ClientInterceptCall &c)
        -> RpcResult<std::shared_ptr<RawClientStreamHandle>> {
      return ic->Intercept(c, downstream);
    };
  }

  return pipeline(intercept_call);
}

RpcResult<std::string>
StreamingRpcClient::InvokeUnaryRaw(const MethodMetadata &method,
                                   absl::string_view request_payload,
                                   const CallOptions &options) {
  const RetryPolicy *policy = options.retry_policy.has_value()
                                  ? &(*options.retry_policy)
                                  : (impl_->options.retry_policy.has_value()
                                         ? &(*impl_->options.retry_policy)
                                         : nullptr);
  const int max_attempts = (policy != nullptr && policy->max_attempts > 1 &&
                            (!policy->idempotent_only || options.idempotent))
                               ? policy->max_attempts
                               : 1;

  // Pin a single deadline across all retry attempts if relative `timeout` is
  // set.
  CallOptions attempt_opts = options;
  if (!attempt_opts.deadline.has_value()) {
    const auto eff_to = attempt_opts.timeout.has_value()
                            ? attempt_opts.timeout
                            : impl_->options.default_timeout;
    if (eff_to.has_value()) {
      attempt_opts.deadline = absl::Now() + *eff_to;
      attempt_opts.timeout = absl::nullopt;
    }
  }
  if (attempt_opts.parent_context.has_value() &&
      attempt_opts.parent_context->deadline.has_value()) {
    attempt_opts.deadline =
        attempt_opts.deadline.has_value()
            ? std::min(*attempt_opts.deadline,
                       *attempt_opts.parent_context->deadline)
            : attempt_opts.parent_context->deadline;
  }

  absl::Duration current_backoff =
      policy != nullptr
          ? std::max(absl::Milliseconds(1), policy->initial_backoff)
          : absl::Milliseconds(1);
  thread_local std::mt19937 rng(std::random_device{}());

  for (int attempt = 1; attempt <= max_attempts; ++attempt) {
    RpcResult<std::shared_ptr<RawClientStreamHandle>> stream =
        StartRawStream(method, attempt_opts, request_payload,
                       /*close_send_initial=*/true);
    RpcError attempt_err(RpcErrorCode::kInternal, "Unknown error");
    if (!stream.ok()) {
      attempt_err = std::move(stream).error();
    } else {
      auto &handle = stream.value();
      RpcResult<absl::optional<std::string>> first = handle->NextMessage();
      if (!first.ok()) {
        attempt_err = std::move(first).error();
      } else if (!first.value().has_value()) {
        attempt_err =
            RpcError(RpcErrorCode::kInternal,
                     absl::StrCat("Unary method '", method.name,
                                  "' completed without a response message"));
      } else {
        std::string value = std::move(**first);
        // Drain terminal `0x02` End-Of-Stream frame to confirm OK status and
        // fire `on_trailers`.
        RpcResult<absl::optional<std::string>> eos = handle->NextMessage();
        if (!eos.ok()) {
          attempt_err = std::move(eos).error();
        } else if (eos.value().has_value()) {
          handle->Cancel("Multiple responses received for unary RPC");
          return RpcError(RpcErrorCode::kInternal,
                          absl::StrCat("Unary method '", method.name,
                                       "' returned multiple responses"));
        } else {
          return value;
        }
      }
    }

    if (attempt >= max_attempts || policy == nullptr ||
        !policy->retryable_codes.contains(attempt_err.code()) ||
        attempt_opts.cancel_token.IsCancelled() ||
        (attempt_opts.parent_context.has_value() &&
         attempt_opts.parent_context->cancel_token.IsCancelled())) {
      return attempt_err;
    }

    const double clamped_jitter = std::min(1.0, std::max(0.0, policy->jitter));
    double factor = 1.0;
    if (clamped_jitter > 0.0) {
      std::uniform_real_distribution<double> dist(1.0 - clamped_jitter,
                                                  1.0 + clamped_jitter);
      factor = dist(rng);
    }
    const absl::Duration sleep_dur = current_backoff * factor;
    RpcResult<void> sl = SleepInterruptible(
        sleep_dur, attempt_opts.cancel_token, attempt_opts.deadline);
    if (!sl.ok()) {
      return attempt_err;
    }
    if (attempt_opts.parent_context.has_value() &&
        attempt_opts.parent_context->cancel_token.IsCancelled()) {
      return RpcError(RpcErrorCode::kCancelled, "Parent context cancelled");
    }

    const double mult = std::max(1.0, policy->backoff_multiplier);
    current_backoff = std::min(policy->max_backoff, current_backoff * mult);
  }

  return RpcError(RpcErrorCode::kInternal, "Unreachable retry exit");
}

} // namespace rpc
} // namespace skir
