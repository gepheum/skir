#include "skir.h"

#include <gtest/gtest.h>

#include "absl/strings/ascii.h"
#include "absl/strings/str_split.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <vector>

namespace {

using ::skir::service::BidiStreamingMethod;
using ::skir::service::CancellationSource;
using ::skir::service::CancellationToken;
using ::skir::service::DecodeUrlQueryString;
using ::skir::service::EncodeUrlQueryComponent;
using ::skir::service::Error;
using ::skir::service::ErrorOr;
using ::skir::service::FormatTimeoutHeader;
using ::skir::service::GetSerializerTypeId;
using ::skir::service::Headers;
using ::skir::service::HttpErrorCode;
using ::skir::service::HttpHeaders;
using ::skir::service::HttpStatusToRpcErrorCode;
using ::skir::service::InvokeRemote;
using ::skir::service::MakeMethod;
using ::skir::service::Method;
using ::skir::service::MethodErrorInfo;
using ::skir::service::MethodTraits;
using ::skir::service::ParseRpcErrorCode;
using ::skir::service::ParseTimeoutHeader;
using ::skir::service::RawResponse;
using ::skir::service::RequestStreamingMethod;
using ::skir::service::ResponseStreamingMethod;
using ::skir::service::RpcError;
using ::skir::service::RpcErrorCode;
using ::skir::service::RpcErrorCodeToHttpStatus;
using ::skir::service::RpcErrorCodeToString;
using ::skir::service::RpcResult;
using ::skir::service::Service;
using ::skir::service::SimpleCallOptions;
using ::skir::service::SimpleHttpRequest;
using ::skir::service::SimpleHttpResponse;
using ::skir::service::SimpleRpcClient;
using ::skir::service::SimpleRpcClientOptions;

// Fake generated compile-time method tag struct (matching skir-cc-gen output).
struct GeneratedEchoTag {
  using request_type = std::string;
  using response_type = std::string;
  static constexpr absl::string_view kMethodName = "Echo";
  static constexpr uint32_t kNumber = 1001;
  static constexpr absl::string_view kDoc = "Echoes a string";
};

// Fake generated streaming method tag struct with kResponseStream = true.
struct GeneratedWatchTag {
  using request_type = int32_t;
  using response_type = std::string;
  static constexpr absl::string_view kMethodName = "Watch";
  static constexpr uint32_t kNumber = 1002;
  static constexpr absl::string_view kDoc = "Watches items";
  static constexpr bool kRequestStream = false;
  static constexpr bool kResponseStream = true;
};

// Minimal Skir struct with adapter so we can test record GetSerializerTypeId &
// typed struct error details inside skir-client without external skirout files.
struct QuotaDetail {
  int32_t limit = 0;
  std::string subject;

  bool operator==(const QuotaDetail &other) const {
    return limit == other.limit && subject == other.subject;
  }
};

struct get_subject {
  using other_type = ::skir::identity;
  static constexpr absl::string_view kFieldName = "subject";
  const std::string &operator()(const QuotaDetail &d) const {
    return d.subject;
  }
};

} // namespace

namespace skir_internal {

struct QuotaDetailAdapter {
  static bool IsDefault(const QuotaDetail &v) {
    return v.limit == 0 && v.subject.empty();
  }

  static void Append(const QuotaDetail &v, DenseJson &out) {
    if (IsDefault(v)) {
      out.out += "[]";
      return;
    }
    out.out += '[';
    Int32Adapter::Append(v.limit, out);
    if (!v.subject.empty()) {
      out.out += ',';
      StringAdapter::Append(v.subject, out);
    }
    out.out += ']';
  }

  static void Append(const QuotaDetail &v, ReadableJson &out) {
    JsonObjectWriter(&out).Write("limit", v.limit).Write("subject", v.subject);
  }

  static void Append(const QuotaDetail &v, ByteSink &out) {
    if (IsDefault(v)) {
      out.Push(246);
    } else if (v.subject.empty()) {
      out.Push(247);
      Int32Adapter::Append(v.limit, out);
    } else {
      out.Push(248);
      Int32Adapter::Append(v.limit, out);
      StringAdapter::Append(v.subject, out);
    }
  }

  static void Parse(JsonTokenizer &tokenizer, QuotaDetail &out) {
    if (tokenizer.state().token_type == JsonTokenType::kLeftCurlyBracket) {
      static const auto *kParser =
          (new StructJsonObjectParser<QuotaDetail>())
              ->AddField("limit", &QuotaDetail::limit)
              ->AddField("subject", &QuotaDetail::subject);
      kParser->Parse(tokenizer, out);
      return;
    }
    JsonArrayReader reader(&tokenizer);
    if (reader.NextElement()) {
      Int32Adapter::Parse(tokenizer, out.limit);
    }
    if (reader.NextElement()) {
      StringAdapter::Parse(tokenizer, out.subject);
    }
    while (reader.NextElement()) {
      SkipValue(tokenizer);
    }
  }

  static void Parse(ByteSource &source, QuotaDetail &out) {
    uint32_t len = 0;
    ParseArrayPrefix(source, len);
    if (len >= 1) {
      Int32Adapter::Parse(source, out.limit);
    }
    if (len >= 2) {
      StringAdapter::Parse(source, out.subject);
    }
    for (uint32_t i = 2; i < len; ++i) {
      SkipValue(source);
    }
  }

  static skir::reflection::Type GetType(skir_type<QuotaDetail>) {
    return skir::reflection::RecordType{"errors.skir:QuotaDetail"};
  }

  static void RegisterRecords(skir_type<QuotaDetail>,
                              skir::reflection::RecordRegistry &registry) {
    if (registry.find_or_null("errors.skir:QuotaDetail") != nullptr) {
      return;
    }
    skir::reflection::Struct rec;
    rec.id = "errors.skir:QuotaDetail";
    rec.fields.push_back(skir::reflection::Field{
        "limit", 0, skir::reflection::PrimitiveType::kInt32, ""});
    rec.fields.push_back(skir::reflection::Field{
        "subject", 1, skir::reflection::PrimitiveType::kString, ""});
    registry.push_back(std::move(rec));
  }

  static constexpr bool IsStruct() { return true; }
  static constexpr bool IsEnum() { return false; }
};

inline QuotaDetailAdapter GetAdapter(skir_type<QuotaDetail>);

} // namespace skir_internal

namespace {

TEST(HeadersTest, CaseInsensitiveOperationsAndMerging) {
  Headers h{{"X-Custom", "one"}, {"x-custom", "two"}, {"Authorization", "tok"}};
  EXPECT_FALSE(h.Empty());
  EXPECT_EQ(h.Size(), 2u);
  EXPECT_TRUE(h.Has("X-CUSTOM"));
  EXPECT_EQ(h.Get("x-custom"), (std::vector<std::string>{"one", "two"}));
  EXPECT_EQ(h.GetFirst("X-Custom"), "one");
  EXPECT_EQ(h.GetLast("X-Custom"), "two");
  EXPECT_EQ(h.GetJoined("x-custom"),
            absl::make_optional<std::string>("one, two"));
  EXPECT_EQ(h.GetJoined("missing"), absl::nullopt);

  h.Set("X-CUSTOM", "replaced");
  EXPECT_EQ(h.Get("x-custom"), (std::vector<std::string>{"replaced"}));

  Headers over{{"x-custom", "v1"}, {"x-custom", "v2"}, {"x-new", "yes"}};
  Headers overridden = h.OverriddenWith(over);
  EXPECT_EQ(overridden.Get("x-custom"), (std::vector<std::string>{"v1", "v2"}));
  EXPECT_EQ(overridden.GetFirst("authorization"), "tok");
  EXPECT_EQ(overridden.GetFirst("x-new"), "yes");

  Headers merged = h.MergedWith(over);
  EXPECT_EQ(merged.Get("x-custom"),
            (std::vector<std::string>{"replaced", "v1", "v2"}));

  h.Delete("AUTHORIZATION");
  EXPECT_FALSE(h.Has("authorization"));
  h.Erase("x-custom");
  EXPECT_TRUE(h.Empty());
}

TEST(MethodDescriptorsTest, StaticTagsAndRuntimeDescriptors) {
  static_assert(!MethodTraits<GeneratedEchoTag>::kRequestStream);
  static_assert(!MethodTraits<GeneratedEchoTag>::kResponseStream);
  static_assert(!MethodTraits<GeneratedWatchTag>::kRequestStream);
  static_assert(MethodTraits<GeneratedWatchTag>::kResponseStream);

  auto echo_desc = MakeMethod<GeneratedEchoTag>();
  static_assert(
      std::is_same_v<decltype(echo_desc), Method<std::string, std::string>>);
  EXPECT_EQ(echo_desc.name, "Echo");
  EXPECT_EQ(echo_desc.number, 1001);
  EXPECT_EQ(echo_desc.doc, "Echoes a string");

  auto watch_desc = MakeMethod<GeneratedWatchTag>();
  static_assert(std::is_same_v<decltype(watch_desc),
                               ResponseStreamingMethod<int32_t, std::string>>);
  EXPECT_EQ(watch_desc.name, "Watch");
  EXPECT_EQ(watch_desc.number, 1002);

  RequestStreamingMethod<int32_t, int64_t> upload{"Upload", 2001, ""};
  BidiStreamingMethod<std::string, std::string> chat{"Chat", 2002, "chat"};
  static_assert(decltype(upload)::kRequestStream &&
                !decltype(upload)::kResponseStream);
  static_assert(decltype(chat)::kRequestStream &&
                decltype(chat)::kResponseStream);
  EXPECT_EQ(MethodTraits<decltype(chat)>::GetName(chat), "Chat");
  EXPECT_EQ(MethodTraits<decltype(chat)>::GetNumber(chat), 2002);
}

TEST(RpcErrorTest, All16ErrorCodesAndTypeIdsAndDetails) {
  const std::vector<std::pair<RpcErrorCode, std::pair<const char *, int>>>
      kCases = {
          {RpcErrorCode::kCancelled, {"cancelled", 499}},
          {RpcErrorCode::kUnknown, {"unknown", 500}},
          {RpcErrorCode::kInvalidArgument, {"invalid_argument", 400}},
          {RpcErrorCode::kDeadlineExceeded, {"deadline_exceeded", 504}},
          {RpcErrorCode::kNotFound, {"not_found", 404}},
          {RpcErrorCode::kAlreadyExists, {"already_exists", 409}},
          {RpcErrorCode::kPermissionDenied, {"permission_denied", 403}},
          {RpcErrorCode::kResourceExhausted, {"resource_exhausted", 429}},
          {RpcErrorCode::kFailedPrecondition, {"failed_precondition", 400}},
          {RpcErrorCode::kAborted, {"aborted", 409}},
          {RpcErrorCode::kOutOfRange, {"out_of_range", 400}},
          {RpcErrorCode::kUnimplemented, {"unimplemented", 501}},
          {RpcErrorCode::kInternal, {"internal", 500}},
          {RpcErrorCode::kUnavailable, {"unavailable", 503}},
          {RpcErrorCode::kDataLoss, {"data_loss", 500}},
          {RpcErrorCode::kUnauthenticated, {"unauthenticated", 401}},
      };

  for (const auto &[code, expected] : kCases) {
    EXPECT_EQ(RpcErrorCodeToString(code), expected.first);
    EXPECT_EQ(ParseRpcErrorCode(expected.first), code);
    EXPECT_EQ(ParseRpcErrorCode(absl::AsciiStrToUpper(expected.first)), code);
    EXPECT_EQ(ParseRpcErrorCode(absl::StrCat(static_cast<int>(code))), code);
    EXPECT_EQ(RpcErrorCodeToHttpStatus(code), expected.second);
  }
  EXPECT_EQ(HttpStatusToRpcErrorCode(404), RpcErrorCode::kNotFound);
  EXPECT_EQ(HttpStatusToRpcErrorCode(429), RpcErrorCode::kResourceExhausted);
  EXPECT_EQ(HttpStatusToRpcErrorCode(503), RpcErrorCode::kUnavailable);
  EXPECT_EQ(HttpStatusToRpcErrorCode(418), RpcErrorCode::kFailedPrecondition);
  EXPECT_EQ(HttpStatusToRpcErrorCode(599), RpcErrorCode::kInternal);

  // Verify canonical cross-language GetSerializerTypeId<T>()
  EXPECT_EQ(GetSerializerTypeId<bool>(), "primitive:bool");
  EXPECT_EQ(GetSerializerTypeId<int32_t>(), "primitive:int32");
  EXPECT_EQ(GetSerializerTypeId<int64_t>(), "primitive:int64");
  EXPECT_EQ(GetSerializerTypeId<uint64_t>(), "primitive:hash64");
  EXPECT_EQ(GetSerializerTypeId<float>(), "primitive:float32");
  EXPECT_EQ(GetSerializerTypeId<double>(), "primitive:float64");
  EXPECT_EQ(GetSerializerTypeId<absl::Time>(), "primitive:timestamp");
  EXPECT_EQ(GetSerializerTypeId<std::string>(), "primitive:string");
  EXPECT_EQ(GetSerializerTypeId<skir::ByteString>(), "primitive:bytes");
  EXPECT_EQ(GetSerializerTypeId<QuotaDetail>(),
            "record:errors.skir:QuotaDetail");
  EXPECT_EQ(GetSerializerTypeId<absl::optional<std::string>>(),
            "optional:{\"kind\":\"primitive\",\"value\":\"string\"}");
  EXPECT_EQ(GetSerializerTypeId<std::vector<int32_t>>(),
            "array:{\"item\":{\"kind\":\"primitive\",\"value\":\"int32\"}}");
  EXPECT_EQ(
      (GetSerializerTypeId<skir::keyed_items<QuotaDetail, get_subject>>()),
      "array:{\"item\":{\"kind\":\"record\",\"value\":"
      "\"errors.skir:QuotaDetail\"},\"key_extractor\":\"subject\"}");

  // Typed detail packing & wire round-trip
  RpcError err = RpcError(RpcErrorCode::kResourceExhausted, "Quota exceeded")
                     .WithHeaders({{"x-retry-after", "5"}})
                     .WithDetail<QuotaDetail>(QuotaDetail{100, "user:42"})
                     .WithDetail<std::string>("extra-note")
                     .WithDetail<QuotaDetail>(QuotaDetail{200, "org:7"});

  EXPECT_EQ(err.code(), RpcErrorCode::kResourceExhausted);
  EXPECT_EQ(err.http_status(), 429);
  EXPECT_EQ(err.headers().GetFirst("x-retry-after"), "5");
  EXPECT_EQ(err.GetDetail<QuotaDetail>(), (QuotaDetail{100, "user:42"}));
  EXPECT_EQ(err.GetDetail<std::string>(), "extra-note");
  EXPECT_EQ(err.GetDetail<int32_t>(), absl::nullopt);
  EXPECT_EQ(err.GetDetails<QuotaDetail>(),
            (std::vector<QuotaDetail>{{100, "user:42"}, {200, "org:7"}}));

  const std::string b64 =
      skir::service::EncodeErrorDetailsBase64(err.details());
  const auto unpacked = skir::service::DecodeErrorDetailsBase64(b64);
  ASSERT_TRUE(unpacked.has_value());
  RpcError rebuilt =
      RpcError(err.code(), err.message()).WithPackedDetails(*unpacked);
  EXPECT_EQ(rebuilt.GetDetails<QuotaDetail>(),
            (std::vector<QuotaDetail>{{100, "user:42"}, {200, "org:7"}}));
  EXPECT_EQ(rebuilt.GetDetail<std::string>(), "extra-note");

  RpcResult<int> ok_res = 42;
  EXPECT_TRUE(ok_res.ok());
  EXPECT_EQ(*ok_res, 42);

  RpcResult<int> fail_res = err;
  EXPECT_FALSE(fail_res.ok());
  EXPECT_EQ(fail_res.error().code(), RpcErrorCode::kResourceExhausted);
  EXPECT_EQ(fail_res.status().code(), absl::StatusCode::kResourceExhausted);

  RpcResult<void> void_ok = RpcResult<void>::Ok();
  EXPECT_TRUE(void_ok.ok());
  RpcResult<void> void_err = RpcError(RpcErrorCode::kAborted, "conflict");
  EXPECT_FALSE(void_err.ok());
  EXPECT_EQ(void_err.error().code(), RpcErrorCode::kAborted);
}

TEST(TimeoutAndCancellationTest, TimeoutHeaderAndCancellationCallbacks) {
  EXPECT_EQ(FormatTimeoutHeader(absl::Milliseconds(250)), "250m");
  EXPECT_EQ(ParseTimeoutHeader("250m"), absl::Milliseconds(250));
  EXPECT_EQ(ParseTimeoutHeader("5S"), absl::Seconds(5));
  EXPECT_EQ(ParseTimeoutHeader("2M"), absl::Minutes(2));
  EXPECT_EQ(ParseTimeoutHeader("1H"), absl::Hours(1));
  EXPECT_EQ(ParseTimeoutHeader("500u"), absl::Microseconds(500));
  EXPECT_EQ(ParseTimeoutHeader("invalid"), absl::nullopt);

  const std::string original = "Echo:1001::[\"hello ?&# world 🚀\"]";
  const std::string encoded = EncodeUrlQueryComponent(original);
  const auto decoded = DecodeUrlQueryString(encoded);
  ASSERT_TRUE(decoded.ok());
  EXPECT_EQ(*decoded, original);

  CancellationSource src;
  CancellationToken tok = src.token();
  EXPECT_FALSE(tok.IsCancelled());

  std::atomic<int> count{0};
  {
    CancellationToken::Registration reg(tok, [&]() { count++; });
    // reg goes out of scope before Cancel -> must NOT fire!
  }
  CancellationToken::Registration reg2(tok, [&]() { count += 10; });
  src.Cancel("shutting down");
  EXPECT_TRUE(tok.IsCancelled());
  EXPECT_EQ(tok.reason(), "shutting down");
  EXPECT_EQ(count.load(), 10);

  // Registering after Cancel fires immediately.
  tok.OnCancel([&]() { count += 100; });
  EXPECT_EQ(count.load(), 110);
}

TEST(DynamicServiceTest, DispatchErrorMaskingAndMetaTransformer) {
  struct AuthMeta {
    bool is_admin = false;
    std::string user;
  };

  int logged_errors = 0;
  Service<AuthMeta>::Options opts;
  opts.can_send_unknown_error_message_predicate =
      [](const MethodErrorInfo<AuthMeta> &info) {
        return info.request_meta != nullptr && info.request_meta->is_admin;
      };
  opts.error_logger = [&](const MethodErrorInfo<AuthMeta> &) {
    logged_errors++;
  };

  auto svc = std::make_shared<Service<AuthMeta>>(opts);
  svc->AddMethod(GeneratedEchoTag{},
                 [](const std::string &req,
                    const AuthMeta &meta) -> RpcResult<std::string> {
                   if (req == "rpc_err") {
                     return RpcError(RpcErrorCode::kNotFound, "item 99 missing")
                         .WithDetail<QuotaDetail>(QuotaDetail{5, "u1"});
                   }
                   return absl::StrCat(meta.user, ":", req);
                 });

  Method<absl::optional<std::string>, std::string> opt_method{
      "OptEcho", 1005, "Optional request test"};
  svc->AddMethod(opt_method,
                 [](const absl::optional<std::string> &req,
                    const AuthMeta &) -> absl::StatusOr<std::string> {
                   if (!req.has_value()) {
                     return std::string("got_null");
                   }
                   if (*req == "boom") {
                     return absl::InternalError("db connection string secret");
                   }
                   return *req;
                 });

  // 1. Studio & list
  RawResponse studio = svc->HandleRequest("", AuthMeta{false, "bob"});
  EXPECT_EQ(studio.status_code, 200);
  EXPECT_TRUE(absl::StrContains(studio.data, "<skir-studio-app>"));

  RawResponse list = svc->HandleRequest("list", AuthMeta{false, "bob"});
  EXPECT_EQ(list.status_code, 200);
  EXPECT_TRUE(absl::StrContains(list.data, "\"method\": \"Echo\""));
  EXPECT_TRUE(absl::StrContains(list.data, "\"method\": \"OptEcho\""));

  // 2. Colon format (dense & by-name)
  RawResponse ok1 =
      svc->HandleRequest("Echo:1001::\"hi\"", AuthMeta{false, "alice"});
  EXPECT_EQ(ok1.status_code, 200);
  EXPECT_EQ(ok1.data, "\"alice:hi\"");

  RawResponse ok_by_name =
      svc->HandleRequest("Echo::readable:\"hi\"", AuthMeta{false, "alice"});
  EXPECT_EQ(ok_by_name.status_code, 200);
  EXPECT_EQ(ok_by_name.data, "\"alice:hi\"");

  // 3. JSON object format with `"request": null`
  RawResponse opt_null = svc->HandleRequest(
      "{\"method\": \"OptEcho\", \"request\": null}", AuthMeta{false, "bob"});
  EXPECT_EQ(opt_null.status_code, 200);
  EXPECT_EQ(opt_null.data, "\"got_null\"");

  // 4. Explicit RpcError is NEVER masked even for non-admin
  RawResponse rpc_err_resp =
      svc->HandleRequest("Echo:1001::\"rpc_err\"", AuthMeta{false, "bob"});
  EXPECT_EQ(rpc_err_resp.status_code, 404);
  EXPECT_EQ(rpc_err_resp.data, "item 99 missing");
  EXPECT_EQ(rpc_err_resp.headers.GetFirst("x-skir-rpc-code"), "not_found");

  // 5. Unknown absl::Status IS masked for non-admin, exposed for admin
  RawResponse masked =
      svc->HandleRequest("OptEcho:1005::\"boom\"", AuthMeta{false, "bob"});
  EXPECT_EQ(masked.status_code, 500);
  EXPECT_EQ(masked.data, "server error");

  RawResponse unmasked =
      svc->HandleRequest("OptEcho:1005::\"boom\"", AuthMeta{true, "root"});
  EXPECT_EQ(unmasked.status_code, 500);
  EXPECT_EQ(unmasked.data, "server error: db connection string secret");
  EXPECT_EQ(logged_errors, 3);

  // 6. WithMetaTransformer rejecting unauthenticated callers
  auto http_handler = Service<AuthMeta>::WithMetaTransformer<Headers>(
      svc, [](const Headers &h) -> RpcResult<AuthMeta> {
        const absl::string_view user = h.GetFirst("x-user");
        if (user.empty()) {
          return RpcError(RpcErrorCode::kUnauthenticated, "login required");
        }
        return AuthMeta{h.GetFirst("x-admin") == "1", std::string(user)};
      });

  RawResponse unauth =
      http_handler->HandleRequest("Echo:1001::\"hi\"", Headers{});
  EXPECT_EQ(unauth.status_code, 401);
  EXPECT_EQ(unauth.data, "login required");

  RawResponse authed = http_handler->HandleRequest(
      "Echo:1001::\"hi\"", Headers{{"x-user", "carol"}});
  EXPECT_EQ(authed.status_code, 200);
  EXPECT_EQ(authed.data, "\"carol:hi\"");
}

// Minimal ephemeral-port loopback HTTP/1.1 test server wrapping `Service`.
class LoopbackHttp1Server {
public:
  explicit LoopbackHttp1Server(
      std::shared_ptr<skir::service::RequestHandler<Headers>> handler,
      bool use_chunked = false,
      absl::Duration artificial_delay = absl::ZeroDuration())
      : handler_(std::move(handler)), use_chunked_(use_chunked),
        artificial_delay_(artificial_delay) {
    listen_fd_ = ::socket(AF_INET, SOCK_STREAM, 0);
    ABSL_CHECK_GE(listen_fd_, 0);
    int one = 1;
    ::setsockopt(listen_fd_, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    ABSL_CHECK_EQ(
        ::bind(listen_fd_, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)),
        0);
    socklen_t len = sizeof(addr);
    ABSL_CHECK_EQ(
        ::getsockname(listen_fd_, reinterpret_cast<sockaddr *>(&addr), &len),
        0);
    port_ = ntohs(addr.sin_port);
    ABSL_CHECK_EQ(::listen(listen_fd_, 32), 0);

    thread_ = std::thread([this]() { AcceptLoop(); });
  }

  ~LoopbackHttp1Server() { Stop(); }

  int port() const { return port_; }
  std::string url() const {
    return absl::StrCat("http://127.0.0.1:", port_, "/rpc");
  }

  void Stop() {
    if (!stopped_.exchange(true)) {
      ::shutdown(listen_fd_, SHUT_RDWR);
      ::close(listen_fd_);
      if (thread_.joinable()) {
        thread_.join();
      }
    }
  }

private:
  void AcceptLoop() {
    while (!stopped_.load()) {
      struct sockaddr_in peer{};
      socklen_t peer_len = sizeof(peer);
      int client_fd =
          ::accept(listen_fd_, reinterpret_cast<sockaddr *>(&peer), &peer_len);
      if (client_fd < 0) {
        if (errno == EINTR) {
          continue;
        }
        break;
      }
      std::thread([this, client_fd]() { HandleClient(client_fd); }).detach();
    }
  }

  void HandleClient(int fd) {
#ifdef SO_NOSIGPIPE
    int one = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    std::string buf;
    char tmp[4096];
    size_t hdr_end = std::string::npos;
    while ((hdr_end = buf.find("\r\n\r\n")) == std::string::npos) {
      ssize_t n = ::recv(fd, tmp, sizeof(tmp), 0);
      if (n <= 0) {
        ::close(fd);
        return;
      }
      buf.append(tmp, static_cast<size_t>(n));
    }

    std::vector<absl::string_view> lines =
        absl::StrSplit(absl::string_view(buf.data(), hdr_end), "\r\n");
    std::vector<absl::string_view> req_parts = absl::StrSplit(lines[0], ' ');
    std::string http_method =
        req_parts.empty() ? "" : std::string(req_parts[0]);
    EXPECT_EQ(http_method, "POST");

    Headers req_headers;
    size_t content_len = 0;
    for (size_t i = 1; i < lines.size(); ++i) {
      size_t colon = lines[i].find(':');
      if (colon != absl::string_view::npos) {
        req_headers.Insert(
            lines[i].substr(0, colon),
            absl::StripAsciiWhitespace(lines[i].substr(colon + 1)));
      }
    }
    if (req_headers.Has("content-length")) {
      (void)absl::SimpleAtoi(req_headers.GetFirst("content-length"),
                             &content_len);
    }
    while (buf.size() < hdr_end + 4 + content_len) {
      ssize_t n = ::recv(fd, tmp, sizeof(tmp), 0);
      if (n <= 0) {
        break;
      }
      buf.append(tmp, static_cast<size_t>(n));
    }

    if (artificial_delay_ > absl::ZeroDuration()) {
      absl::SleepFor(artificial_delay_);
    }

    std::string body = buf.substr(hdr_end + 4, content_len);

    RawResponse raw = handler_->HandleRequest(body, req_headers);
    raw.headers.Set("x-echo-timeout", req_headers.GetFirst("skir-timeout"));

    std::string out = absl::StrCat(
        "HTTP/1.1 ", raw.status_code, " Response\r\n",
        "Content-Type: ", raw.content_type, "\r\n", "Connection: close\r\n");
    for (const auto &[k, vals] : raw.headers.map()) {
      for (const std::string &v : vals) {
        absl::StrAppend(&out, k, ": ", v, "\r\n");
      }
    }
    if (use_chunked_) {
      out += "Transfer-Encoding: chunked\r\n\r\n";
      const size_t mid = raw.data.size() / 2;
      const absl::string_view p1(raw.data.data(), mid);
      const absl::string_view p2(raw.data.data() + mid, raw.data.size() - mid);
      if (!p1.empty()) {
        absl::StrAppend(&out, absl::Hex(p1.size()), "\r\n", p1, "\r\n");
      }
      if (!p2.empty()) {
        absl::StrAppend(&out, absl::Hex(p2.size()), "\r\n", p2, "\r\n");
      }
      out += "0\r\nx-chunk-trailer: done\r\n\r\n";
    } else {
      absl::StrAppend(&out, "Content-Length: ", raw.data.size(), "\r\n\r\n",
                      raw.data);
    }
    size_t sent = 0;
    while (sent < out.size()) {
      ssize_t n = ::send(fd, out.data() + sent, out.size() - sent, 0);
      if (n <= 0) {
        break;
      }
      sent += static_cast<size_t>(n);
    }
    ::close(fd);
  }

  std::shared_ptr<skir::service::RequestHandler<Headers>> handler_;
  bool use_chunked_ = false;
  absl::Duration artificial_delay_;
  int listen_fd_ = -1;
  int port_ = 0;
  std::atomic<bool> stopped_{false};
  std::thread thread_;
};

TEST(SimpleRpcClientTest, PostHeadersChunkedErrorsAndTimeouts) {
  auto svc = std::make_shared<Service<Headers>>();
  svc->AddMethod(
      GeneratedEchoTag{},
      [](const std::string &req,
         const Headers &headers) -> RpcResult<std::string> {
        if (req == "fail_aborted") {
          return RpcError(RpcErrorCode::kAborted, "optimistic lock failed")
              .WithHeaders({{"x-err-hdr", "conflict"}})
              .WithDetail<QuotaDetail>(QuotaDetail{77, "acct:9"});
        }
        return absl::StrCat(req, "|auth=", headers.GetFirst("authorization"),
                            "|call=", headers.GetFirst("x-call"));
      });

  LoopbackHttp1Server server(svc, /*use_chunked=*/true);

  SimpleRpcClientOptions client_opts;
  client_opts.default_headers =
      Headers{{"authorization", "static"}, {"x-call", "base"}};

  SimpleRpcClient client(server.url(), client_opts);

  // 1. POST unary with chunked response + on_headers + timeout propagation
  Headers seen_resp_headers;
  SimpleCallOptions call_opts;
  call_opts.headers = Headers{{"x-call", "per-call"}};
  call_opts.timeout = absl::Seconds(5);
  call_opts.on_headers = [&](const Headers &h) { seen_resp_headers = h; };

  RpcResult<std::string> post_res =
      client.InvokeRemote(GeneratedEchoTag{}, "hello", call_opts);
  ASSERT_TRUE(post_res.ok()) << post_res.error();
  EXPECT_EQ(*post_res, "hello|auth=static|call=per-call");
  EXPECT_FALSE(seen_resp_headers.GetFirst("x-echo-timeout").empty());
  EXPECT_EQ(seen_resp_headers.GetFirst("x-chunk-trailer"), "done");

  // 2. POST unary with special characters and per-call authorization override
  SimpleCallOptions override_opts;
  override_opts.headers = Headers{{"authorization", "per-call"}};
  RpcResult<std::string> special_res = InvokeRemote(
      client, GeneratedEchoTag{}, "a?b=c&d=100% 🚀", override_opts);
  ASSERT_TRUE(special_res.ok()) << special_res.error();
  EXPECT_EQ(*special_res, "a?b=c&d=100% 🚀|auth=per-call|call=base");

  // 3. Structured RpcError + typed detail + exact code (kAborted vs 409)
  RpcResult<std::string> err_res =
      client.InvokeRemote(GeneratedEchoTag{}, "fail_aborted");
  ASSERT_FALSE(err_res.ok());
  EXPECT_EQ(err_res.error().code(), RpcErrorCode::kAborted);
  EXPECT_EQ(err_res.error().message(), "optimistic lock failed");
  EXPECT_EQ(err_res.error().headers().GetFirst("x-err-hdr"), "conflict");
  EXPECT_EQ(err_res.error().GetDetail<QuotaDetail>(),
            (QuotaDetail{77, "acct:9"}));

  // 4. URL with query string rejected
  SimpleRpcClient bad_client(absl::StrCat(server.url(), "?foo=bar"));
  RpcResult<std::string> bad_res =
      bad_client.InvokeRemote(GeneratedEchoTag{}, "x");
  ASSERT_FALSE(bad_res.ok());
  EXPECT_EQ(bad_res.error().code(), RpcErrorCode::kInvalidArgument);

  // 5. Slow server -> DeadlineExceeded and live CancellationToken
  LoopbackHttp1Server slow_server(svc, /*use_chunked=*/false,
                                  /*artificial_delay=*/absl::Milliseconds(400));
  SimpleRpcClient slow_client(slow_server.url());

  SimpleCallOptions short_timeout;
  short_timeout.timeout = absl::Milliseconds(60);
  RpcResult<std::string> dl_res =
      slow_client.InvokeRemote(GeneratedEchoTag{}, "slow", short_timeout);
  ASSERT_FALSE(dl_res.ok());
  EXPECT_EQ(dl_res.error().code(), RpcErrorCode::kDeadlineExceeded);

  CancellationSource cancel_src;
  std::thread canceller([&]() {
    absl::SleepFor(absl::Milliseconds(50));
    cancel_src.Cancel("user aborted");
  });
  SimpleCallOptions cancel_opts;
  cancel_opts.cancel_token = cancel_src.token();
  RpcResult<std::string> cancel_res =
      slow_client.InvokeRemote(GeneratedEchoTag{}, "slow", cancel_opts);
  canceller.join();
  ASSERT_FALSE(cancel_res.ok());
  EXPECT_EQ(cancel_res.error().code(), RpcErrorCode::kCancelled);
}

TEST(DepthLimitTest, JsonDepthCountsContainersNotScalars) {
  for (absl::string_view json : {"0", "true", "null", "\"text\""}) {
    EXPECT_TRUE(skir_internal::ExpectJsonDepthWithinLimit(json, 0).ok())
        << json;
  }
  for (absl::string_view json : {"[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]"}) {
    EXPECT_TRUE(skir_internal::ExpectJsonDepthWithinLimit(json, 1).ok())
        << json;
    EXPECT_FALSE(skir_internal::ExpectJsonDepthWithinLimit(json, 0).ok())
        << json;
  }
  for (absl::string_view json : {"[[0]]", "{\"key\":[]}", "[{},[]]"}) {
    EXPECT_TRUE(skir_internal::ExpectJsonDepthWithinLimit(json, 2).ok())
        << json;
    EXPECT_FALSE(skir_internal::ExpectJsonDepthWithinLimit(json, 1).ok())
        << json;
  }
}

TEST(DepthLimitTest, JsonDepthRejectsMalformedInputs) {
  for (absl::string_view json :
       {"]", "}", "[0]]", "\"unterminated", "[0", "{\"k\":0"}) {
    EXPECT_FALSE(skir_internal::ExpectJsonDepthWithinLimit(json, 10).ok())
        << json;
  }
}

TEST(DepthLimitTest, JsonStringsIgnoreDelimitersAndEscapes) {
  const std::string value = "[{]}\"\\\"\\\\";
  EXPECT_TRUE(
      skir_internal::ExpectJsonDepthWithinLimit(skir::ToDenseJson(value), 0)
          .ok());
  EXPECT_TRUE(skir_internal::ExpectJsonDepthWithinLimit(
                  skir::ToDenseJson(std::vector<std::string>{value}), 1)
                  .ok());
  EXPECT_TRUE(
      skir_internal::ExpectJsonDepthWithinLimit("{\"[\\\"{\":0}", 1).ok());
  EXPECT_FALSE(skir_internal::ExpectJsonDepthWithinLimit(
                   absl::StrCat("[", skir::ToDenseJson(value), ",[]]"), 1)
                   .ok());
}

TEST(DepthLimitTest, BinaryDepthCountsArraysIncludingEmpty) {
  const skir::ByteString scalar = skir::ToBytes(int32_t{42});
  EXPECT_TRUE(skir_internal::ExpectBinaryDepthWithinLimit(
                  scalar.as_string().substr(4), 0)
                  .ok());

  const std::vector<std::vector<int32_t>> lists = {
      {}, {0}, {0, 1}, {0, 1, 2}, {0, 1, 2, 3}};
  for (const auto &values : lists) {
    const skir::ByteString bytes = skir::ToBytes(values);
    const absl::string_view body = bytes.as_string().substr(4);
    EXPECT_TRUE(skir_internal::ExpectBinaryDepthWithinLimit(body, 1).ok());
    EXPECT_FALSE(skir_internal::ExpectBinaryDepthWithinLimit(body, 0).ok());
  }

  const std::vector<std::vector<std::vector<int32_t>>> nested_lists = {{{}},
                                                                       {{0}}};
  for (const auto &values : nested_lists) {
    const skir::ByteString bytes = skir::ToBytes(values);
    const absl::string_view body = bytes.as_string().substr(4);
    EXPECT_TRUE(skir_internal::ExpectBinaryDepthWithinLimit(body, 2).ok());
    EXPECT_FALSE(skir_internal::ExpectBinaryDepthWithinLimit(body, 1).ok());
  }
}

TEST(DepthLimitTest, BinarySkipsScalarPayloads) {
  const std::vector<skir::ByteString> payloads = {
      skir::ToBytes(int32_t{-1}),
      skir::ToBytes(int32_t{-1000}),
      skir::ToBytes(std::numeric_limits<int32_t>::min()),
      skir::ToBytes(int32_t{1000}),
      skir::ToBytes(std::numeric_limits<int32_t>::max()),
      skir::ToBytes(std::numeric_limits<int64_t>::min()),
      skir::ToBytes(std::numeric_limits<uint64_t>::max()),
      skir::ToBytes(1.5f),
      skir::ToBytes(1.5),
      skir::ToBytes(std::string("[[[{")),
      skir::ToBytes(skir::ByteString(std::string("\xF7\xFA", 2))),
  };
  for (const auto &payload : payloads) {
    EXPECT_TRUE(skir_internal::ExpectBinaryDepthWithinLimit(
                    payload.as_string().substr(4), 0)
                    .ok());
  }
}

TEST(DepthLimitTest, BinaryEnumWrappersAddNestingLevels) {
  for (int wire = 251; wire <= 254; ++wire) {
    std::string body;
    body.push_back(static_cast<char>(wire));
    body.push_back(static_cast<char>(247));
    body.push_back(static_cast<char>(0));
    EXPECT_TRUE(skir_internal::ExpectBinaryDepthWithinLimit(body, 2).ok());
    EXPECT_FALSE(skir_internal::ExpectBinaryDepthWithinLimit(body, 1).ok());
  }
}

TEST(DepthLimitTest, DepthChecksAreIterativeForDeepNesting) {
  constexpr int kDepth = 10000;
  const std::string json =
      std::string(kDepth, '[') + "0" + std::string(kDepth, ']');
  EXPECT_TRUE(skir_internal::ExpectJsonDepthWithinLimit(json, kDepth).ok());
  EXPECT_FALSE(
      skir_internal::ExpectJsonDepthWithinLimit(json, kDepth - 1).ok());

  std::string binary(kDepth, static_cast<char>(247));
  binary.push_back(static_cast<char>(0));
  EXPECT_TRUE(skir_internal::ExpectBinaryDepthWithinLimit(binary, kDepth).ok());
  EXPECT_FALSE(
      skir_internal::ExpectBinaryDepthWithinLimit(binary, kDepth - 1).ok());
}

TEST(DepthLimitTest, NegativeDepthLimitsRejectedInternally) {
  EXPECT_FALSE(skir_internal::ExpectJsonDepthWithinLimit("0", -1).ok());
  EXPECT_FALSE(
      skir_internal::ExpectBinaryDepthWithinLimit(std::string("\x00", 1), -1)
          .ok());
}

TEST(DepthLimitTest, BinaryTrailingAndTruncatedRejected) {
  EXPECT_FALSE(
      skir_internal::ExpectBinaryDepthWithinLimit(std::string("\x00\x00", 2), 0)
          .ok());
  EXPECT_FALSE(skir_internal::ExpectBinaryDepthWithinLimit("", 0).ok());
  EXPECT_FALSE(
      skir_internal::ExpectBinaryDepthWithinLimit(std::string("\xF7", 1), 1)
          .ok());
}

TEST(DepthLimitTest, ParseEnforcesDepthLimits) {
  const std::vector<std::vector<int32_t>> value = {{42}};
  const std::string json = skir::ToDenseJson(value);
  const std::string binary = skir::ToBytes(value).as_string();

  for (skir::UnrecognizedValuesPolicy policy :
       {skir::UnrecognizedValuesPolicy::kDrop,
        skir::UnrecognizedValuesPolicy::kKeep}) {
    for (absl::string_view input :
         {absl::string_view(json), absl::string_view(binary)}) {
      auto ok_res =
          skir::Parse<std::vector<std::vector<int32_t>>>(input, policy, 2);
      ASSERT_TRUE(ok_res.ok());
      EXPECT_EQ(*ok_res, value);
      auto fail_res =
          skir::Parse<std::vector<std::vector<int32_t>>>(input, policy, 1);
      EXPECT_FALSE(fail_res.ok());
    }
  }
}

TEST(DepthLimitTest, ParseNegativeDepthDisablesCheck) {
  const std::vector<int32_t> value = {42};
  const std::string json = skir::ToDenseJson(value);
  const std::string binary = skir::ToBytes(value).as_string();

  for (int limit : {-1, -2}) {
    for (absl::string_view input :
         {absl::string_view(json), absl::string_view(binary)}) {
      auto res = skir::Parse<std::vector<int32_t>>(
          input, skir::UnrecognizedValuesPolicy::kDrop, limit);
      ASSERT_TRUE(res.ok());
      EXPECT_EQ(*res, value);
    }
  }
}

TEST(DepthLimitTest, ParseZeroDepthAllowsScalarsRejectsContainers) {
  const std::string int_bin = skir::ToBytes(int32_t{42}).as_string();
  for (absl::string_view input :
       {absl::string_view("42"), absl::string_view(int_bin)}) {
    auto res =
        skir::Parse<int32_t>(input, skir::UnrecognizedValuesPolicy::kDrop, 0);
    ASSERT_TRUE(res.ok());
    EXPECT_EQ(*res, 42);
  }

  const std::string empty_bin =
      skir::ToBytes(std::vector<int32_t>{}).as_string();
  for (absl::string_view input :
       {absl::string_view("[]"), absl::string_view(empty_bin)}) {
    auto res = skir::Parse<std::vector<int32_t>>(
        input, skir::UnrecognizedValuesPolicy::kDrop, 0);
    EXPECT_FALSE(res.ok());
  }
}

TEST(DepthLimitTest, ServiceEnforcesMaxNestingDepth) {
  using Nested = std::vector<std::vector<std::string>>;
  const skir::service::Method<Nested, Nested> kNested{"Nested", 9001, ""};

  skir::service::Service<int>::Options opts;
  opts.max_nesting_depth = 2;
  skir::service::Service<int> svc(std::move(opts));
  svc.AddMethod(kNested, [](const Nested &req, int) -> Nested { return req; });

  // At limit (depth 2) — colon & JSON object
  auto ok_colon = svc.HandleRequest(R"(Nested:9001::[["a"]])", 0);
  EXPECT_EQ(ok_colon.status_code, 200);
  auto ok_json =
      svc.HandleRequest(R"({"method":"Nested","request":[["a"]]})", 0);
  EXPECT_EQ(ok_json.status_code, 200);

  // Above limit (depth 3) — colon & JSON object
  auto bad_colon = svc.HandleRequest(R"(Nested:9001::[[["a"]]])", 0);
  EXPECT_EQ(bad_colon.status_code, 400);
  auto bad_json =
      svc.HandleRequest(R"({"method":"Nested","request":[[["a"]]]})", 0);
  EXPECT_EQ(bad_json.status_code, 400);
}

TEST(ServiceTest, ExposeSchemaOption) {
  const skir::service::Method<std::string, std::string> kEcho{"Echo", 9002, ""};

  // Default (true): list, studio, and empty query return 200.
  skir::service::Service<int> default_svc;
  default_svc.AddMethod(
      kEcho, [](const std::string &req, int) -> std::string { return req; });
  for (absl::string_view body : {"list", "studio", ""}) {
    auto resp = default_svc.HandleRequest(body, 0);
    EXPECT_EQ(resp.status_code, 200) << "body=" << body;
  }

  // expose_schema = false: list, studio, and empty query return 404; RPC calls
  // still return 200.
  skir::service::Service<int>::Options opts;
  opts.expose_schema = false;
  skir::service::Service<int> hidden_svc(std::move(opts));
  hidden_svc.AddMethod(
      kEcho, [](const std::string &req, int) -> std::string { return req; });
  for (absl::string_view body : {"list", "studio", ""}) {
    auto resp = hidden_svc.HandleRequest(body, 0);
    EXPECT_EQ(resp.status_code, 404) << "body=" << body;
    EXPECT_EQ(resp.content_type, "text/plain; charset=utf-8");
    EXPECT_EQ(resp.data, "not found");
  }

  auto rpc_resp = hidden_svc.HandleRequest(R"(Echo:9002::"hello")", 0);
  EXPECT_EQ(rpc_resp.status_code, 200);
  EXPECT_EQ(rpc_resp.data, R"("hello")");
}

} // namespace
