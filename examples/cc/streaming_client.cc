// C++ HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir-cc-rpc`).
//
// Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection:
//   1. Built-in health check (`CheckHealth`)
//   2. Unary RPCs (`AddUser`, `GetUser`) with response headers & trailers
//   3. Structured `RpcError` handling + JSON `InvalidUserDetail` decoding
//   4. Request-streaming RPC (`BatchAddUsers`)
//   5. Real-time response-streaming RPC (`WatchUsers`) with automatic RAII
//   cancellation
//   6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
//
// Prerequisite — start the standalone server in another terminal:
//   ./build/standalone_server
//
// Then run:
//   ./build/streaming_client

#include <iostream>
#include <string>
#include <thread>
#include <vector>

#include "absl/strings/str_join.h"
#include "absl/time/time.h"
#include "skir_rpc.h"
#include "skirout/service.h"
#include "skirout/user.h"

int main() {
  using namespace skir::rpc;

  StreamingRpcClientOptions opts;
  opts.default_headers = Headers{{"x-client-name", "cc-h2-client"}};
  opts.request_compression = "gzip";
  opts.default_timeout = absl::Seconds(5);

  StreamingRpcClient client("http://127.0.0.1:8787/myapi", std::move(opts));

  // 1. Built-in health check.
  RpcResult<ServingStatus> health = client.CheckHealth("users");
  if (!health.ok()) {
    std::cerr << "CheckHealth failed: " << health.error().message() << "\n";
    return 1;
  }
  std::cout << "1. Health status of 'users': " << ServingStatusToString(*health)
            << "\n";

  // 2. Unary RPCs with response headers & trailers.
  std::string total_users_trailer = "?";
  CallOptions unary_opts;
  unary_opts.on_headers = [](const Headers& h) {
    std::cout << "2. AddUser handled by: " << h.GetFirst("x-handled-by")
              << "\n";
  };
  unary_opts.on_trailers = [&](const Headers& t) {
    total_users_trailer = std::string(t.GetFirst("x-total-users"));
  };

  skirout_service::AddUserRequest add_tarzan;
  add_tarzan.user = skirout_user::k_tarzan();
  auto add_res =
      client.InvokeRemote(skirout_service::AddUser{}, add_tarzan, unary_opts);
  if (!add_res.ok()) {
    std::cerr << "AddUser failed: " << add_res.error().message() << "\n";
    return 1;
  }

  skirout_service::GetUserRequest get_tarzan;
  get_tarzan.user_id = skirout_user::k_tarzan().user_id;
  auto fetched = client.InvokeRemote(skirout_service::GetUser{}, get_tarzan);
  if (!fetched.ok()) {
    std::cerr << "GetUser failed: " << fetched.error().message() << "\n";
    return 1;
  }
  if (fetched->user.has_value()) {
    std::cout << "   Retrieved user: " << fetched->user->name
              << " (total users trailer: " << total_users_trailer << ")\n";
  }

  // 3. Structured `RpcError` with JSON `InvalidUserDetail` payload.
  skirout_service::AddUserRequest invalid_req;
  invalid_req.user.user_id = 0;
  invalid_req.user.name = "Invalid";
  auto invalid_res =
      client.InvokeRemote(skirout_service::AddUser{}, invalid_req);
  if (!invalid_res.ok() &&
      invalid_res.error().code() == RpcErrorCode::kInvalidArgument) {
    absl::optional<skirout_service::InvalidUserDetail> detail;
    if (!invalid_res.error().detail().empty()) {
      auto parsed = skir::Parse<skirout_service::InvalidUserDetail>(
          invalid_res.error().detail(), skir::UnrecognizedValuesPolicy::kKeep);
      if (parsed.ok()) {
        detail = *parsed;
      }
    }
    std::cout << "3. Caught expected "
              << RpcErrorCodeToString(invalid_res.error().code()) << ": \""
              << invalid_res.error().message() << "\" -> detail: "
              << (detail.has_value() ? ("field='" + detail->field +
                                        "', reason='" + detail->reason + "'")
                                     : "<none>")
              << "\n";
  } else {
    std::cerr << "Expected invalid_argument error!\n";
    return 1;
  }

  // 4. Request-streaming RPC (`BatchAddUsers`).
  {
    auto upload = client.OpenStream(skirout_service::BatchAddUsers{});
    for (const auto& u : std::vector<skirout_user::User>{
             {.name = "Jane Porter", .user_id = 10},
             {.name = "Professor Porter", .user_id = 11},
             {.name = "Kala", .user_id = 12},
         }) {
      auto w = upload.Write(u);
      if (!w.ok()) {
        std::cerr << "BatchAddUsers write failed: " << w.error().message()
                  << "\n";
        return 1;
      }
    }
    auto summary = upload.Finish();
    if (!summary.ok()) {
      std::cerr << "BatchAddUsers failed: " << summary.error().message()
                << "\n";
      return 1;
    }
    std::cout << "4. BatchAddUsers: added " << summary->added_count
              << " users (" << absl::StrJoin(summary->user_ids, ", ") << ")\n";
  }

  // 5. Response-streaming RPC (`WatchUsers`).
  {
    skirout_service::WatchUsersRequest watch_req;
    watch_req.include_existing = false;
    auto watch = client.InvokeRemote(skirout_service::WatchUsers{}, watch_req);
    auto hdrs = watch.Headers();
    if (!hdrs.ok()) {
      std::cerr << "WatchUsers headers failed: " << hdrs.error().message()
                << "\n";
      return 1;
    }

    std::thread inserter([&client] {
      skirout_service::AddUserRequest live_req;
      live_req.user.user_id = 99;
      live_req.user.name = "Tantor";
      (void)client.InvokeRemote(skirout_service::AddUser{}, live_req);
    });

    auto ev = watch.Next();
    if (ev.ok() && ev->has_value()) {
      std::cout << "5. WatchUsers live event: user #" << (*ev)->user.user_id
                << " (" << (*ev)->user.name << ")\n";
    }
    // Leaving this scope destroys `watch`, sending RST_STREAM(NGHTTP2_CANCEL).
    inserter.join();
  }

  // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`).
  {
    auto chat = client.OpenStream(skirout_service::SupportChat{});
    const std::vector<std::string> outgoing = {"Hi there!",
                                               "Are my users saved?"};
    size_t out_idx = 0;

    for (;;) {
      auto reply = chat.Next();
      if (!reply.ok()) {
        std::cerr << "SupportChat error: " << reply.error().message() << "\n";
        return 1;
      }
      if (!reply->has_value()) break;
      std::cout << "6. SupportChat [" << (*reply)->sender
                << "]: " << (*reply)->text << "\n";
      if (out_idx < outgoing.size()) {
        skirout_service::ChatMessage msg;
        msg.sender = "alice";
        msg.text = outgoing[out_idx++];
        auto w = chat.Write(msg);
        if (!w.ok()) {
          std::cerr << "SupportChat write error: " << w.error().message()
                    << "\n";
          return 1;
        }
      } else {
        (void)chat.CloseSend();
      }
    }
  }

  client.Close();
  return 0;
}
