#include "skir_rpc.h"

#include <gtest/gtest.h>

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "absl/strings/ascii.h"
#include "absl/strings/match.h"
#include "absl/strings/str_cat.h"
#include "absl/strings/str_split.h"
#include "absl/time/clock.h"
#include "absl/time/time.h"

namespace {

using namespace skir::rpc;

// Real Skir record matching `full_name.skir:FullName` in TypeScript & Python.
struct FullName {
  std::string first_name;
  std::string last_name;

  bool operator==(const FullName &other) const {
    return first_name == other.first_name && last_name == other.last_name;
  }
};

const Method<std::string, std::string> kEchoUnary{"EchoUnary", 501,
                                                  "Cross-lang unary echo"};
const ResponseStreamingMethod<int32_t, int32_t> kCountStream{
    "CountStream", 502, "Cross-lang response stream"};
const RequestStreamingMethod<int32_t, int32_t> kSumStream{
    "SumStream", 503, "Cross-lang request stream"};
const BidiStreamingMethod<std::string, std::string> kChatBidi{
    "ChatBidi", 504, "Cross-lang bidi stream"};
const Method<std::string, std::string> kFailDetailed{"FailDetailed", 505};
const ResponseStreamingMethod<int32_t, int32_t> kInfiniteTicks{"InfiniteTicks",
                                                               506};
const Method<FullName, FullName> kGreetPerson{"GreetPerson", 507};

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

bool FileExists(const std::string &path) {
  struct stat st;
  return ::stat(path.c_str(), &st) == 0;
}

std::string FindNodeBinary() {
  const char *path_env = std::getenv("PATH");
  if (path_env != nullptr) {
    for (absl::string_view dir : absl::StrSplit(path_env, ':')) {
      if (dir.empty()) {
        continue;
      }
      const std::string candidate = absl::StrCat(dir, "/node");
      if (::access(candidate.c_str(), X_OK) == 0) {
        return candidate;
      }
    }
  }
  for (const char *fallback :
       {"/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"}) {
    if (::access(fallback, X_OK) == 0) {
      return fallback;
    }
  }
  return "";
}

const char *const kTsPreamble = R"JS(
import http from "node:http";
import {
  _FrozenBase,
  _initModuleClasses,
  arraySerializer,
  primitiveSerializer,
  RpcError,
  Service,
  SimpleRpcClient,
} from "skir-client";
import { RpcServer, StreamingRpcClient, WebStreamingRpcClient } from "skir-rpc";

class FullName extends _FrozenBase {}
_initModuleClasses("full_name.skir", [
  {
    kind: "struct",
    ctor: FullName,
    initFn: (target, init) => {
      target.firstName = init.firstName ?? "";
      target.lastName = init.lastName ?? "";
    },
    name: "FullName",
    fields: [
      { name: "first_name", property: "firstName", number: 0, type: { kind: "primitive", primitive: "string" } },
      { name: "last_name", property: "lastName", number: 1, type: { kind: "primitive", primitive: "string" } },
    ],
  },
]);

const STR = primitiveSerializer("string");
const INT = primitiveSerializer("int32");
const STR_ARR = arraySerializer(STR);

const EchoUnary = { name: "EchoUnary", number: 501, requestSerializer: STR, responseSerializer: STR };
const CountStream = {
  name: "CountStream", number: 502, requestStream: false, responseStream: true,
  requestSerializer: INT, responseSerializer: INT,
};
const SumStream = {
  name: "SumStream", number: 503, requestStream: true, responseStream: false,
  requestSerializer: INT, responseSerializer: INT,
};
const ChatBidi = {
  name: "ChatBidi", number: 504, requestStream: true, responseStream: true,
  requestSerializer: STR, responseSerializer: STR,
};
const FailDetailed = { name: "FailDetailed", number: 505, requestSerializer: STR, responseSerializer: STR };
const InfiniteTicks = {
  name: "InfiniteTicks", number: 506, requestStream: false, responseStream: true,
  requestSerializer: INT, responseSerializer: INT,
};
const GreetPerson = {
  name: "GreetPerson", number: 507,
  requestSerializer: FullName.serializer, responseSerializer: FullName.serializer,
};
)JS";

const char *const kTsServerBody = R"JS(
let lastStreamCancelled = false;

const server = new RpcServer({ minCompressionBytes: 16 });
server.setHealthStatus("interop", "SERVING");

server.addMethod(EchoUnary, async (req, ctx) => {
  const tag = ctx.requestHeaders.get("x-from-cc") ?? "none";
  ctx.responseHeaders.set("x-from-ts-hdr", `hdr:${tag}`);
  ctx.responseTrailers.set("x-from-ts-trl", `trl:${tag}`);
  return req === "check_cancel" ? String(lastStreamCancelled) : `ts-echo:${req}:${tag}`;
});

server.addMethod(GreetPerson, async (person) => {
  return FullName.create({
    firstName: person.firstName.toUpperCase(),
    lastName: person.lastName.toUpperCase(),
  });
});

server.addMethod(CountStream, async function* (n, ctx) {
  ctx.responseHeaders.set("x-stream-hdr", "count-ts");
  ctx.responseTrailers.set("x-stream-trl", `total:${n}`);
  for (let i = 0; i < n; i++) {
    yield i * 10;
  }
});

server.addMethod(SumStream, async (reqs) => {
  let acc = 0;
  for await (const x of reqs) {
    acc += x;
  }
  return acc;
});

server.addMethod(ChatBidi, async function* (reqs) {
  for await (const msg of reqs) {
    yield `ts:${msg.toUpperCase()}`;
  }
});

server.addMethod(FailDetailed, async (req, ctx) => {
  ctx.responseTrailers.set("x-ts-err-trl", "t1");
  throw new RpcError("resource_exhausted", `ts quota 100% full 🚀 (${req})`, {
    detail: FullName.serializer.toJsonCode(
      FullName.create({ firstName: "Ada", lastName: "Lovelace" }),
    ),
  });
});

server.addMethod(InfiniteTicks, async function* (_start, ctx) {
  ctx.signal.addEventListener("abort", () => {
    lastStreamCancelled = true;
  }, { once: true });
  let i = 0;
  while (!ctx.signal.aborted) {
    yield i++;
    await new Promise((r) => setTimeout(r, 40));
  }
});

const embedded = new Service();
embedded.addMethod(GreetPerson, async (p) =>
  FullName.create({ firstName: `ts-h1:${p.firstName}`, lastName: `ts-h1:${p.lastName}` })
);
const h1Server = http.createServer(async (req, res) => {
  const rawUrl = req.url ?? "/";
  const qIdx = rawUrl.indexOf("?");
  let body = "";
  if (req.method === "GET") {
    body = qIdx >= 0 ? decodeURIComponent(rawUrl.slice(qIdx + 1)) : "";
  } else {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    body = Buffer.concat(chunks).toString("utf8");
  }
  const raw = await embedded.handleRequest(body, req);
  res.writeHead(raw.statusCode, { "content-type": raw.contentType });
  res.end(raw.data);
});
await new Promise((resolve) => h1Server.listen(0, "127.0.0.1", resolve));
const h1Port = h1Server.address().port;

const addr = await server.listen({ port: 0, host: "127.0.0.1" });
process.stdout.write(`READY ${addr.url} http://127.0.0.1:${h1Port}/\n`);

process.stdin.resume();
process.stdin.on("end", async () => {
  h1Server.close();
  await server.shutdown({ gracePeriodMs: 1000 });
  process.exit(0);
});
)JS";

const char *const kTsClientBody = R"JS(
import assert from "node:assert/strict";

const url = process.env.CC_SERVER_URL;
const h1Url = process.env.CC_H1_SERVICE_URL;
assert.ok(url, "Missing CC_SERVER_URL");
assert.ok(h1Url, "Missing CC_H1_SERVICE_URL");

// 1. TypeScript StreamingRpcClient -> C++ RpcServer (HTTP/2)
for (const codec of ["identity", "gzip", "deflate"]) {
  const client = new StreamingRpcClient(url, {
    requestCompression: codec === "identity" ? undefined : codec,
    minCompressionBytes: 16,
    headers: { "x-from-ts": `h2-${codec}` },
  });
  try {
    let seenHdr = "";
    let seenTrl = "";
    const bigPayload = `hello-from-ts-${codec}-`.repeat(10);
    const unaryOut = await client.invokeRemote(EchoUnary, bigPayload, {
      onHeaders: (h) => { seenHdr = h.get("x-from-cc-hdr") ?? ""; },
      onTrailers: (t) => { seenTrl = t.get("x-from-cc-trl") ?? ""; },
    });
    assert.equal(unaryOut, `cc-echo:${bigPayload}:h2-${codec}`);
    assert.equal(seenHdr, `hdr:h2-${codec}`);
    assert.equal(seenTrl, `trl:h2-${codec}`);

    // Struct RPC
    const greeted = await client.invokeRemote(
      GreetPerson,
      FullName.create({ firstName: "Bjarne", lastName: "Stroustrup" }),
    );
    assert.equal(greeted.firstName, "BJARNE");
    assert.equal(greeted.lastName, "STROUSTRUP");

    // Response-streaming
    const streamCall = client.invokeRemote(CountStream, 4);
    const counts = [];
    for await (const n of streamCall) {
      counts.push(n);
    }
    assert.deepEqual(counts, [0, 100, 200, 300]);
    assert.equal((await streamCall.headers).get("x-stream-hdr"), "count-cc");
    assert.equal((await streamCall.trailers).get("x-stream-trl"), "total:4");

    // Request-streaming
    const sum = await client.invokeRemote(SumStream, [11, 22, 33, 44]);
    assert.equal(sum, 110);

    // Bidirectional streaming
    const bidi = client.openStream(ChatBidi);
    await bidi.write("hello");
    await bidi.write("cpp");
    bidi.end();
    const bidiOut = [];
    for await (const item of bidi) {
      bidiOut.push(item);
    }
    assert.deepEqual(bidiOut, ["cc:HELLO", "cc:CPP"]);

    // Structured RpcError detail serialized by C++ and decoded in TypeScript!
    let caught = null;
    try {
      await client.invokeRemote(FailDetailed, "from-ts");
    } catch (e) {
      caught = e;
    }
    assert.ok(caught instanceof RpcError);
    assert.equal(caught.code, "permission_denied");
    assert.equal(caught.message, "cc denied 100% 🔒 (from-ts)");
    assert.ok(caught.detail);
    const detailPerson = FullName.serializer.fromJsonCode(caught.detail);
    assert.equal(detailPerson.firstName, "Alan");
    assert.equal(detailPerson.lastName, "Turing");
    assert.equal(caught.headers.get("x-cc-err-trl"), "c1");

    // Built-in health check
    assert.equal(await client.checkHealth("interop"), "SERVING");
  } finally {
    await client.close();
  }
}

// 2. Early break cancellation in TS StreamingRpcClient -> C++ cancel_token
{
  const client = new StreamingRpcClient(url);
  try {
    const got = [];
    for await (const tick of client.invokeRemote(InfiniteTicks, 0)) {
      got.push(tick);
      if (got.length === 2) {
        break;
      }
    }
    assert.deepEqual(got, [0, 1]);
  } finally {
    await client.close();
  }
}

// 3. TypeScript WebStreamingRpcClient (browser fetch() over HTTP/1.1) -> C++ RpcServer
{
  const webClient = new WebStreamingRpcClient(url, {
    headers: { "x-from-ts": "web-fetch" },
  });
  const webUnary = await webClient.invokeRemote(EchoUnary, "browser");
  assert.equal(webUnary, "cc-echo:browser:web-fetch");

  const webStream = webClient.invokeRemote(CountStream, 3);
  const webItems = [];
  for await (const item of webStream) {
    webItems.push(item);
  }
  assert.deepEqual(webItems, [0, 100, 200]);
  assert.equal((await webStream.trailers).get("x-stream-trl"), "total:3");

  let webErr = null;
  try {
    await webClient.invokeRemote(FailDetailed, "web");
  } catch (e) {
    webErr = e;
  }
  assert.ok(webErr instanceof RpcError);
  assert.equal(webErr.code, "permission_denied");
  assert.ok(webErr.detail);
  assert.equal(FullName.serializer.fromJsonCode(webErr.detail).firstName, "Alan");
}

// 4. TypeScript SimpleRpcClient -> C++ RpcServer AND C++ HTTP/1.1 skir::service::Service
{
  const simple = new SimpleRpcClient(url, {
    headers: { "x-from-ts": "simple-ts" },
  });
  assert.equal(await simple.invokeRemote(EchoUnary, "spost"), "cc-echo:spost:simple-ts");
  assert.equal(
    await simple.invokeRemote(EchoUnary, "sget", { httpMethod: "GET" }),
    "cc-echo:sget:simple-ts",
  );
  await assert.rejects(
    () => simple.invokeRemote(FailDetailed, "simple-ts"),
    (err) => {
      assert.ok(err instanceof RpcError);
      assert.equal(err.code, "permission_denied");
      assert.ok(err.detail);
      assert.equal(FullName.serializer.fromJsonCode(err.detail).firstName, "Alan");
      return true;
    },
  );

  const listResp = await fetch(`${url}?list`);
  assert.equal(listResp.status, 200);
  const listJson = await listResp.json();
  const countEntry = listJson.methods.find((m) => m.method === "CountStream");
  assert.ok(countEntry);
  assert.equal(countEntry.responseStream, true);
  assert.equal(countEntry.requestStream, false);

  const simpleAgainstCcService = new SimpleRpcClient(h1Url);
  const ccH1Out = await simpleAgainstCcService.invokeRemote(
    GreetPerson,
    FullName.create({ firstName: "Alex", lastName: "Stepanov" }),
  );
  assert.equal(ccH1Out.firstName, "cc-h1:Alex");
  assert.equal(ccH1Out.lastName, "cc-h1:Stepanov");
}
)JS";

struct SubprocessHandle {
  pid_t pid = -1;
  int stdin_fd = -1;
  int stdout_fd = -1;
  int stderr_fd = -1;

  void CloseAndReap() {
    if (stdin_fd >= 0) {
      ::close(stdin_fd);
      stdin_fd = -1;
    }
    if (pid > 0) {
      int status = 0;
      bool exited = false;
      for (int i = 0; i < 50; ++i) {
        pid_t r = ::waitpid(pid, &status, WNOHANG);
        if (r == pid || r < 0) {
          exited = true;
          break;
        }
        absl::SleepFor(absl::Milliseconds(40));
      }
      if (!exited) {
        ::kill(pid, SIGKILL);
        ::waitpid(pid, &status, 0);
      }
      pid = -1;
    }
    if (stdout_fd >= 0) {
      ::close(stdout_fd);
      stdout_fd = -1;
    }
    if (stderr_fd >= 0) {
      ::close(stderr_fd);
      stderr_fd = -1;
    }
  }

  ~SubprocessHandle() { CloseAndReap(); }
};

std::string DrainFdNonBlocking(int fd) {
  std::string out;
  if (fd < 0) {
    return out;
  }
  int flags = ::fcntl(fd, F_GETFL, 0);
  if (flags >= 0) {
    ::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  }
  char buf[4096];
  while (true) {
    ssize_t n = ::read(fd, buf, sizeof(buf));
    if (n > 0) {
      out.append(buf, static_cast<size_t>(n));
    } else {
      break;
    }
  }
  return out;
}

bool ReadLineWithTimeout(int fd, absl::Duration timeout, std::string *line) {
  line->clear();
  const absl::Time deadline = absl::Now() + timeout;
  while (absl::Now() < deadline) {
    const int64_t rem_ms =
        std::max<int64_t>(1, absl::ToInt64Milliseconds(deadline - absl::Now()));
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int rc = ::poll(&pfd, 1, static_cast<int>(rem_ms));
    if (rc < 0) {
      if (errno == EINTR) {
        continue;
      }
      return false;
    }
    if (rc == 0) {
      return false;
    }
    char ch = 0;
    ssize_t n = ::read(fd, &ch, 1);
    if (n <= 0) {
      return !line->empty();
    }
    if (ch == '\n') {
      if (!line->empty() && line->back() == '\r') {
        line->pop_back();
      }
      return true;
    }
    line->push_back(ch);
  }
  return false;
}

bool SpawnNodeProcess(
    const std::string &node_bin, const std::string &script,
    const std::vector<std::pair<std::string, std::string>> &extra_env,
    SubprocessHandle *out) {
  int in_pipe[2] = {-1, -1};
  int out_pipe[2] = {-1, -1};
  int err_pipe[2] = {-1, -1};
  if (::pipe(in_pipe) != 0 || ::pipe(out_pipe) != 0 || ::pipe(err_pipe) != 0) {
    return false;
  }

  pid_t pid = ::fork();
  if (pid < 0) {
    return false;
  }
  if (pid == 0) {
    ::dup2(in_pipe[0], STDIN_FILENO);
    ::dup2(out_pipe[1], STDOUT_FILENO);
    ::dup2(err_pipe[1], STDERR_FILENO);
    ::close(in_pipe[0]);
    ::close(in_pipe[1]);
    ::close(out_pipe[0]);
    ::close(out_pipe[1]);
    ::close(err_pipe[0]);
    ::close(err_pipe[1]);

    if (::chdir(SKIR_REPO_ROOT) != 0) {
      ::_exit(126);
    }
    for (const auto &kv : extra_env) {
      ::setenv(kv.first.c_str(), kv.second.c_str(), 1);
    }
    ::execl(node_bin.c_str(), node_bin.c_str(), "--input-type=module", "-e",
            script.c_str(), static_cast<char *>(nullptr));
    ::_exit(127);
  }

  ::close(in_pipe[0]);
  ::close(out_pipe[1]);
  ::close(err_pipe[1]);
  out->pid = pid;
  out->stdin_fd = in_pipe[1];
  out->stdout_fd = out_pipe[0];
  out->stderr_fd = err_pipe[0];
  return true;
}

// Minimal local HTTP/1.1 wrapper around `skir::service::Service<>` for testing
// `SimpleRpcClient` interop against embedded C++ `skir::service::Service`.
class LocalEmbeddedHttp1Server {
public:
  explicit LocalEmbeddedHttp1Server(skir::service::Service<> *service)
      : service_(service) {}

  ~LocalEmbeddedHttp1Server() { Stop(); }

  bool Start() {
    listen_fd_ = ::socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd_ < 0) {
      return false;
    }
    int one = 1;
    ::setsockopt(listen_fd_, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    std::memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (::bind(listen_fd_, reinterpret_cast<struct sockaddr *>(&addr),
               sizeof(addr)) != 0 ||
        ::listen(listen_fd_, 32) != 0) {
      ::close(listen_fd_);
      listen_fd_ = -1;
      return false;
    }
    socklen_t len = sizeof(addr);
    ::getsockname(listen_fd_, reinterpret_cast<struct sockaddr *>(&addr), &len);
    port_ = ntohs(addr.sin_port);
    running_.store(true);
    thread_ = std::thread([this]() { AcceptLoop(); });
    return true;
  }

  void Stop() {
    if (!running_.exchange(false)) {
      return;
    }
    if (listen_fd_ >= 0) {
      ::shutdown(listen_fd_, SHUT_RDWR);
      ::close(listen_fd_);
      listen_fd_ = -1;
    }
    if (thread_.joinable()) {
      thread_.join();
    }
  }

  std::string url() const {
    return absl::StrCat("http://127.0.0.1:", port_, "/");
  }

private:
  void AcceptLoop() {
    while (running_.load()) {
      struct pollfd pfd;
      pfd.fd = listen_fd_;
      pfd.events = POLLIN;
      pfd.revents = 0;
      if (::poll(&pfd, 1, 50) <= 0) {
        continue;
      }
      int cfd = ::accept(listen_fd_, nullptr, nullptr);
      if (cfd < 0) {
        continue;
      }
      HandleClient(cfd);
      ::close(cfd);
    }
  }

  void HandleClient(int cfd) {
    std::string buf;
    char tmp[4096];
    size_t header_end = std::string::npos;
    while (header_end == std::string::npos) {
      ssize_t n = ::recv(cfd, tmp, sizeof(tmp), 0);
      if (n <= 0) {
        return;
      }
      buf.append(tmp, static_cast<size_t>(n));
      header_end = buf.find("\r\n\r\n");
    }
    const std::string header_block = buf.substr(0, header_end);
    std::vector<absl::string_view> lines = absl::StrSplit(header_block, "\r\n");
    if (lines.empty()) {
      return;
    }
    std::vector<absl::string_view> req_parts = absl::StrSplit(lines[0], ' ');
    if (req_parts.size() < 2) {
      return;
    }
    const absl::string_view method = req_parts[0];
    const absl::string_view target = req_parts[1];
    size_t content_len = 0;
    Headers headers;
    for (size_t i = 1; i < lines.size(); ++i) {
      size_t colon = lines[i].find(':');
      if (colon == absl::string_view::npos) {
        continue;
      }
      absl::string_view k =
          absl::StripAsciiWhitespace(lines[i].substr(0, colon));
      absl::string_view v =
          absl::StripAsciiWhitespace(lines[i].substr(colon + 1));
      headers.Insert(k, v);
      if (absl::EqualsIgnoreCase(k, "content-length")) {
        (void)absl::SimpleAtoi(v, &content_len);
      }
    }
    std::string body = buf.substr(header_end + 4);
    while (body.size() < content_len) {
      ssize_t n = ::recv(cfd, tmp, sizeof(tmp), 0);
      if (n <= 0) {
        break;
      }
      body.append(tmp, static_cast<size_t>(n));
    }
    if (method == "GET") {
      size_t q = target.find('?');
      auto decoded = skir::service::DecodeUrlQueryString(
          q == absl::string_view::npos ? "" : target.substr(q + 1));
      body = decoded.ok() ? *decoded : "";
    } else if (body.size() > content_len) {
      body.resize(content_len);
    }

    skir::service::RawResponse raw = service_->HandleRequest(body, headers);
    std::string resp = absl::StrCat(
        "HTTP/1.1 ", raw.status_code, " OK\r\nContent-Type: ", raw.content_type,
        "\r\nContent-Length: ", raw.data.size(), "\r\nConnection: close\r\n");
    for (const auto &[k, vals] : raw.headers.map()) {
      for (const std::string &v : vals) {
        absl::StrAppend(&resp, k, ": ", v, "\r\n");
      }
    }
    resp += "\r\n";
    resp += raw.data;
    size_t off = 0;
    while (off < resp.size()) {
      ssize_t w = ::send(cfd, resp.data() + off, resp.size() - off, 0);
      if (w <= 0) {
        break;
      }
      off += static_cast<size_t>(w);
    }
  }

  skir::service::Service<> *service_;
  int listen_fd_ = -1;
  int port_ = 0;
  std::atomic<bool> running_{false};
  std::thread thread_;
};

TEST(CrossLanguageInteropTest, CppClientsAgainstTypeScriptServers) {
  const std::string node_bin = FindNodeBinary();
  const std::string ts_dist = absl::StrCat(
      SKIR_REPO_ROOT, "/client-libraries/typescript-rpc/dist/esm/index.js");
  if (node_bin.empty() || !FileExists(ts_dist)) {
    GTEST_SKIP() << "Requires Node.js and built TypeScript packages in "
                    "client-libraries/typescript-rpc/dist";
  }

  SubprocessHandle proc;
  const std::string script = absl::StrCat(kTsPreamble, kTsServerBody);
  ASSERT_TRUE(SpawnNodeProcess(node_bin, script, {}, &proc));

  std::string ready_line;
  ASSERT_TRUE(
      ReadLineWithTimeout(proc.stdout_fd, absl::Seconds(10), &ready_line))
      << "TypeScript server stderr:\n"
      << DrainFdNonBlocking(proc.stderr_fd);
  ASSERT_TRUE(absl::StartsWith(ready_line, "READY "))
      << "Unexpected ready line: " << ready_line << "\n"
      << DrainFdNonBlocking(proc.stderr_fd);

  const std::vector<std::string> parts = absl::StrSplit(ready_line, ' ');
  ASSERT_EQ(parts.size(), 3u);
  const std::string &ts_url = parts[1];
  const std::string &ts_h1_url = parts[2];

  // 1. C++ StreamingRpcClient (identity, gzip, deflate) -> TypeScript RpcServer
  for (const std::string &codec :
       std::vector<std::string>{"identity", "gzip", "deflate"}) {
    StreamingRpcClientOptions opts;
    if (codec != "identity") {
      opts.request_compression = codec;
    }
    opts.min_compression_bytes = 16;
    opts.default_headers = {{"x-from-cc", absl::StrCat("cc-", codec)}};

    StreamingRpcClient client(ts_url, opts);

    Headers seen_hdrs;
    Headers seen_trls;
    std::string big_msg;
    for (int i = 0; i < 15; ++i) {
      absl::StrAppend(&big_msg, "msg-", codec, "-");
    }

    CallOptions call_opts;
    call_opts.on_headers = [&](const Headers &h) { seen_hdrs = h; };
    call_opts.on_trailers = [&](const Headers &t) { seen_trls = t; };
    auto unary = client.InvokeRemote(kEchoUnary, big_msg, call_opts);
    ASSERT_TRUE(unary.ok()) << unary.error();
    EXPECT_EQ(*unary, absl::StrCat("ts-echo:", big_msg, ":cc-", codec));
    EXPECT_EQ(seen_hdrs.GetFirst("x-from-ts-hdr"),
              absl::StrCat("hdr:cc-", codec));
    EXPECT_EQ(seen_trls.GetFirst("x-from-ts-trl"),
              absl::StrCat("trl:cc-", codec));

    // Struct RPC
    auto person =
        client.InvokeRemote(kGreetPerson, FullName{"Katherine", "Johnson"});
    ASSERT_TRUE(person.ok()) << person.error();
    EXPECT_EQ(*person, (FullName{"KATHERINE", "JOHNSON"}));

    // Response-streaming
    auto stream_call = client.InvokeRemote(kCountStream, 4);
    std::vector<int32_t> items;
    while (true) {
      auto next = stream_call.Next();
      ASSERT_TRUE(next.ok()) << next.error();
      if (!next->has_value()) {
        break;
      }
      items.push_back(**next);
    }
    EXPECT_EQ(items, (std::vector<int32_t>{0, 10, 20, 30}));
    ASSERT_TRUE(stream_call.Headers().ok());
    ASSERT_TRUE(stream_call.Trailers().ok());
    EXPECT_EQ(stream_call.Headers()->GetFirst("x-stream-hdr"), "count-ts");
    EXPECT_EQ(stream_call.Trailers()->GetFirst("x-stream-trl"), "total:4");

    // Request-streaming (both batch InvokeRemote and push OpenStream)
    auto sum_batch =
        client.InvokeRemote(kSumStream, std::vector<int32_t>{5, 15, 25});
    ASSERT_TRUE(sum_batch.ok()) << sum_batch.error();
    EXPECT_EQ(*sum_batch, 45);

    auto sum_push = client.OpenStream(kSumStream);
    ASSERT_TRUE(sum_push.Write(10).ok());
    ASSERT_TRUE(sum_push.Write(20).ok());
    ASSERT_TRUE(sum_push.Write(30).ok());
    auto sum_push_res = sum_push.Finish();
    ASSERT_TRUE(sum_push_res.ok()) << sum_push_res.error();
    EXPECT_EQ(*sum_push_res, 60);

    // Bidirectional streaming (interleaved write & read)
    auto bidi = client.OpenStream(kChatBidi);
    ASSERT_TRUE(bidi.Write("hello").ok());
    auto r1 = bidi.Next();
    ASSERT_TRUE(r1.ok() && r1->has_value());
    EXPECT_EQ(**r1, "ts:HELLO");

    ASSERT_TRUE(bidi.Write("typescript").ok());
    auto r2 = bidi.Next();
    ASSERT_TRUE(r2.ok() && r2->has_value());
    EXPECT_EQ(**r2, "ts:TYPESCRIPT");

    ASSERT_TRUE(bidi.CloseSend().ok());
    auto r_eof = bidi.Next();
    ASSERT_TRUE(r_eof.ok() && !r_eof->has_value());

    // Structured RpcError detail serialized in TypeScript and parsed in C++!
    auto fail = client.InvokeRemote(kFailDetailed, "cc-req");
    ASSERT_FALSE(fail.ok());
    const RpcError &err = fail.error();
    EXPECT_EQ(err.code(), RpcErrorCode::kResourceExhausted);
    EXPECT_EQ(err.message(), "ts quota 100% full 🚀 (cc-req)");
    auto parsed_detail = skir::Parse<FullName>(err.detail());
    ASSERT_TRUE(parsed_detail.ok()) << parsed_detail.status();
    EXPECT_EQ(*parsed_detail, (FullName{"Ada", "Lovelace"}));
    EXPECT_EQ(err.headers().GetFirst("x-ts-err-trl"), "t1");

    // Built-in health check & watch
    auto hc = client.CheckHealth("interop");
    ASSERT_TRUE(hc.ok()) << hc.error();
    EXPECT_EQ(*hc, ServingStatus::kServing);

    auto hw = client.WatchHealth("interop");
    auto hw_first = hw.Next();
    ASSERT_TRUE(hw_first.ok() && hw_first->has_value());
    EXPECT_EQ(**hw_first, ServingStatus::kServing);
    hw.Cancel();
  }

  // 2. Early stream destruction in C++ sends RST_STREAM(CANCEL) -> aborts TS
  // ctx.signal
  {
    StreamingRpcClient client(ts_url);
    std::vector<int32_t> got;
    {
      auto ticks = client.InvokeRemote(kInfiniteTicks, 0);
      while (got.size() < 2) {
        auto next = ticks.Next();
        ASSERT_TRUE(next.ok() && next->has_value());
        got.push_back(**next);
      }
      // `ticks` goes out of scope here, sending RST_STREAM(NGHTTP2_CANCEL).
    }
    EXPECT_EQ(got, (std::vector<int32_t>{0, 1}));

    std::string cancel_status = "false";
    for (int i = 0; i < 30; ++i) {
      auto st = client.InvokeRemote(kEchoUnary, "check_cancel");
      ASSERT_TRUE(st.ok()) << st.error();
      cancel_status = *st;
      if (cancel_status == "true") {
        break;
      }
      absl::SleepFor(absl::Milliseconds(30));
    }
    EXPECT_EQ(cancel_status, "true");
  }

  // 3. C++ SimpleRpcClient -> TS RpcServer AND TS HTTP/1.1 embedded Service
  {
    SimpleRpcClientOptions s_opts;
    s_opts.default_headers = {{"x-from-cc", "simple"}};
    SimpleRpcClient simple(ts_url, s_opts);

    auto p_res = simple.InvokeRemote(kEchoUnary, "p");
    ASSERT_TRUE(p_res.ok()) << p_res.error();
    EXPECT_EQ(*p_res, "ts-echo:p:simple");

    auto simple_fail = simple.InvokeRemote(kFailDetailed, "simple-cc");
    ASSERT_FALSE(simple_fail.ok());
    EXPECT_EQ(simple_fail.error().code(), RpcErrorCode::kResourceExhausted);
    auto simple_detail = skir::Parse<FullName>(simple_fail.error().detail());
    ASSERT_TRUE(simple_detail.ok()) << simple_detail.status();
    EXPECT_EQ(*simple_detail, (FullName{"Ada", "Lovelace"}));

    SimpleRpcClient simple_h1(ts_h1_url);
    auto h1_person =
        simple_h1.InvokeRemote(kGreetPerson, FullName{"Anders", "Hejlsberg"});
    ASSERT_TRUE(h1_person.ok()) << h1_person.error();
    EXPECT_EQ(*h1_person, (FullName{"ts-h1:Anders", "ts-h1:Hejlsberg"}));
  }

  proc.CloseAndReap();
}

TEST(CrossLanguageInteropTest, TypeScriptClientsAgainstCppServers) {
  const std::string node_bin = FindNodeBinary();
  const std::string ts_dist = absl::StrCat(
      SKIR_REPO_ROOT, "/client-libraries/typescript-rpc/dist/esm/index.js");
  if (node_bin.empty() || !FileExists(ts_dist)) {
    GTEST_SKIP() << "Requires Node.js and built TypeScript packages in "
                    "client-libraries/typescript-rpc/dist";
  }

  std::atomic<bool> cpp_cancelled{false};

  RpcServerOptions<> srv_opts;
  srv_opts.min_compression_bytes = 16;
  RpcServer<> server(std::move(srv_opts));
  server.SetHealthStatus("interop", ServingStatus::kServing);

  server.AddMethod(
      kEchoUnary,
      [](const std::string &req,
         ServerCallContext<> &ctx) -> RpcResult<std::string> {
        absl::string_view tag = ctx.request_headers.GetFirst("x-from-ts");
        if (tag.empty()) {
          tag = "none";
        }
        ctx.response_headers.Set("x-from-cc-hdr", absl::StrCat("hdr:", tag));
        ctx.response_trailers.Set("x-from-cc-trl", absl::StrCat("trl:", tag));
        return absl::StrCat("cc-echo:", req, ":", tag);
      });

  server.AddMethod(
      kGreetPerson,
      [](const FullName &p, ServerCallContext<> &) -> RpcResult<FullName> {
        return FullName{absl::AsciiStrToUpper(p.first_name),
                        absl::AsciiStrToUpper(p.last_name)};
      });

  server.AddResponseStreamingMethod(
      kCountStream,
      UsingStreamWriter<int32_t, int32_t>(
          [](const int32_t &n, ResponseStreamWriter<int32_t> &writer,
             ServerCallContext<> &ctx) -> RpcResult<void> {
            ctx.response_headers.Set("x-stream-hdr", "count-cc");
            ctx.response_trailers.Set("x-stream-trl",
                                      absl::StrCat("total:", n));
            for (int32_t i = 0; i < n; ++i) {
              RpcResult<void> w = writer.Write(i * 100);
              if (!w.ok()) {
                return w;
              }
            }
            return RpcResult<void>::Ok();
          }));

  server.AddRequestStreamingMethod(
      kSumStream,
      [](RequestStreamReader<int32_t> &reqs,
         ServerCallContext<> &) -> RpcResult<int32_t> {
        int32_t total = 0;
        while (true) {
          auto next = reqs.Next();
          if (!next.ok()) {
            return std::move(next).error();
          }
          if (!next->has_value()) {
            break;
          }
          total += **next;
        }
        return total;
      });

  server.AddBidiStreamingMethod(
      kChatBidi,
      [](RequestStreamReader<std::string> &reqs,
         ResponseStreamWriter<std::string> &writer,
         ServerCallContext<> &) -> RpcResult<void> {
        while (true) {
          auto next = reqs.Next();
          if (!next.ok()) {
            return std::move(next).error();
          }
          if (!next->has_value()) {
            break;
          }
          RpcResult<void> w =
              writer.Write(absl::StrCat("cc:", absl::AsciiStrToUpper(**next)));
          if (!w.ok()) {
            return w;
          }
        }
        return RpcResult<void>::Ok();
      });

  server.AddMethod(kFailDetailed,
                   [](const std::string &req,
                      ServerCallContext<> &ctx) -> RpcResult<std::string> {
                     ctx.response_trailers.Set("x-cc-err-trl", "c1");
                     return RpcError(
                                RpcErrorCode::kPermissionDenied,
                                absl::StrCat("cc denied 100% 🔒 (", req, ")"))
                         .WithDetail(
                             skir::ToDenseJson(FullName{"Alan", "Turing"}));
                   });

  server.AddResponseStreamingMethod(
      kInfiniteTicks,
      UsingStreamWriter<int32_t, int32_t>(
          [&cpp_cancelled](const int32_t &start,
                           ResponseStreamWriter<int32_t> &writer,
                           ServerCallContext<> &ctx) -> RpcResult<void> {
            auto reg = ctx.cancel_token.Register(
                [&cpp_cancelled]() { cpp_cancelled.store(true); });
            int32_t i = start;
            while (!ctx.IsCancelled()) {
              RpcResult<void> w = writer.Write(i++);
              if (!w.ok()) {
                break;
              }
              absl::SleepFor(absl::Milliseconds(40));
            }
            cpp_cancelled.store(true);
            return RpcResult<void>::Ok();
          }));

  ASSERT_TRUE(server.Start("127.0.0.1", 0).ok());

  // Also start an embedded HTTP/1.1 C++ `skir::service::Service<>`
  skir::service::Service<> cc_h1_service;
  cc_h1_service.AddMethod(
      kGreetPerson,
      [](const FullName &p, const Headers &) -> RpcResult<FullName> {
        return FullName{absl::StrCat("cc-h1:", p.first_name),
                        absl::StrCat("cc-h1:", p.last_name)};
      });
  LocalEmbeddedHttp1Server h1_server(&cc_h1_service);
  ASSERT_TRUE(h1_server.Start());

  SubprocessHandle proc;
  const std::string script = absl::StrCat(kTsPreamble, kTsClientBody);
  ASSERT_TRUE(SpawnNodeProcess(
      node_bin, script,
      {{"CC_SERVER_URL", server.url()}, {"CC_H1_SERVICE_URL", h1_server.url()}},
      &proc));
  ::close(proc.stdin_fd);
  proc.stdin_fd = -1;

  int status = 0;
  bool finished = false;
  for (int i = 0; i < 400; ++i) {
    pid_t r = ::waitpid(proc.pid, &status, WNOHANG);
    if (r == proc.pid) {
      finished = true;
      proc.pid = -1;
      break;
    }
    absl::SleepFor(absl::Milliseconds(50));
  }
  const std::string out_log = DrainFdNonBlocking(proc.stdout_fd);
  const std::string err_log = DrainFdNonBlocking(proc.stderr_fd);
  ASSERT_TRUE(finished) << "TypeScript client timed out!\nSTDOUT:\n"
                        << out_log << "\nSTDERR:\n"
                        << err_log;
  ASSERT_TRUE(WIFEXITED(status) && WEXITSTATUS(status) == 0)
      << "TypeScript clients failed against C++ servers (status=" << status
      << "):\nSTDOUT:\n"
      << out_log << "\nSTDERR:\n"
      << err_log;

  for (int i = 0; i < 40 && !cpp_cancelled.load(); ++i) {
    absl::SleepFor(absl::Milliseconds(25));
  }
  EXPECT_TRUE(cpp_cancelled.load());

  h1_server.Stop();
  server.Shutdown(absl::Seconds(1));
}

} // namespace
