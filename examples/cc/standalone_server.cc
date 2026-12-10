// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir-cc-rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient`).
//
// Demonstrates:
//   1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
//      typed `RpcError` validation details (`InvalidUserDetail`)
//   2. Response-streaming RPC (`WatchUsers`) pushing live user-creation events
//      until the client cancels (`ctx.cancel_token`)
//   3. Request-streaming RPC (`BatchAddUsers`) consuming a stream of `User`s
//   4. Full-duplex bidirectional-streaming RPC (`SupportChat`)
//   5. Auth header extraction (`auth_extractor`), server interceptors, gzip
//      compression, health status (`users`), Skir Studio (`/myapi?studio`),
//      and HTTP/1.1 client compatibility on the same port.
//
// Run with:
//   ./build/standalone_server
//
// Then in another terminal try either:
//   ./build/streaming_client  # `StreamingRpcClient` (HTTP/2, all 4 modes)
//   ./build/service_client    # `SimpleRpcClient` (HTTP/1.1 client)

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstdint>
#include <deque>
#include <iostream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "absl/container/flat_hash_map.h"
#include "absl/strings/str_cat.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "skir_rpc.h"
#include "skirout/service.h"
#include "skirout/user.h"

namespace {

using namespace skir::rpc;

std::atomic<bool> g_stop_requested{false};

void HandleSignal(int) { g_stop_requested.store(true); }

struct AuthContext {
  std::string caller_name;
};

struct WatcherQueue {
  std::mutex mu;
  std::condition_variable cv;
  std::deque<skirout_service::UserAddedEvent> events;
  bool closed = false;
};

class UserStore {
 public:
  RpcResult<size_t> AddUser(const skirout_user::User& user) {
    if (user.user_id <= 0) {
      return RpcError(RpcErrorCode::kInvalidArgument,
                      absl::StrCat("Invalid user_id: ", user.user_id))
          .WithDetail<skirout_service::InvalidUserDetail>(
              skirout_service::InvalidUserDetail{
                  .field = "user_id",
                  .reason = "user_id must be a positive integer",
              });
    }

    size_t total = 0;
    std::vector<std::shared_ptr<WatcherQueue>> watchers_copy;
    {
      std::lock_guard<std::mutex> lock(mu_);
      users_[user.user_id] = user;
      total = users_.size();
      watchers_copy = watchers_;
    }

    skirout_service::UserAddedEvent event;
    event.user = user;
    event.added_at = absl::Now();
    for (const auto& w : watchers_copy) {
      std::lock_guard<std::mutex> wlock(w->mu);
      if (!w->closed) {
        w->events.push_back(event);
        w->cv.notify_one();
      }
    }
    return total;
  }

  absl::optional<skirout_user::User> GetUser(int64_t user_id) {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = users_.find(user_id);
    if (it == users_.end()) return absl::nullopt;
    return it->second;
  }

  size_t Count() {
    std::lock_guard<std::mutex> lock(mu_);
    return users_.size();
  }

  std::pair<std::vector<skirout_user::User>, std::shared_ptr<WatcherQueue>>
  Subscribe(bool include_existing) {
    auto q = std::make_shared<WatcherQueue>();
    std::vector<skirout_user::User> existing;
    std::lock_guard<std::mutex> lock(mu_);
    if (include_existing) {
      existing.reserve(users_.size());
      for (const auto& kv : users_) {
        existing.push_back(kv.second);
      }
    }
    watchers_.push_back(q);
    return {std::move(existing), std::move(q)};
  }

  void Unsubscribe(const std::shared_ptr<WatcherQueue>& q) {
    {
      std::lock_guard<std::mutex> wlock(q->mu);
      q->closed = true;
      q->cv.notify_all();
    }
    std::lock_guard<std::mutex> lock(mu_);
    watchers_.erase(std::remove(watchers_.begin(), watchers_.end(), q),
                    watchers_.end());
  }

 private:
  std::mutex mu_;
  absl::flat_hash_map<int64_t, skirout_user::User> users_;
  std::vector<std::shared_ptr<WatcherQueue>> watchers_;
};

}  // namespace

int main() {
  std::signal(SIGINT, HandleSignal);
  std::signal(SIGTERM, HandleSignal);

  UserStore store;

  RpcServerOptions<AuthContext> opts;
  opts.base_path = "/myapi";
  opts.response_compression = "gzip";
  opts.auth_extractor = [](const Headers& headers) -> RpcResult<AuthContext> {
    absl::string_view caller = headers.GetFirst("x-client-name");
    return AuthContext{caller.empty() ? "anonymous" : std::string(caller)};
  };

  RpcServer<AuthContext> server(std::move(opts));

  // Unified logging interceptor wrapping both unary and streaming RPCs.
  server.Use(
      [](ServerCallContext<AuthContext>& ctx, InterceptedServerReader& reader,
         InterceptedServerWriter& writer, const auto& next) -> RpcResult<void> {
        const absl::Time start = absl::Now();
        RpcResult<void> res = next(ctx, reader, writer);
        const double ms = absl::ToDoubleMilliseconds(absl::Now() - start);
        std::cout << "[" << ctx.protocol << "] " << ctx.method_name()
                  << " from '" << ctx.auth.caller_name << "' finished in " << ms
                  << "ms\n";
        return res;
      });

  // Report service-specific health (`CheckHealth("users")`,
  // `/myapi/healthz?service=users`).
  server.SetHealthStatus("users", ServingStatus::kServing);

  // 1. Unary: AddUser
  server.AddMethod(skirout_service::AddUser{},
                   [&store](const skirout_service::AddUserRequest& req,
                            ServerCallContext<AuthContext>& ctx)
                       -> RpcResult<skirout_service::AddUserResponse> {
                     auto total = store.AddUser(req.user);
                     if (!total.ok()) return total.error();
                     ctx.response_headers.Set("x-handled-by", "rpc-server");
                     ctx.response_trailers.Set("x-total-users",
                                               absl::StrCat(*total));
                     return skirout_service::AddUserResponse{};
                   });

  // 2. Unary: GetUser
  server.AddMethod(skirout_service::GetUser{},
                   [&store](const skirout_service::GetUserRequest& req,
                            ServerCallContext<AuthContext>& ctx)
                       -> RpcResult<skirout_service::GetUserResponse> {
                     ctx.response_headers.Set("x-handled-by", "rpc-server");
                     skirout_service::GetUserResponse resp;
                     resp.user = store.GetUser(req.user_id);
                     return resp;
                   });

  // 3. Response-streaming: WatchUsers
  server.AddResponseStreamingMethod(
      skirout_service::WatchUsers{},
      [&store](const skirout_service::WatchUsersRequest& req,
               ResponseStreamWriter<skirout_service::UserAddedEvent>& writer,
               ServerCallContext<AuthContext>& ctx) -> RpcResult<void> {
        ctx.response_headers.Set("x-stream-mode", "live");
        ctx.FlushResponseHeaders();

        auto sub = store.Subscribe(req.include_existing);
        const auto& existing = sub.first;
        auto queue = sub.second;
        struct UnsubGuard {
          UserStore* s;
          std::shared_ptr<WatcherQueue> q;
          ~UnsubGuard() { s->Unsubscribe(q); }
        } guard{&store, queue};

        for (const auto& u : existing) {
          skirout_service::UserAddedEvent ev;
          ev.user = u;
          ev.added_at = absl::Now();
          RpcResult<void> w = writer.Write(ev);
          if (!w.ok()) return w;
        }

        while (!ctx.cancel_token.IsCancelled()) {
          skirout_service::UserAddedEvent ev;
          {
            std::unique_lock<std::mutex> lock(queue->mu);
            queue->cv.wait_for(lock, std::chrono::milliseconds(50), [&] {
              return !queue->events.empty() || queue->closed ||
                     ctx.cancel_token.IsCancelled();
            });
            if (ctx.cancel_token.IsCancelled() || queue->closed) break;
            if (queue->events.empty()) continue;
            ev = std::move(queue->events.front());
            queue->events.pop_front();
          }
          RpcResult<void> w = writer.Write(ev);
          if (!w.ok()) return w;
        }
        return RpcResult<void>::Ok();
      });

  // 4. Request-streaming: BatchAddUsers
  server.AddRequestStreamingMethod(
      skirout_service::BatchAddUsers{},
      [&store](RequestStreamReader<skirout_user::User>& reader,
               ServerCallContext<AuthContext>& ctx)
          -> RpcResult<skirout_service::BatchAddUsersSummary> {
        std::vector<int64_t> added_ids;
        for (;;) {
          auto next = reader.Next();
          if (!next.ok()) return next.error();
          if (!next->has_value()) break;
          auto total = store.AddUser(**next);
          if (!total.ok()) return total.error();
          added_ids.push_back((*next)->user_id);
        }
        ctx.response_trailers.Set("x-total-users", absl::StrCat(store.Count()));
        skirout_service::BatchAddUsersSummary summary;
        summary.added_count = static_cast<int32_t>(added_ids.size());
        summary.user_ids = std::move(added_ids);
        return summary;
      });

  // 5. Full-duplex bidirectional streaming: SupportChat
  server.AddBidiStreamingMethod(
      skirout_service::SupportChat{},
      [&store](RequestStreamReader<skirout_service::ChatMessage>& reader,
               ResponseStreamWriter<skirout_service::ChatMessage>& writer,
               ServerCallContext<AuthContext>& ctx) -> RpcResult<void> {
        skirout_service::ChatMessage welcome;
        welcome.sender = "bot";
        welcome.text =
            absl::StrCat("Welcome ", ctx.auth.caller_name, "! How can I help?");
        RpcResult<void> w = writer.Write(welcome);
        if (!w.ok()) return w;

        for (;;) {
          auto msg = reader.Next();
          if (!msg.ok()) return msg.error();
          if (!msg->has_value()) break;
          skirout_service::ChatMessage reply;
          reply.sender = "bot";
          reply.text =
              absl::StrCat("Echo to ", (*msg)->sender, ": \"", (*msg)->text,
                           "\" (currently ", store.Count(), " users stored)");
          w = writer.Write(reply);
          if (!w.ok()) return w;
        }
        return RpcResult<void>::Ok();
      });

  absl::Status started = server.Start("127.0.0.1", 8787);
  if (!started.ok()) {
    std::cerr << "Failed to start server: " << started.message() << "\n";
    return 1;
  }

  std::cout << "SkirRPC standalone server listening at " << server.url() << "\n"
            << "  - Skir Studio:  " << server.url() << "?studio\n"
            << "  - Method list:  " << server.url() << "?list\n"
            << "  - Health probe: " << server.url()
            << "/healthz?service=users\n";

  while (!g_stop_requested.load()) {
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
  }

  std::cout << "\nDraining active RPCs and shutting down...\n";
  server.Shutdown(absl::Seconds(10));
  return 0;
}
