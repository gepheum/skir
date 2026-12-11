#include "skir_rpc.h"

#include <gtest/gtest.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <openssl/asn1.h>
#include <openssl/bio.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <future>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "absl/strings/ascii.h"
#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"

namespace {

using namespace skir::rpc;

// Real Skir record matching `full_name.skir:FullName` for typed struct tests.
struct FullName {
  std::string first_name;
  std::string last_name;

  bool operator==(const FullName &other) const {
    return first_name == other.first_name && last_name == other.last_name;
  }
};

// Generated-style compile-time tag struct.
struct EchoTag {
  using request_type = std::string;
  using response_type = std::string;
  static constexpr absl::string_view kMethodName = "Echo";
  static constexpr uint32_t kNumber = 101;
  static constexpr absl::string_view kDoc = "Unary echo";
};

const ResponseStreamingMethod<int32_t, int32_t> kCountStream{"CountStream", 102,
                                                             "Streams 0..n-1"};
const RequestStreamingMethod<int32_t, int32_t> kSumStream{"SumStream", 103,
                                                          "Sums streamed ints"};
const BidiStreamingMethod<std::string, std::string> kChatBidi{
    "ChatBidi", 104, "Full-duplex chat"};
const Method<FullName, FullName> kGreetPerson{"GreetPerson", 105,
                                              "Uppercases FullName"};
const Method<int32_t, std::string> kErrorCodeEcho{
    "ErrorCodeEcho", 106, "Returns requested RpcErrorCode"};
const ResponseStreamingMethod<int32_t, int32_t> kInfiniteTicks{
    "InfiniteTicks", 107, "Streams until cancelled"};

} // namespace

namespace skir_internal {

struct FullNameAdapter {
  static bool IsDefault(const FullName &v) {
    return v.first_name.empty() && v.last_name.empty();
  }
  static void Append(const FullName &v, DenseJson &out) {
    if (IsDefault(v)) {
      out.out += "[]";
      return;
    }
    out.out += '[';
    StringAdapter::Append(v.first_name, out);
    if (!v.last_name.empty()) {
      out.out += ',';
      StringAdapter::Append(v.last_name, out);
    }
    out.out += ']';
  }
  static void Append(const FullName &v, ReadableJson &out) {
    JsonObjectWriter(&out)
        .Write("first_name", v.first_name)
        .Write("last_name", v.last_name);
  }
  static void Append(const FullName &v, ByteSink &out) {
    if (IsDefault(v)) {
      out.Push(246);
    } else if (v.last_name.empty()) {
      out.Push(247);
      StringAdapter::Append(v.first_name, out);
    } else {
      out.Push(248);
      StringAdapter::Append(v.first_name, out);
      StringAdapter::Append(v.last_name, out);
    }
  }
  static void Parse(JsonTokenizer &tokenizer, FullName &out) {
    if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
      static const auto *kParser =
          (new StructJsonObjectParser<FullName>())
              ->AddField("first_name", &FullName::first_name)
              ->AddField("last_name", &FullName::last_name);
      kParser->Parse(tokenizer, out);
      return;
    }
    JsonArrayReader reader(&tokenizer);
    if (reader.NextElement()) {
      StringAdapter::Parse(tokenizer, out.first_name);
    }
    if (reader.NextElement()) {
      StringAdapter::Parse(tokenizer, out.last_name);
    }
    while (reader.NextElement()) {
      SkipValue(tokenizer);
    }
  }
  static void Parse(ByteSource &source, FullName &out) {
    uint32_t len = 0;
    ParseArrayPrefix(source, len);
    if (len >= 1) {
      StringAdapter::Parse(source, out.first_name);
    }
    if (len >= 2) {
      StringAdapter::Parse(source, out.last_name);
    }
    for (uint32_t i = 2; i < len; ++i) {
      SkipValue(source);
    }
  }
  static skir::reflection::Type GetType(skir_type<FullName>) {
    return skir::reflection::RecordType{"full_name.skir:FullName"};
  }
  static void RegisterRecords(skir_type<FullName>,
                              skir::reflection::RecordRegistry &registry) {
    if (registry.find_or_null("full_name.skir:FullName") != nullptr) {
      return;
    }
    skir::reflection::Struct rec;
    rec.id = "full_name.skir:FullName";
    rec.fields.push_back(skir::reflection::Field{
        "first_name", 0, skir::reflection::PrimitiveType::kString, ""});
    rec.fields.push_back(skir::reflection::Field{
        "last_name", 1, skir::reflection::PrimitiveType::kString, ""});
    registry.push_back(std::move(rec));
  }
  static constexpr bool IsStruct() { return true; }
  static constexpr bool IsEnum() { return false; }
};

inline FullNameAdapter GetAdapter(skir_type<FullName>);

} // namespace skir_internal

namespace {

// Helper to send a raw HTTP/1.1 request to `127.0.0.1:port` and read response.
std::string RawHttp1Exchange(int port, absl::string_view raw_request) {
  int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  ABSL_CHECK_GE(fd, 0);
  struct sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = htons(static_cast<uint16_t>(port));
  ABSL_CHECK_EQ(
      ::connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)), 0);
  size_t sent = 0;
  while (sent < raw_request.size()) {
    ssize_t n =
        ::send(fd, raw_request.data() + sent, raw_request.size() - sent, 0);
    ABSL_CHECK_GT(n, 0);
    sent += static_cast<size_t>(n);
  }
  std::string out;
  char buf[4096];
  for (;;) {
    ssize_t n = ::recv(fd, buf, sizeof(buf), 0);
    if (n <= 0) {
      break;
    }
    out.append(buf, static_cast<size_t>(n));
  }
  ::close(fd);
  return out;
}

TEST(RpcE2eTest, AllFourModesHeadersTrailersAndEarlyCancel) {
  std::atomic<bool> server_saw_cancel{false};
  std::mutex cancel_mu;
  std::condition_variable cancel_cv;

  RpcServer<> server;
  server.AddMethod(EchoTag{},
                   [](const std::string &req,
                      ServerCallContext<> &ctx) -> RpcResult<std::string> {
                     ctx.response_headers.Set("x-srv-hdr", "echo-hdr");
                     ctx.response_trailers.Set("x-srv-trl", "echo-trl");
                     return absl::StrCat("echo:", req, ":",
                                         ctx.request_headers.GetFirst("x-cli"));
                   });

  server.AddResponseStreamingMethod(
      kCountStream,
      UsingStreamWriter<const int32_t &, int32_t>(
          [](const int32_t &n, ResponseStreamWriter<int32_t> &writer,
             ServerCallContext<> &ctx) -> RpcResult<void> {
            ctx.response_headers.Set("x-stream-hdr", "counting");
            ctx.response_trailers.Set("x-stream-count", absl::StrCat(n));
            for (int32_t i = 0; i < n; ++i) {
              RpcResult<void> w = writer.Write(i * 10);
              if (!w.ok()) {
                return w;
              }
            }
            return RpcResult<void>::Ok();
          }));

  server.AddRequestStreamingMethod(
      kSumStream,
      [](RequestStreamReader<int32_t> &reader,
         ServerCallContext<> &ctx) -> RpcResult<int32_t> {
        int32_t sum = 0;
        int count = 0;
        for (;;) {
          auto next = reader.Next();
          if (!next.ok()) {
            return next.error();
          }
          if (!next->has_value()) {
            break;
          }
          sum += **next;
          count++;
        }
        ctx.response_trailers.Set("x-items", absl::StrCat(count));
        return sum;
      });

  server.AddBidiStreamingMethod(
      kChatBidi,
      [](RequestStreamReader<std::string> &reader,
         ResponseStreamWriter<std::string> &writer,
         ServerCallContext<> &ctx) -> RpcResult<void> {
        ctx.response_headers.Set("x-bidi", "live");
        ctx.FlushResponseHeaders();
        for (;;) {
          auto msg = reader.Next();
          if (!msg.ok()) {
            return msg.error();
          }
          if (!msg->has_value()) {
            break;
          }
          RpcResult<void> w = writer.Write(absl::StrCat("pong:", **msg));
          if (!w.ok()) {
            return w;
          }
        }
        ctx.response_trailers.Set("x-bidi-done", "yes");
        return RpcResult<void>::Ok();
      });

  server.AddResponseStreamingMethod(
      kInfiniteTicks,
      [&](const int32_t &start, ResponseStreamWriter<int32_t> &writer,
          ServerCallContext<> &ctx) -> RpcResult<void> {
        CancellationToken::Registration reg(ctx.cancel_token, [&]() {
          {
            std::lock_guard<std::mutex> lock(cancel_mu);
            server_saw_cancel.store(true);
          }
          cancel_cv.notify_all();
        });
        int32_t cur = start;
        while (!ctx.cancel_token.IsCancelled()) {
          if (!writer.Write(cur++).ok()) {
            break;
          }
          absl::SleepFor(absl::Milliseconds(20));
        }
        {
          std::lock_guard<std::mutex> lock(cancel_mu);
          server_saw_cancel.store(true);
        }
        cancel_cv.notify_all();
        return RpcResult<void>::Ok();
      });

  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  StreamingRpcClientOptions cli_opts;
  cli_opts.default_headers = Headers{{"x-cli", "c1"}};
  StreamingRpcClient client(server.url(), cli_opts);

  // 1. Unary
  Headers u_hdrs, u_trls;
  CallOptions u_opts;
  u_opts.on_headers = [&](const Headers &h) { u_hdrs = h; };
  u_opts.on_trailers = [&](const Headers &t) { u_trls = t; };
  auto u_res = client.InvokeRemote(EchoTag{}, "world", u_opts);
  ASSERT_TRUE(u_res.ok()) << u_res.error();
  EXPECT_EQ(*u_res, "echo:world:c1");
  EXPECT_EQ(u_hdrs.GetFirst("x-srv-hdr"), "echo-hdr");
  EXPECT_EQ(u_trls.GetFirst("x-srv-trl"), "echo-trl");

  // 2. Server-Streaming
  {
    auto stream = client.OpenStream(kCountStream, 4);
    std::vector<int32_t> vals;
    for (;;) {
      auto item = stream.Next();
      ASSERT_TRUE(item.ok()) << item.error();
      if (!item->has_value()) {
        break;
      }
      vals.push_back(**item);
    }
    EXPECT_EQ(vals, (std::vector<int32_t>{0, 10, 20, 30}));
    ASSERT_TRUE(stream.Headers().ok());
    EXPECT_EQ(stream.Headers()->GetFirst("x-stream-hdr"), "counting");
    ASSERT_TRUE(stream.Trailers().ok());
    EXPECT_EQ(stream.Trailers()->GetFirst("x-stream-count"), "4");
  }

  // 3. Early break from ServerStreamingCall -> RAII RST_STREAM cancels server!
  {
    auto ticks = client.OpenStream(kInfiniteTicks, 100);
    auto t1 = ticks.Next();
    auto t2 = ticks.Next();
    ASSERT_TRUE(t1.ok() && t1->has_value());
    ASSERT_TRUE(t2.ok() && t2->has_value());
    EXPECT_EQ(**t1, 100);
    EXPECT_EQ(**t2, 101);
    // Exiting scope destroys `ticks` before EOS -> sends RST_STREAM(CANCEL)!
  }
  {
    std::unique_lock<std::mutex> lock(cancel_mu);
    ASSERT_TRUE(cancel_cv.wait_for(lock, std::chrono::seconds(3),
                                   [&]() { return server_saw_cancel.load(); }));
  }

  // 4. Client-Streaming (both OpenClientStream and vector InvokeRemote)
  {
    auto cs = client.OpenClientStream(kSumStream);
    ASSERT_TRUE(cs.Write(10).ok());
    ASSERT_TRUE(cs.Write(25).ok());
    ASSERT_TRUE(cs.Write(65).ok());
    auto sum = cs.Finish();
    ASSERT_TRUE(sum.ok()) << sum.error();
    EXPECT_EQ(*sum, 100);
    ASSERT_TRUE(cs.Trailers().ok());
    EXPECT_EQ(cs.Trailers()->GetFirst("x-items"), "3");

    auto vec_sum =
        client.InvokeRemote(kSumStream, std::vector<int32_t>{1, 2, 3, 4, 5});
    ASSERT_TRUE(vec_sum.ok());
    EXPECT_EQ(*vec_sum, 15);
  }

  // 5. True Real-Time Bidi Ping-Pong Interleaving
  {
    auto bidi = client.OpenBidiStream(kChatBidi);
    ASSERT_TRUE(bidi.Headers().ok());
    EXPECT_EQ(bidi.Headers()->GetFirst("x-bidi"), "live");

    for (int round = 1; round <= 3; ++round) {
      const std::string msg = absl::StrCat("ping-", round);
      ASSERT_TRUE(bidi.Write(msg).ok());
      // Must receive reply for `round` BEFORE we even send `round + 1`!
      auto reply = bidi.Next();
      ASSERT_TRUE(reply.ok()) << reply.error();
      ASSERT_TRUE(reply->has_value());
      EXPECT_EQ(**reply, absl::StrCat("pong:ping-", round));
    }
    ASSERT_TRUE(bidi.CloseSend().ok());
    auto eof = bidi.Next();
    ASSERT_TRUE(eof.ok());
    EXPECT_FALSE(eof->has_value());
    ASSERT_TRUE(bidi.Trailers().ok());
    EXPECT_EQ(bidi.Trailers()->GetFirst("x-bidi-done"), "yes");
  }
}

TEST(RpcE2eTest, All16ErrorCodesDetailsMaskingAndFastAuthRace) {
  struct UserAuth {
    std::string user;
    bool is_admin = false;
  };

  std::atomic<int> logged_unknown_errors{0};
  RpcServerOptions<UserAuth> srv_opts;
  // Deliberately sleep 25ms inside auth_extractor to prove fast single-packet
  // unary & client-streaming requests never lose inbound DATA/END_STREAM frames
  // (Bug #12 regression test!).
  srv_opts.auth_extractor = [](const Headers &h) -> RpcResult<UserAuth> {
    absl::SleepFor(absl::Milliseconds(25));
    const absl::string_view tok = h.GetFirst("authorization");
    if (tok.empty()) {
      return RpcError(RpcErrorCode::kUnauthenticated, "missing auth");
    }
    return UserAuth{std::string(tok), h.GetFirst("x-admin") == "1"};
  };
  srv_opts.can_send_unknown_error_message_predicate =
      [](const ServerErrorInfo<UserAuth> &info) {
        return info.context != nullptr && info.context->auth.is_admin;
      };
  srv_opts.error_logger = [&](const ServerErrorInfo<UserAuth> &) {
    logged_unknown_errors++;
  };

  RpcServer<UserAuth> server(std::move(srv_opts));

  server.AddMethod(
      kErrorCodeEcho,
      [](const int32_t &wire_code,
         ServerCallContext<UserAuth> &ctx) -> RpcResult<std::string> {
        if (wire_code == 999) {
          // Simulate unknown internal failure via sentinel-producing StatusOr
          return RpcError(RpcErrorCode::kInternal, "ok");
        }
        const RpcErrorCode code =
            skir::service::RpcErrorCodeFromWireNumber(wire_code).value_or(
                RpcErrorCode::kUnknown);
        ctx.response_trailers.Set("x-user", ctx.auth.user);
        return RpcError(code, absl::StrCat("err-", wire_code))
            .WithDetail(skir::ToDenseJson(FullName{"Ada", "Lovelace"}));
      });

  const Method<std::string, std::string> kUnknownBoom{"UnknownBoom", 108, ""};
  server.AddMethod(kUnknownBoom,
                   [](const std::string &, ServerCallContext<UserAuth> &)
                       -> absl::StatusOr<std::string> {
                     return absl::InternalError("secret sql trace");
                   });

  server.AddRequestStreamingMethod(
      kSumStream,
      [](RequestStreamReader<int32_t> &reader,
         ServerCallContext<UserAuth> &) -> RpcResult<int32_t> {
        int32_t total = 0;
        for (;;) {
          auto n = reader.Next();
          if (!n.ok()) {
            return n.error();
          }
          if (!n->has_value()) {
            break;
          }
          total += **n;
        }
        return total;
      });

  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  // 1. Unauthenticated call rejected by auth_extractor
  {
    StreamingRpcClient unauth_client(server.url());
    auto r = unauth_client.InvokeRemote(kErrorCodeEcho, 5);
    ASSERT_FALSE(r.ok());
    EXPECT_EQ(r.error().code(), RpcErrorCode::kUnauthenticated);
    EXPECT_EQ(r.error().message(), "missing auth");
  }

  StreamingRpcClientOptions cli_opts;
  cli_opts.default_headers = Headers{{"authorization", "alice"}};
  StreamingRpcClient client(server.url(), cli_opts);

  // 2. Fast client-streaming call while auth_extractor sleeps 25ms (Bug #12)
  {
    auto sum =
        client.InvokeRemote(kSumStream, std::vector<int32_t>{10, 20, 30, 40});
    ASSERT_TRUE(sum.ok()) << sum.error();
    EXPECT_EQ(*sum, 100);
  }

  // 3. All 16 RpcErrorCodes + string detail + trailers round-trip!
  for (int code_num = 1; code_num <= 16; ++code_num) {
    auto res = client.InvokeRemote(kErrorCodeEcho, code_num);
    ASSERT_FALSE(res.ok());
    EXPECT_EQ(static_cast<int>(res.error().code()), code_num);
    EXPECT_EQ(res.error().message(), absl::StrCat("err-", code_num));
    EXPECT_EQ(res.error().headers().GetFirst("x-user"), "alice");
    auto parsed_detail = skir::Parse<FullName>(res.error().detail());
    ASSERT_TRUE(parsed_detail.ok()) << parsed_detail.status();
    EXPECT_EQ(*parsed_detail, (FullName{"Ada", "Lovelace"}));
  }

  // 4. Unknown absl::Status error masked for non-admin, unmasked for admin
  {
    auto masked = client.InvokeRemote(kUnknownBoom, "go");
    ASSERT_FALSE(masked.ok());
    EXPECT_EQ(masked.error().code(), RpcErrorCode::kInternal);
    EXPECT_EQ(masked.error().message(), "internal server error");

    CallOptions admin_opts;
    admin_opts.headers = Headers{{"x-admin", "1"}};
    auto unmasked = client.InvokeRemote(kUnknownBoom, "go", admin_opts);
    ASSERT_FALSE(unmasked.ok());
    EXPECT_EQ(unmasked.error().code(), RpcErrorCode::kInternal);
    EXPECT_EQ(unmasked.error().message(), "server error: secret sql trace");
    EXPECT_EQ(logged_unknown_errors.load(), 2);
  }
}

TEST(RpcE2eTest, CompressionJsonFormatInterceptorsRetriesAndWaitForReady) {
  auto custom_codec = MakeCompressionCodec(
      "rev",
      [](absl::string_view in) -> RpcResult<std::string> {
        return std::string(in.rbegin(), in.rend());
      },
      [](absl::string_view in, size_t max_b) -> RpcResult<std::string> {
        if (in.size() > max_b) {
          return RpcError(RpcErrorCode::kResourceExhausted, "too big");
        }
        return std::string(in.rbegin(), in.rend());
      });

  std::atomic<int> flaky_attempts{0};
  std::vector<std::string> trace;
  std::mutex trace_mu;

  RpcServerOptions<> srv_opts;
  srv_opts.response_compression = "gzip";
  srv_opts.min_compression_bytes = 16;
  srv_opts.compression_codecs = {custom_codec};
  srv_opts.max_receive_message_bytes = 8192;

  RpcServer<> server(std::move(srv_opts));
  server.Use([&](ServerCallContext<> &ctx, InterceptedServerReader &r,
                 InterceptedServerWriter &w, const auto &next) {
    {
      std::lock_guard<std::mutex> lock(trace_mu);
      trace.push_back(
          absl::StrCat("srv:", ctx.request_headers.GetFirst("x-ic")));
    }
    ctx.response_headers.Set("x-srv-ic", "hit");
    return next(ctx, r, w);
  });

  server.AddMethod(EchoTag{},
                   [&](const std::string &req,
                       ServerCallContext<> &) -> RpcResult<std::string> {
                     if (req == "flaky") {
                       const int a = ++flaky_attempts;
                       if (a < 3) {
                         return RpcError(RpcErrorCode::kUnavailable,
                                         "try again");
                       }
                       return std::string("recovered-on-3");
                     }
                     return req;
                   });

  // Pick a free localhost port first, close it, and test `wait_for_ready` by
  // starting the server 120ms AFTER the client invokes!
  int reserved_port = 0;
  {
    int tmp_fd = ::socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sin{};
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sin.sin_port = 0;
    ABSL_CHECK_EQ(
        ::bind(tmp_fd, reinterpret_cast<sockaddr *>(&sin), sizeof(sin)), 0);
    socklen_t slen = sizeof(sin);
    ABSL_CHECK_EQ(
        ::getsockname(tmp_fd, reinterpret_cast<sockaddr *>(&sin), &slen), 0);
    reserved_port = ntohs(sin.sin_port);
    ::close(tmp_fd);
  }

  StreamingRpcClientOptions cli_opts;
  cli_opts.request_compression = "rev";
  cli_opts.min_compression_bytes = 16;
  cli_opts.compression_codecs = {custom_codec};
  cli_opts.payload_format = PayloadFormat::kJson;
  cli_opts.wait_for_ready = true;
  cli_opts.retry_policy = RetryPolicy{
      .max_attempts = 4,
      .initial_backoff = absl::Milliseconds(20),
      .idempotent_only = true,
  };

  StreamingRpcClient client(absl::StrCat("http://127.0.0.1:", reserved_port),
                            cli_opts);
  client.Use([&](ClientInterceptCall &call, const auto &next) {
    call.headers.Set("x-ic", "cli-1");
    return next(call);
  });

  std::thread delayed_starter([&]() {
    absl::SleepFor(absl::Milliseconds(120));
    ABSL_CHECK_OK(server.Start("127.0.0.1", reserved_port));
  });

  // 1. wait_for_ready + custom request compression + server gzip compression +
  // JSON payload format + client/server interceptors!
  const std::string big_msg(2048, 'M');
  Headers seen_hdrs;
  CallOptions c_opts;
  c_opts.timeout = absl::Seconds(5);
  c_opts.on_headers = [&](const Headers &h) { seen_hdrs = h; };
  auto echo_res = client.InvokeRemote(EchoTag{}, big_msg, c_opts);
  delayed_starter.join();

  ASSERT_TRUE(echo_res.ok()) << echo_res.error();
  EXPECT_EQ(*echo_res, big_msg);
  EXPECT_EQ(seen_hdrs.GetFirst("x-srv-ic"), "hit");
  EXPECT_EQ(seen_hdrs.GetFirst("skir-encoding"), "gzip");

  // 2. Zip-bomb over HTTP/2 (> 8192 bytes compressed with gzip) rejected with
  // kResourceExhausted!
  CallOptions bomb_opts;
  bomb_opts.request_compression = "gzip";
  auto bomb_res =
      client.InvokeRemote(EchoTag{}, std::string(64 * 1024, 'B'), bomb_opts);
  ASSERT_FALSE(bomb_res.ok());
  EXPECT_EQ(bomb_res.error().code(), RpcErrorCode::kResourceExhausted);

  // 3. RetryPolicy with idempotent_only = true:
  //    Non-idempotent call does NOT retry; idempotent call succeeds on 3rd try!
  flaky_attempts.store(0);
  auto non_idemp = client.InvokeRemote(EchoTag{}, "flaky");
  ASSERT_FALSE(non_idemp.ok());
  EXPECT_EQ(flaky_attempts.load(), 1);

  flaky_attempts.store(0);
  CallOptions idemp_opts;
  idemp_opts.idempotent = true;
  auto idemp = client.InvokeRemote(EchoTag{}, "flaky", idemp_opts);
  ASSERT_TRUE(idemp.ok()) << idemp.error();
  EXPECT_EQ(*idemp, "recovered-on-3");
  EXPECT_EQ(flaky_attempts.load(), 3);
}

TEST(RpcE2eTest, CascadingParentContextDeadlinesAndCancellation) {
  // Backend server B sleeps 500ms unless cancelled or deadline expires.
  std::atomic<bool> backend_cancelled{false};
  RpcServer<> backend;
  backend.AddMethod(EchoTag{},
                    [&](const std::string &req,
                        ServerCallContext<> &ctx) -> RpcResult<std::string> {
                      for (int i = 0; i < 50; ++i) {
                        if (ctx.cancel_token.IsCancelled()) {
                          backend_cancelled.store(true);
                          return RpcError(RpcErrorCode::kCancelled,
                                          "backend cancelled");
                        }
                        absl::SleepFor(absl::Milliseconds(10));
                      }
                      return absl::StrCat("backend:", req);
                    });
  ASSERT_TRUE(backend.Start("127.0.0.1", 0).ok());

  StreamingRpcClient backend_client(backend.url());

  // Frontend gateway A forwards calls to Backend B with `parent_context = ctx`!
  RpcServer<> gateway;
  gateway.AddMethod(EchoTag{},
                    [&](const std::string &req,
                        ServerCallContext<> &ctx) -> RpcResult<std::string> {
                      CallOptions opts;
                      opts.parent_context = ctx;
                      return backend_client.InvokeRemote(EchoTag{}, req, opts);
                    });
  ASSERT_TRUE(gateway.Start("127.0.0.1", 0).ok());

  StreamingRpcClient frontend_client(gateway.url());

  // 1. Cascading tight deadline -> kDeadlineExceeded
  CallOptions tight;
  tight.timeout = absl::Milliseconds(70);
  auto dl_res = frontend_client.InvokeRemote(EchoTag{}, "slow", tight);
  ASSERT_FALSE(dl_res.ok());
  EXPECT_EQ(dl_res.error().code(), RpcErrorCode::kDeadlineExceeded);

  // 2. Cascading client CancellationSource -> cancels Gateway -> cancels
  // Backend
  backend_cancelled.store(false);
  CancellationSource src;
  std::thread canceller([&]() {
    absl::SleepFor(absl::Milliseconds(60));
    src.Cancel("abort cascade");
  });
  CallOptions c_opts;
  c_opts.cancel_token = src.token();
  auto c_res = frontend_client.InvokeRemote(EchoTag{}, "slow", c_opts);
  canceller.join();
  ASSERT_FALSE(c_res.ok());
  EXPECT_EQ(c_res.error().code(), RpcErrorCode::kCancelled);

  for (int i = 0; i < 30 && !backend_cancelled.load(); ++i) {
    absl::SleepFor(absl::Milliseconds(10));
  }
  EXPECT_TRUE(backend_cancelled.load());
}

// Generates a self-signed or CA-signed RSA-2048 X.509 certificate + PEM key in
// memory using OpenSSL C APIs for zero-external-tool TLS & mTLS testing.
struct GeneratedCertKey {
  std::string cert_pem;
  std::string key_pem;
  EVP_PKEY *pkey = nullptr;
  X509 *cert = nullptr;

  ~GeneratedCertKey() {
    if (cert != nullptr) {
      ::X509_free(cert);
    }
    if (pkey != nullptr) {
      ::EVP_PKEY_free(pkey);
    }
  }
};

std::unique_ptr<GeneratedCertKey>
MakeTestCertificate(const char *cn, const GeneratedCertKey *issuer, bool is_ca,
                    bool add_localhost_san) {
  auto out = std::make_unique<GeneratedCertKey>();
  EVP_PKEY_CTX *kctx = ::EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, nullptr);
  ABSL_CHECK_NE(kctx, nullptr);
  ABSL_CHECK_EQ(::EVP_PKEY_keygen_init(kctx), 1);
  ABSL_CHECK_EQ(::EVP_PKEY_CTX_set_rsa_keygen_bits(kctx, 2048), 1);
  ABSL_CHECK_EQ(::EVP_PKEY_keygen(kctx, &out->pkey), 1);
  ::EVP_PKEY_CTX_free(kctx);

  out->cert = ::X509_new();
  ::X509_set_version(out->cert, 2);
  ::ASN1_INTEGER_set(::X509_get_serialNumber(out->cert),
                     is_ca ? 1 : (add_localhost_san ? 2 : 3));
  ::X509_gmtime_adj(::X509_get_notBefore(out->cert), -3600);
  ::X509_gmtime_adj(::X509_get_notAfter(out->cert), 86400);
  ::X509_set_pubkey(out->cert, out->pkey);

  X509_NAME *name = ::X509_get_subject_name(out->cert);
  ::X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,
                               reinterpret_cast<const unsigned char *>(cn), -1,
                               -1, 0);
  ::X509_set_issuer_name(out->cert, issuer != nullptr
                                        ? ::X509_get_subject_name(issuer->cert)
                                        : name);

  X509V3_CTX v3ctx;
  X509V3_set_ctx_nodb(&v3ctx);
  ::X509V3_set_ctx(&v3ctx, issuer != nullptr ? issuer->cert : out->cert,
                   out->cert, nullptr, nullptr, 0);

  if (is_ca) {
    X509_EXTENSION *ext = ::X509V3_EXT_conf_nid(
        nullptr, &v3ctx, NID_basic_constraints, "critical,CA:TRUE");
    ::X509_add_ext(out->cert, ext, -1);
    ::X509_EXTENSION_free(ext);
  }
  if (add_localhost_san) {
    X509_EXTENSION *san = ::X509V3_EXT_conf_nid(
        nullptr, &v3ctx, NID_subject_alt_name, "DNS:localhost,IP:127.0.0.1");
    ::X509_add_ext(out->cert, san, -1);
    ::X509_EXTENSION_free(san);
  }

  ABSL_CHECK_GT(::X509_sign(out->cert,
                            issuer != nullptr ? issuer->pkey : out->pkey,
                            ::EVP_sha256()),
                0);

  BIO *cert_bio = ::BIO_new(::BIO_s_mem());
  ::PEM_write_bio_X509(cert_bio, out->cert);
  BUF_MEM *cert_mem = nullptr;
  ::BIO_get_mem_ptr(cert_bio, &cert_mem);
  out->cert_pem.assign(cert_mem->data, cert_mem->length);
  ::BIO_free(cert_bio);

  BIO *key_bio = ::BIO_new(::BIO_s_mem());
  ::PEM_write_bio_PrivateKey(key_bio, out->pkey, nullptr, nullptr, 0, nullptr,
                             nullptr);
  BUF_MEM *key_mem = nullptr;
  ::BIO_get_mem_ptr(key_bio, &key_mem);
  out->key_pem.assign(key_mem->data, key_mem->length);
  ::BIO_free(key_bio);

  return out;
}

TEST(RpcE2eTest, TlsAndMutualTlsVerification) {
  auto ca = MakeTestCertificate("SkirTestRootCA", nullptr, /*is_ca=*/true,
                                /*add_localhost_san=*/false);
  auto srv_cert = MakeTestCertificate("localhost", ca.get(), /*is_ca=*/false,
                                      /*add_localhost_san=*/true);
  auto cli_cert = MakeTestCertificate("mtls-worker-42", ca.get(),
                                      /*is_ca=*/false,
                                      /*add_localhost_san=*/false);

  RpcServerOptions<> srv_opts;
  srv_opts.tls = TlsServerOptions{
      .cert_pem = srv_cert->cert_pem,
      .key_pem = srv_cert->key_pem,
      .ca_pem = ca->cert_pem,
      .require_client_cert = true,
  };

  RpcServer<> server(std::move(srv_opts));
  server.AddMethod(EchoTag{},
                   [](const std::string &req,
                      ServerCallContext<> &ctx) -> RpcResult<std::string> {
                     return absl::StrCat(req,
                                         "|peer_cert=", ctx.tls_peer_subject);
                   });
  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());
  EXPECT_TRUE(absl::StartsWith(server.url(), "https://"));

  // 1. Valid mTLS client succeeds & server sees verified client cert subject!
  {
    StreamingRpcClientOptions mtls_opts;
    mtls_opts.tls.ca_pem = ca->cert_pem;
    mtls_opts.tls.cert_pem = cli_cert->cert_pem;
    mtls_opts.tls.key_pem = cli_cert->key_pem;
    StreamingRpcClient mtls_client(server.url(), mtls_opts);

    auto res = mtls_client.InvokeRemote(EchoTag{}, "secure");
    ASSERT_TRUE(res.ok()) << res.error();
    EXPECT_TRUE(absl::StrContains(*res, "CN=mtls-worker-42")) << *res;
  }

  // 2. Client without client certificate fails mTLS handshake!
  {
    StreamingRpcClientOptions no_cert_opts;
    no_cert_opts.tls.ca_pem = ca->cert_pem;
    StreamingRpcClient no_cert_client(server.url(), no_cert_opts);
    auto res = no_cert_client.InvokeRemote(EchoTag{}, "denied");
    ASSERT_FALSE(res.ok());
    EXPECT_EQ(res.error().code(), RpcErrorCode::kUnavailable);
  }
}

TEST(RpcE2eTest, DnsLoadBalancingSessionScalingKeepaliveAndGracefulGoaway) {
  RpcServerOptions<> s1_opts;
  s1_opts.max_concurrent_streams = 2;
  RpcServer<> s1(std::move(s1_opts));
  s1.AddMethod(EchoTag{},
               [](const std::string &req,
                  ServerCallContext<> &) -> RpcResult<std::string> {
                 if (req == "hold") {
                   absl::SleepFor(absl::Milliseconds(120));
                 }
                 return std::string("s1");
               });
  ASSERT_TRUE(s1.Start("127.0.0.1", 0).ok());

  RpcServer<> s2;
  s2.AddMethod(
      EchoTag{},
      [](const std::string &, ServerCallContext<> &) -> RpcResult<std::string> {
        return std::string("s2");
      });
  ASSERT_TRUE(s2.Start("127.0.0.1", 0).ok());

  // 1. `dns:///` round-robin across s1 and s2 via custom dns_resolver
  {
    StreamingRpcClientOptions dns_opts;
    dns_opts.load_balancing_policy = LoadBalancingPolicy::kRoundRobin;
    dns_opts.keepalive_interval = absl::Milliseconds(80);
    dns_opts.dns_resolver = [&](absl::string_view host)
        -> RpcResult<std::vector<ResolvedEndpointAddress>> {
      EXPECT_EQ(host, "backend.cluster.local");
      return std::vector<ResolvedEndpointAddress>{
          {"127.0.0.1", false, s1.port()},
          {"127.0.0.1", false, s2.port()},
      };
    };

    StreamingRpcClient dns_client("dns:///backend.cluster.local:80", dns_opts);
    int hit_s1 = 0;
    int hit_s2 = 0;
    for (int i = 0; i < 6; ++i) {
      auto r = dns_client.InvokeRemote(EchoTag{}, "lb");
      ASSERT_TRUE(r.ok()) << r.error();
      if (*r == "s1") {
        hit_s1++;
      } else if (*r == "s2") {
        hit_s2++;
      }
    }
    EXPECT_EQ(hit_s1, 3);
    EXPECT_EQ(hit_s2, 3);

    // Wait > 120ms to exercise live HTTP/2 PING keepalive exchange, then verify
    // connection remains healthy!
    absl::SleepFor(absl::Milliseconds(140));
    auto post_ping = dns_client.InvokeRemote(EchoTag{}, "after-ping");
    ASSERT_TRUE(post_ping.ok()) << post_ping.error();
  }

  // 2. Session scaling on s1 (`max_concurrent_streams = 2`, 5 parallel calls
  //    scale up to >= 2 sessions!)
  {
    StreamingRpcClientOptions scale_opts;
    scale_opts.max_sessions_per_endpoint = 4;
    StreamingRpcClient scale_client(s1.url(), scale_opts);
    // Warm up 1st session so client learns server
    // SETTINGS_MAX_CONCURRENT_STREAMS = 2
    ASSERT_TRUE(scale_client.InvokeRemote(EchoTag{}, "warmup").ok());

    std::vector<std::future<RpcResult<std::string>>> futures;
    for (int i = 0; i < 5; ++i) {
      futures.push_back(std::async(std::launch::async, [&]() {
        return scale_client.InvokeRemote(EchoTag{}, "hold");
      }));
    }
    for (auto &f : futures) {
      auto r = f.get();
      ASSERT_TRUE(r.ok()) << r.error();
      EXPECT_EQ(*r, "s1");
    }
    EXPECT_GE(scale_client.active_session_count(), 2u);
  }

  // 3. Graceful Shutdown(grace_period) drains an in-flight call cleanly!
  {
    StreamingRpcClient drain_client(s1.url());
    ASSERT_TRUE(drain_client.InvokeRemote(EchoTag{}, "warmup").ok());

    auto inflight = std::async(std::launch::async, [&]() {
      return drain_client.InvokeRemote(EchoTag{}, "hold");
    });
    absl::SleepFor(absl::Milliseconds(30));
    s1.Shutdown(absl::Seconds(2));

    auto finished = inflight.get();
    ASSERT_TRUE(finished.ok()) << finished.error();
    EXPECT_EQ(*finished, "s1");
  }
}

TEST(RpcE2eTest, HealthWatchCorsListStudioAndSimpleRpcClientHttp1Compat) {
  RpcServerOptions<> opts;
  opts.base_path = "/api";
  RpcServer<> server(std::move(opts));

  server.AddMethod(
      kGreetPerson,
      [](const FullName &p, ServerCallContext<> &) -> RpcResult<FullName> {
        return FullName{absl::AsciiStrToUpper(p.first_name),
                        absl::AsciiStrToUpper(p.last_name)};
      });
  server.AddResponseStreamingMethod(kCountStream,
                                    [](const int32_t &n, ServerCallContext<> &)
                                        -> RpcResult<std::vector<int32_t>> {
                                      return std::vector<int32_t>{n, n + 1};
                                    });

  server.SetHealthStatus("orders", ServingStatus::kServing);
  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  StreamingRpcClient h2_client(server.url());

  // 1. Unary CheckHealth & real-time streaming WatchHealth
  auto hc = h2_client.CheckHealth("orders");
  ASSERT_TRUE(hc.ok());
  EXPECT_EQ(*hc, ServingStatus::kServing);

  auto hw = h2_client.WatchHealth("orders");
  auto initial = hw.Next();
  ASSERT_TRUE(initial.ok() && initial->has_value());
  EXPECT_EQ(**initial, ServingStatus::kServing);

  server.SetHealthStatus("orders", ServingStatus::kNotServing);
  auto updated = hw.Next();
  ASSERT_TRUE(updated.ok() && updated->has_value());
  EXPECT_EQ(**updated, ServingStatus::kNotServing);
  hw.Cancel();

  // 2. Plain HTTP/1.1 GET /healthz, OPTIONS CORS preflight, ?list, ?studio
  const std::string healthz_resp = RawHttp1Exchange(
      server.port(),
      "GET /api/healthz?service=orders HTTP/1.1\r\nHost: localhost\r\n"
      "Connection: close\r\n\r\n");
  EXPECT_TRUE(absl::StrContains(healthz_resp, "503"));
  EXPECT_TRUE(absl::StrContains(healthz_resp, "NOT_SERVING"));

  const std::string cors_resp = RawHttp1Exchange(
      server.port(),
      "OPTIONS /api/GreetPerson:105 HTTP/1.1\r\nHost: localhost\r\n"
      "Origin: https://app.example.com\r\nConnection: close\r\n\r\n");
  EXPECT_TRUE(absl::StrContains(cors_resp, "204"));
  EXPECT_TRUE(absl::StrContains(absl::AsciiStrToLower(cors_resp),
                                "access-control-allow-origin: *"));

  const std::string list_resp = RawHttp1Exchange(
      server.port(),
      "GET /api?list HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
  EXPECT_TRUE(absl::StrContains(list_resp, "\"method\": \"GreetPerson\""));
  EXPECT_TRUE(absl::StrContains(list_resp, "\"method\": \"CountStream\""));
  EXPECT_TRUE(absl::StrContains(list_resp, "\"responseStream\": true"));
  EXPECT_TRUE(absl::StrContains(list_resp, "\"requestStream\": false"));
  // Built-in `-1` / `-2` health methods MUST NOT appear in `?list`!
  EXPECT_FALSE(absl::StrContains(list_resp, "skir.health.Check"));
  EXPECT_FALSE(absl::StrContains(list_resp, "skir.health.Watch"));

  const std::string studio_resp =
      RawHttp1Exchange(server.port(), "GET /api?studio HTTP/1.1\r\nHost: "
                                      "localhost\r\nConnection: close\r\n\r\n");
  EXPECT_TRUE(absl::StrContains(studio_resp, "<skir-studio-app>"));

  // 3. `SimpleRpcClient` (`skir-client`) POST & browser HTTP/1.1 GET query
  // against `RpcServer`!
  SimpleRpcClient simple_client(server.url());
  auto s_post =
      simple_client.InvokeRemote(kGreetPerson, FullName{"Grace", "Hopper"});
  ASSERT_TRUE(s_post.ok()) << s_post.error();
  EXPECT_EQ(*s_post, (FullName{"GRACE", "HOPPER"}));

  const std::string get_query =
      skir::service::EncodeUrlQueryComponent(absl::StrCat(
          "GreetPerson:105::", skir::ToDenseJson(FullName{"Alan", "Turing"})));
  const std::string get_resp = RawHttp1Exchange(
      server.port(),
      absl::StrCat(
          "GET /api?", get_query,
          " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"));
  EXPECT_TRUE(absl::StrContains(get_resp, "200 OK"));
  EXPECT_TRUE(absl::StrContains(get_resp, "\"ALAN\""));
  EXPECT_TRUE(absl::StrContains(get_resp, "\"TURING\""));

  // 4. HTTP/1.1 chunked `application/skir` framed request against `RpcServer`!
  auto req_frame =
      EncodeEnvelopeFrame(skir::ToDenseJson(FullName{"John", "Backus"}));
  ASSERT_TRUE(req_frame.ok());
  const std::string framed_h1_req =
      absl::StrCat("POST /api/GreetPerson:105 HTTP/1.1\r\n"
                   "Host: localhost\r\n"
                   "Content-Type: application/skir\r\n"
                   "Connection: close\r\n"
                   "Content-Length: ",
                   req_frame->size(), "\r\n\r\n", *req_frame);
  const std::string framed_h1_resp =
      RawHttp1Exchange(server.port(), framed_h1_req);
  EXPECT_TRUE(absl::StrContains(framed_h1_resp, "200 OK"));
  EXPECT_TRUE(absl::StrContains(absl::AsciiStrToLower(framed_h1_resp),
                                "content-type: application/skir"));
}

TEST(SkirRpcE2ETest, ConnectPrewarmsSessionAndRespectsOptions) {
  const Method<std::string, std::string> kEcho{"Echo", 199, ""};
  RpcServer<> server;
  server.AddMethod(kEcho,
                   [](const std::string &req, ServerCallContext<> &)
                       -> RpcResult<std::string> { return req; });
  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  StreamingRpcClient client(server.url());
  EXPECT_EQ(client.active_session_count(), 0u);

  // Cancelled before start fails immediately with kCancelled.
  {
    CancellationSource cancel_src;
    cancel_src.Cancel("already cancelled");
    CallOptions opts;
    opts.cancel_token = cancel_src.token();
    auto res = client.Connect(opts);
    ASSERT_FALSE(res.ok());
    EXPECT_EQ(res.error().code(), RpcErrorCode::kCancelled);
    EXPECT_EQ(client.active_session_count(), 0u);
  }

  // Expired deadline fails immediately with kDeadlineExceeded.
  {
    CallOptions opts;
    opts.deadline = absl::Now() - absl::Milliseconds(10);
    auto res = client.Connect(opts);
    ASSERT_FALSE(res.ok());
    EXPECT_EQ(res.error().code(), RpcErrorCode::kDeadlineExceeded);
    EXPECT_EQ(client.active_session_count(), 0u);
  }

  // Eagerly warms an HTTP/2 session before the first RPC.
  {
    CallOptions opts;
    opts.timeout = absl::Seconds(5);
    auto res = client.Connect(opts);
    ASSERT_TRUE(res.ok()) << res.error();
    EXPECT_EQ(client.active_session_count(), 1u);
  }

  // Calling Connect() again reuses the existing warm session.
  ASSERT_TRUE(client.Connect().ok());
  EXPECT_EQ(client.active_session_count(), 1u);

  // Subsequent RPC uses the pre-warmed session.
  auto echo = client.InvokeRemote(kEcho, std::string("warmed"));
  ASSERT_TRUE(echo.ok()) << echo.error();
  EXPECT_EQ(*echo, "warmed");
  EXPECT_EQ(client.active_session_count(), 1u);

  // Connect() on a closed client fails with kFailedPrecondition.
  client.Close();
  auto after_close = client.Connect();
  ASSERT_FALSE(after_close.ok());
  EXPECT_EQ(after_close.error().code(), RpcErrorCode::kFailedPrecondition);
}

TEST(SkirRpcE2ETest, AuthExtractorWithContextReceivesPeerMethodAndProtocol) {
  struct ContextAuth {
    std::string user;
    std::string method_name;
    std::string peer;
    std::string protocol;
  };

  const Method<std::string, std::string> kEcho{"EchoCtxAuth", 201, ""};
  RpcServerOptions<ContextAuth> opts;
  opts.auth_extractor_with_context =
      [](const Headers &headers,
         const ServerCallContext<> &ctx) -> RpcResult<ContextAuth> {
    absl::string_view token = headers.GetFirst("x-api-key");
    if (token != "secret-42") {
      return RpcError(RpcErrorCode::kUnauthenticated,
                      absl::StrCat("missing key for ", ctx.method_name()));
    }
    return ContextAuth{
        std::string(token),
        ctx.method.name,
        ctx.peer,
        ctx.protocol,
    };
  };

  RpcServer<ContextAuth> server(std::move(opts));
  server.AddMethod(
      kEcho,
      [](const std::string &req,
         ServerCallContext<ContextAuth> &ctx) -> RpcResult<std::string> {
        return absl::StrCat(req, "|", ctx.auth.user, "|", ctx.auth.method_name,
                            "|", ctx.auth.protocol, "|",
                            !ctx.auth.peer.empty() ? "has-peer" : "no-peer");
      });
  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  StreamingRpcClient client(server.url());

  // 1. Missing header is rejected with method name from context.
  auto unauth = client.InvokeRemote(kEcho, std::string("hi"));
  ASSERT_FALSE(unauth.ok());
  EXPECT_EQ(unauth.error().code(), RpcErrorCode::kUnauthenticated);
  EXPECT_NE(unauth.error().message().find("EchoCtxAuth"), std::string::npos);

  // 2. Valid header succeeds and passes context fields into AuthMeta.
  CallOptions call_opts;
  call_opts.headers.Set("x-api-key", "secret-42");
  auto ok = client.InvokeRemote(kEcho, std::string("hi"), call_opts);
  ASSERT_TRUE(ok.ok()) << ok.error();
  EXPECT_EQ(*ok, "hi|secret-42|EchoCtxAuth|framed|has-peer");

  client.Close();
}

TEST(SkirRpcE2ETest, FramedBinaryWireFormatAndMaxNestingDepth) {
  using Nested = std::vector<std::vector<std::string>>;
  using Deep = std::vector<Nested>;
  const Method<Nested, Nested> kNested{"Nested", 9101, ""};
  const Method<Deep, Deep> kDeep{"Deep", 9102, ""};

  // Verify default PayloadFormat is kBinary and serializes with "skir" prefix.
  std::string bin_payload = skir::rpc::internal::SerializePayload(
      std::string("hello"), PayloadFormat::kBinary);
  EXPECT_EQ(bin_payload.substr(0, 4), "skir");
  // Verify DeserializePayload accepts both binary and JSON transparently.
  auto dec_bin =
      skir::rpc::internal::DeserializePayload<std::string>(bin_payload, false);
  ASSERT_TRUE(dec_bin.ok());
  EXPECT_EQ(*dec_bin, "hello");
  auto dec_json =
      skir::rpc::internal::DeserializePayload<std::string>(R"("hello")", false);
  ASSERT_TRUE(dec_json.ok());
  EXPECT_EQ(*dec_json, "hello");

  RpcServerOptions<> opts;
  opts.max_nesting_depth = 2;
  RpcServer<> server(std::move(opts));
  server.AddMethod(
      kNested,
      [](const Nested &req, ServerCallContext<> &) -> RpcResult<Nested> {
        return req;
      });
  server.AddMethod(
      kDeep, [](const Deep &req, ServerCallContext<> &) -> RpcResult<Deep> {
        return req;
      });
  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  StreamingRpcClient client(server.url());
  EXPECT_EQ(StreamingRpcClientOptions{}.payload_format, PayloadFormat::kBinary);
  EXPECT_EQ(RpcServerOptions<>{}.payload_format, PayloadFormat::kBinary);

  // Framed binary: depth 2 succeeds
  Nested ok_val = {{"ok"}};
  auto ok_res = client.InvokeRemote(kNested, ok_val);
  ASSERT_TRUE(ok_res.ok()) << ok_res.error();
  EXPECT_EQ(*ok_res, ok_val);

  // Framed binary: depth 3 rejected with kInvalidArgument
  Deep deep_val = {ok_val};
  auto bad_res = client.InvokeRemote(kDeep, deep_val);
  ASSERT_FALSE(bad_res.ok());
  EXPECT_EQ(bad_res.error().code(), RpcErrorCode::kInvalidArgument);

  // HTTP/1.1 unary: depth 2 succeeds, depth 3 rejected with 400
  skir::service::SimpleRpcClient simple(server.url());
  auto simple_ok = simple.InvokeRemote(kNested, ok_val);
  ASSERT_TRUE(simple_ok.ok()) << simple_ok.error();
  EXPECT_EQ(*simple_ok, ok_val);

  auto simple_bad = simple.InvokeRemote(kDeep, deep_val);
  ASSERT_FALSE(simple_bad.ok());
  EXPECT_EQ(simple_bad.error().http_status(), 400);

  client.Close();
}

TEST(SkirRpcE2ETest, SimpleHttp1BodySizeLimit) {
  const Method<std::string, std::string> kEcho{"Echo", 9103, ""};
  RpcServerOptions<> opts;
  opts.max_receive_message_bytes = 64;
  RpcServer<> server(std::move(opts));
  server.AddMethod(kEcho,
                   [](const std::string &req,
                      ServerCallContext<> &) -> RpcResult<std::string> {
                     return absl::StrCat("ok:", req);
                   });
  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  // Within limit succeeds with 200.
  skir::service::SimpleRpcClient simple(server.url());
  auto ok_res = simple.InvokeRemote(kEcho, std::string("hi"));
  ASSERT_TRUE(ok_res.ok()) << ok_res.error();
  EXPECT_EQ(*ok_res, "ok:hi");

  // Oversized Content-Length POST is rejected with 413.
  const std::string big_body =
      absl::StrCat("Echo:9103::\"", std::string(80, 'a'), "\"");
  const std::string cl_req = absl::StrCat("POST / HTTP/1.1\r\n"
                                          "Host: 127.0.0.1:",
                                          server.port(),
                                          "\r\n"
                                          "Content-Type: text/plain\r\n"
                                          "Content-Length: ",
                                          big_body.size(),
                                          "\r\n"
                                          "Connection: close\r\n\r\n",
                                          big_body);
  const std::string cl_resp = RawHttp1Exchange(server.port(), cl_req);
  EXPECT_TRUE(absl::StartsWith(cl_resp, "HTTP/1.1 413")) << cl_resp;

  // Oversized chunked HTTP/1.1 POST is rejected with 413.
  const std::string chunk_body =
      absl::StrCat("Echo:9103::\"", std::string(80, 'b'), "\"");
  const std::string raw_req = absl::StrCat("POST / HTTP/1.1\r\n"
                                           "Host: 127.0.0.1:",
                                           server.port(),
                                           "\r\n"
                                           "Content-Type: text/plain\r\n"
                                           "Transfer-Encoding: chunked\r\n"
                                           "Connection: close\r\n\r\n",
                                           absl::Hex(chunk_body.size()), "\r\n",
                                           chunk_body, "\r\n0\r\n\r\n");
  const std::string resp = RawHttp1Exchange(server.port(), raw_req);
  EXPECT_TRUE(absl::StartsWith(resp, "HTTP/1.1 413")) << resp;
}

TEST(SkirRpcE2ETest, ExposeSchemaOption) {
  const Method<std::string, std::string> kEcho{"Echo", 9104, ""};

  // Default (true): ?list, ?studio, and empty query return 200.
  RpcServer<> default_server;
  default_server.AddMethod(kEcho,
                           [](const std::string &req,
                              ServerCallContext<> &) -> RpcResult<std::string> {
                             return absl::StrCat("ok:", req);
                           });
  ASSERT_TRUE(default_server.Start("127.0.0.1", 0).ok());

  for (absl::string_view path : {"/?list", "/?studio", "/"}) {
    const std::string req = absl::StrCat(
        "GET ", path, " HTTP/1.1\r\nHost: 127.0.0.1:", default_server.port(),
        "\r\nConnection: close\r\n\r\n");
    const std::string resp = RawHttp1Exchange(default_server.port(), req);
    EXPECT_TRUE(absl::StartsWith(resp, "HTTP/1.1 200"))
        << "default path=" << path << " resp=" << resp;
  }

  // expose_schema = false: ?list, ?studio, and empty query return 404; RPC
  // calls still return 200.
  RpcServerOptions<> opts;
  opts.expose_schema = false;
  RpcServer<> hidden_server(std::move(opts));
  hidden_server.AddMethod(kEcho,
                          [](const std::string &req,
                             ServerCallContext<> &) -> RpcResult<std::string> {
                            return absl::StrCat("ok:", req);
                          });
  ASSERT_TRUE(hidden_server.Start("127.0.0.1", 0).ok());

  for (absl::string_view path : {"/?list", "/?studio", "/"}) {
    const std::string req = absl::StrCat(
        "GET ", path, " HTTP/1.1\r\nHost: 127.0.0.1:", hidden_server.port(),
        "\r\nConnection: close\r\n\r\n");
    const std::string resp = RawHttp1Exchange(hidden_server.port(), req);
    EXPECT_TRUE(absl::StartsWith(resp, "HTTP/1.1 404"))
        << "hidden path=" << path << " resp=" << resp;
    EXPECT_TRUE(absl::StrContains(resp, "text/plain; charset=utf-8")) << resp;
    EXPECT_TRUE(absl::EndsWith(resp, "\r\n\r\nnot found")) << resp;
  }

  skir::service::SimpleRpcClient simple(hidden_server.url());
  auto ok_res = simple.InvokeRemote(kEcho, std::string("hello"));
  ASSERT_TRUE(ok_res.ok()) << ok_res.error();
  EXPECT_EQ(*ok_res, "ok:hello");
}

} // namespace
