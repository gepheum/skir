// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir-cc-client`).
//
// `SimpleRpcClient` has zero external networking dependencies and is
// compatible with BOTH:
//   - Embedded HTTP/1.1 `Service` (`./build/service_start`)
//   - Standalone HTTP/2 `RpcServer` (`./build/standalone_server`)
//
// For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
// headers, and structured `RpcError` details, see `streaming_client.cc`.
//
// Run with:
//   ./build/service_client

#include <iostream>
#include <vector>

#include "absl/time/time.h"
#include "absl/types/optional.h"
#include "skir.h"
#include "skirout/service.h"
#include "skirout/user.h"

int main() {
  skir::service::SimpleRpcClientOptions opts;
  opts.default_headers =
      skir::service::Headers{{"x-client-name", "cc-simple-client"}};
  opts.default_timeout = absl::Seconds(5);

  skir::service::SimpleRpcClient client("http://127.0.0.1:8787/myapi", opts);

  const std::vector<skirout_user::User> users = {
      {.name = "John Doe", .user_id = 42},
      skirout_user::k_tarzan(),
  };

  for (const skirout_user::User& user : users) {
    skirout_service::AddUserRequest req;
    req.user = user;

    std::cout << "Adding user " << user.name << " (id=" << user.user_id
              << ")...\n";
    auto res = client.InvokeRemote(skirout_service::AddUser{}, req);
    if (!res.ok()) {
      std::cerr << "AddUser failed: " << res.error().message() << "\n";
      return 1;
    }
  }

  skirout_service::GetUserRequest get_req;
  get_req.user_id = skirout_user::k_tarzan().user_id;

  auto get_res = client.InvokeRemote(skirout_service::GetUser{}, get_req);
  if (!get_res.ok()) {
    std::cerr << "GetUser failed: " << get_res.error().message() << "\n";
    return 1;
  }

  if (get_res->user.has_value()) {
    std::cout << "Found user: " << *get_res->user << "\n";
  } else {
    std::cout << "User not found\n";
  }
  return 0;
}
