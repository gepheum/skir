#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "absl/container/flat_hash_map.h"
#include "absl/strings/str_cat.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"
#include "gtest/gtest.h"
#include "httplib.h"
#include "skir.h"
#include "skir_rpc.h"
#include "skirout/service.h"
#include "skirout/user.h"

namespace {

using namespace skir::rpc;

struct TestAuth {
  std::string caller;
};

struct TestWatcherQueue {
  std::mutex mu;
  std::condition_variable cv;
  std::deque<skirout_service::UserAddedEvent> events;
  bool closed = false;
};

class TestUserStore {
 public:
  RpcResult<size_t> Add(const skirout_user::User& user) {
    if (user.user_id <= 0) {
      return RpcError(RpcErrorCode::kInvalidArgument,
                      absl::StrCat("Invalid user_id: ", user.user_id))
          .WithDetail(skir::ToDenseJson(skirout_service::InvalidUserDetail{
              .field = "user_id",
              .reason = "user_id must be a positive integer",
          }));
    }
    size_t total = 0;
    std::vector<std::shared_ptr<TestWatcherQueue>> watchers_copy;
    {
      std::lock_guard<std::mutex> lock(mu_);
      users_[user.user_id] = user;
      total = users_.size();
      watchers_copy = watchers_;
    }
    skirout_service::UserAddedEvent ev;
    ev.user = user;
    ev.added_at = absl::Now();
    for (const auto& w : watchers_copy) {
      std::lock_guard<std::mutex> wlock(w->mu);
      if (!w->closed) {
        w->events.push_back(ev);
        w->cv.notify_one();
      }
    }
    return total;
  }

  absl::optional<skirout_user::User> Get(int64_t id) {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = users_.find(id);
    if (it == users_.end()) return absl::nullopt;
    return it->second;
  }

  std::shared_ptr<TestWatcherQueue> Subscribe() {
    auto q = std::make_shared<TestWatcherQueue>();
    std::lock_guard<std::mutex> lock(mu_);
    watchers_.push_back(q);
    return q;
  }

  void Unsubscribe(const std::shared_ptr<TestWatcherQueue>& q) {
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
  std::vector<std::shared_ptr<TestWatcherQueue>> watchers_;
};

class EmbeddedServiceImpl {
 public:
  using methods =
      std::tuple<skirout_service::GetUser, skirout_service::AddUser>;

  absl::StatusOr<skirout_service::GetUserResponse> operator()(
      skirout_service::GetUser, skirout_service::GetUserRequest req,
      const skir::service::HttpHeaders&) {
    skirout_service::GetUserResponse resp;
    resp.user = store_.Get(req.user_id);
    return resp;
  }

  absl::StatusOr<skirout_service::AddUserResponse> operator()(
      skirout_service::AddUser, skirout_service::AddUserRequest req,
      const skir::service::HttpHeaders&) {
    auto res = store_.Add(req.user);
    if (!res.ok()) {
      return absl::InvalidArgumentError(res.error().message());
    }
    return skirout_service::AddUserResponse{};
  }

 private:
  TestUserStore store_;
};

TEST(RpcE2ETest, EmbeddedServiceWithSimpleRpcClient) {
  httplib::Server server;
  auto impl = std::make_shared<EmbeddedServiceImpl>();
  skir::service::InstallServiceOnHttplibServer(server, "/myapi", impl);

  int port = server.bind_to_any_port("127.0.0.1");
  ASSERT_GT(port, 0);
  std::thread server_thread([&server] { server.listen_after_bind(); });

  skir::service::SimpleRpcClient client(
      absl::StrCat("http://127.0.0.1:", port, "/myapi"));

  skirout_service::AddUserRequest add_req;
  add_req.user = skirout_user::k_tarzan();
  auto add_res = client.InvokeRemote(skirout_service::AddUser{}, add_req);
  ASSERT_TRUE(add_res.ok()) << add_res.error().message();

  skirout_service::GetUserRequest get_req;
  get_req.user_id = skirout_user::k_tarzan().user_id;
  auto get_res = client.InvokeRemote(skirout_service::GetUser{}, get_req);
  ASSERT_TRUE(get_res.ok()) << get_res.error().message();
  ASSERT_TRUE(get_res->user.has_value());
  EXPECT_EQ(get_res->user->name, "Tarzan");

  server.stop();
  server_thread.join();
}

TEST(RpcE2ETest, StandaloneRpcServerEndToEnd) {
  TestUserStore store;

  RpcServerOptions<TestAuth> opts;
  opts.base_path = "/myapi";
  opts.response_compression = "gzip";
  opts.auth_extractor = [](const Headers& headers) -> RpcResult<TestAuth> {
    absl::string_view caller = headers.GetFirst("x-client-name");
    return TestAuth{caller.empty() ? "anonymous" : std::string(caller)};
  };

  RpcServer<TestAuth> server(std::move(opts));
  server.SetHealthStatus("users", ServingStatus::kServing);

  server.AddMethod(skirout_service::AddUser{},
                   [&store](const skirout_service::AddUserRequest& req,
                            ServerCallContext<TestAuth>& ctx)
                       -> RpcResult<skirout_service::AddUserResponse> {
                     auto total = store.Add(req.user);
                     if (!total.ok()) return total.error();
                     ctx.response_headers.Set("x-handled-by", "rpc-server");
                     ctx.response_trailers.Set("x-total-users",
                                               absl::StrCat(*total));
                     return skirout_service::AddUserResponse{};
                   });

  server.AddMethod(skirout_service::GetUser{},
                   [&store](const skirout_service::GetUserRequest& req,
                            ServerCallContext<TestAuth>& ctx)
                       -> RpcResult<skirout_service::GetUserResponse> {
                     ctx.response_headers.Set("x-handled-by", "rpc-server");
                     skirout_service::GetUserResponse resp;
                     resp.user = store.Get(req.user_id);
                     return resp;
                   });

  server.AddResponseStreamingMethod(
      skirout_service::WatchUsers{},
      [&store](const skirout_service::WatchUsersRequest&,
               ResponseStreamWriter<skirout_service::UserAddedEvent>& writer,
               ServerCallContext<TestAuth>& ctx) -> RpcResult<void> {
        ctx.response_headers.Set("x-stream-mode", "live");
        ctx.FlushResponseHeaders();
        auto queue = store.Subscribe();
        struct Unsub {
          TestUserStore* s;
          std::shared_ptr<TestWatcherQueue> q;
          ~Unsub() { s->Unsubscribe(q); }
        } guard{&store, queue};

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

  server.AddRequestStreamingMethod(
      skirout_service::BatchAddUsers{},
      [&store](RequestStreamReader<skirout_user::User>& reader,
               ServerCallContext<TestAuth>&)
          -> RpcResult<skirout_service::BatchAddUsersSummary> {
        std::vector<int64_t> ids;
        for (;;) {
          auto next = reader.Next();
          if (!next.ok()) return next.error();
          if (!next->has_value()) break;
          auto res = store.Add(**next);
          if (!res.ok()) return res.error();
          ids.push_back((*next)->user_id);
        }
        skirout_service::BatchAddUsersSummary summary;
        summary.added_count = static_cast<int32_t>(ids.size());
        summary.user_ids = std::move(ids);
        return summary;
      });

  server.AddBidiStreamingMethod(
      skirout_service::SupportChat{},
      [](RequestStreamReader<skirout_service::ChatMessage>& reader,
         ResponseStreamWriter<skirout_service::ChatMessage>& writer,
         ServerCallContext<TestAuth>& ctx) -> RpcResult<void> {
        skirout_service::ChatMessage welcome;
        welcome.sender = "bot";
        welcome.text = absl::StrCat("Welcome ", ctx.auth.caller);
        RpcResult<void> w = writer.Write(welcome);
        if (!w.ok()) return w;

        for (;;) {
          auto msg = reader.Next();
          if (!msg.ok()) return msg.error();
          if (!msg->has_value()) break;
          skirout_service::ChatMessage reply;
          reply.sender = "bot";
          reply.text = absl::StrCat("Echo: ", (*msg)->text);
          w = writer.Write(reply);
          if (!w.ok()) return w;
        }
        return RpcResult<void>::Ok();
      });

  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  // 1. StreamingRpcClient
  StreamingRpcClientOptions client_opts;
  client_opts.default_headers = Headers{{"x-client-name", "test-h2"}};
  client_opts.request_compression = "gzip";
  client_opts.default_timeout = absl::Seconds(5);

  StreamingRpcClient client(server.url(), std::move(client_opts));

  // Health check
  auto health = client.CheckHealth("users");
  ASSERT_TRUE(health.ok()) << health.error().message();
  EXPECT_EQ(*health, ServingStatus::kServing);

  // Unary AddUser + GetUser with headers & trailers
  std::string got_header;
  std::string got_trailer;
  CallOptions call_opts;
  call_opts.on_headers = [&](const Headers& h) {
    got_header = std::string(h.GetFirst("x-handled-by"));
  };
  call_opts.on_trailers = [&](const Headers& t) {
    got_trailer = std::string(t.GetFirst("x-total-users"));
  };

  skirout_service::AddUserRequest add_req;
  add_req.user = skirout_user::k_tarzan();
  auto add_res =
      client.InvokeRemote(skirout_service::AddUser{}, add_req, call_opts);
  ASSERT_TRUE(add_res.ok()) << add_res.error().message();
  EXPECT_EQ(got_header, "rpc-server");
  EXPECT_EQ(got_trailer, "1");

  skirout_service::GetUserRequest get_req;
  get_req.user_id = skirout_user::k_tarzan().user_id;
  auto get_res = client.InvokeRemote(skirout_service::GetUser{}, get_req);
  ASSERT_TRUE(get_res.ok());
  ASSERT_TRUE(get_res->user.has_value());
  EXPECT_EQ(get_res->user->name, "Tarzan");

  // Structured RpcError + InvalidUserDetail
  skirout_service::AddUserRequest bad_req;
  bad_req.user.user_id = 0;
  bad_req.user.name = "Bad";
  auto bad_res = client.InvokeRemote(skirout_service::AddUser{}, bad_req);
  ASSERT_FALSE(bad_res.ok());
  EXPECT_EQ(bad_res.error().code(), RpcErrorCode::kInvalidArgument);
  auto detail = skir::Parse<skirout_service::InvalidUserDetail>(
      bad_res.error().detail(), skir::UnrecognizedValuesPolicy::kKeep);
  ASSERT_TRUE(detail.ok()) << detail.status();
  EXPECT_EQ(detail->field, "user_id");

  // Request-streaming BatchAddUsers
  {
    auto upload = client.OpenStream(skirout_service::BatchAddUsers{});
    ASSERT_TRUE(upload.Write({.name = "Jane", .user_id = 10}).ok());
    ASSERT_TRUE(upload.Write({.name = "Kala", .user_id = 11}).ok());
    auto summary = upload.Finish();
    ASSERT_TRUE(summary.ok()) << summary.error().message();
    EXPECT_EQ(summary->added_count, 2);
    EXPECT_EQ(summary->user_ids, (std::vector<int64_t>{10, 11}));
  }

  // Response-streaming WatchUsers
  {
    skirout_service::WatchUsersRequest watch_req;
    watch_req.include_existing = false;
    auto watch = client.InvokeRemote(skirout_service::WatchUsers{}, watch_req);
    ASSERT_TRUE(watch.Headers().ok());

    std::thread inserter([&client] {
      skirout_service::AddUserRequest live_req;
      live_req.user.user_id = 99;
      live_req.user.name = "Tantor";
      (void)client.InvokeRemote(skirout_service::AddUser{}, live_req);
    });

    auto ev = watch.Next();
    ASSERT_TRUE(ev.ok()) << ev.error().message();
    ASSERT_TRUE(ev->has_value());
    EXPECT_EQ((*ev)->user.user_id, 99);
    EXPECT_EQ((*ev)->user.name, "Tantor");
    inserter.join();
  }

  // Bidi-streaming SupportChat
  {
    auto chat = client.OpenStream(skirout_service::SupportChat{});
    auto welcome = chat.Next();
    ASSERT_TRUE(welcome.ok() && welcome->has_value());
    EXPECT_EQ((*welcome)->text, "Welcome test-h2");

    ASSERT_TRUE(chat.Write({.sender = "alice", .text = "hello"}).ok());
    auto echo = chat.Next();
    ASSERT_TRUE(echo.ok() && echo->has_value());
    EXPECT_EQ((*echo)->text, "Echo: hello");

    ASSERT_TRUE(chat.CloseSend().ok());
    auto eof = chat.Next();
    ASSERT_TRUE(eof.ok());
    EXPECT_FALSE(eof->has_value());
  }

  // 2. HTTP/1.1 SimpleRpcClient interoperability against standalone RpcServer
  skir::service::SimpleRpcClient h1_client(server.url());
  skirout_service::GetUserRequest h1_req;
  h1_req.user_id = 99;
  auto h1_res = h1_client.InvokeRemote(skirout_service::GetUser{}, h1_req);
  ASSERT_TRUE(h1_res.ok()) << h1_res.error().message();
  ASSERT_TRUE(h1_res->user.has_value());
  EXPECT_EQ(h1_res->user->name, "Tantor");

  client.Close();
  server.Shutdown(absl::Seconds(5));
}

}  // namespace
