import Foundation
import SkirClient
import XCTest

@testable import SkirRpc

/// Bidirectional cross-language interoperability tests between Swift (`SkirRpc` / `SkirClient`)
/// and TypeScript (`client-libraries/typescript-rpc` / `client-libraries/typescript`).
final class CrossLanguageInteropTests: XCTestCase {

  private let echoMethod = SkirClient.Method(
    name: "Echo", number: 101,
    requestSerializer: Serializers.string, responseSerializer: Serializers.string
  )
  private let countStreamMethod = ResponseStreamingMethod(
    name: "CountStream", number: 102,
    requestSerializer: Serializers.int32, responseSerializer: Serializers.int32
  )
  private let sumStreamMethod = RequestStreamingMethod(
    name: "SumStream", number: 103,
    requestSerializer: Serializers.int32, responseSerializer: Serializers.int32
  )
  private let chatMethod = BidiStreamingMethod(
    name: "Chat", number: 104,
    requestSerializer: Serializers.string, responseSerializer: Serializers.string
  )
  private let failDetailMethod = SkirClient.Method(
    name: "FailDetail", number: 105,
    requestSerializer: Serializers.string, responseSerializer: Serializers.string
  )
  private let midStreamFailMethod = ResponseStreamingMethod(
    name: "MidStreamFail", number: 106,
    requestSerializer: Serializers.string, responseSerializer: Serializers.string
  )

  private func locateRepoRoot() -> URL? {
    // Package is at <repo>/client-libraries/swift-rpc
    var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for _ in 0..<8 {
      let tsRpc = dir.appendingPathComponent("client-libraries/typescript-rpc/dist/esm/index.js")
      if FileManager.default.fileExists(atPath: tsRpc.path) {
        return dir
      }
      dir = dir.deletingLastPathComponent()
    }
    return nil
  }

  // MARK: - Direction 1: Swift (StreamingRpcClient + SimpleRpcClient) -> TypeScript RpcServer

  func testSwiftClientsAgainstTypeScriptServer() async throws {
    guard let repoRoot = locateRepoRoot() else {
      throw XCTSkip("TypeScript skir-rpc dist not found; run npm run build first")
    }
    let tsRpcPath = repoRoot.appendingPathComponent(
      "client-libraries/typescript-rpc/dist/esm/index.js"
    ).path
    let tsClientPath = repoRoot.appendingPathComponent(
      "client-libraries/typescript/dist/esm/skir-client.js"
    ).path

    let serverScript = """
      import { RpcServer, RpcError } from \(jsonQuote(tsRpcPath));
      import { primitiveSerializer } from \(jsonQuote(tsClientPath));

      const strSer = primitiveSerializer("string");
      const i32Ser = primitiveSerializer("int32");

      const Echo = { name: "Echo", number: 101, requestSerializer: strSer, responseSerializer: strSer, doc: "" };
      const CountStream = { name: "CountStream", number: 102, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" };
      const SumStream = { name: "SumStream", number: 103, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" };
      const Chat = { name: "Chat", number: 104, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" };
      const FailDetail = { name: "FailDetail", number: 105, requestSerializer: strSer, responseSerializer: strSer, doc: "" };
      const MidStreamFail = { name: "MidStreamFail", number: 106, requestSerializer: strSer, responseSerializer: strSer, responseStream: true, doc: "" };

      const server = new RpcServer({
        basePath: "/interop",
        responseCompression: "gzip",
        minCompressionBytes: 32,
        errorLogger: () => {},
      });

      server.addMethod(Echo, async (req, ctx) => {
        const hdr = ctx.requestHeaders.get("x-client-lang") ?? "none";
        ctx.responseHeaders.set("x-server-lang", "typescript");
        ctx.responseTrailers.set("x-echo-trailer", "ts-ok");
        return `ts(${hdr}):${req}`;
      });

      server.addMethod(CountStream, async function* (n, ctx) {
        ctx.responseHeaders.set("x-count", String(n));
        ctx.flushResponseHeaders();
        for (let i = 0; i < n; i++) {
          if (ctx.signal.aborted) break;
          yield i;
        }
        ctx.responseTrailers.set("x-count-done", "1");
      });

      server.addMethod(SumStream, async (reqs, ctx) => {
        let sum = 0;
        for await (const v of reqs) sum += v;
        ctx.responseTrailers.set("x-sum-trailer", String(sum));
        return sum;
      });

      server.addMethod(Chat, async function* (reqs) {
        for await (const m of reqs) {
          yield `ts-reply:${m}`;
        }
      });

      server.addMethod(FailDetail, async (req) => {
        throw new RpcError("permission_denied", `denied:${req}`, {
          headers: { "x-err-src": "ts" },
        }).withDetail(strSer, `ts-detail:${req}`).withDetail(i32Ser, 777);
      });

      server.addMethod(MidStreamFail, async function* () {
        yield "ts-chunk-1";
        throw new RpcError("data_loss", "ts mid-stream failure").withDetail(strSer, "mid-ts");
      });

      const addr = await server.listen({ port: 0, host: "127.0.0.1" });
      process.stdout.write(`READY ${addr.url}\\n`);

      process.on("SIGTERM", async () => {
        await server.shutdown({ gracePeriodMs: 500 });
        process.exit(0);
      });
      """

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    proc.arguments = ["node", "--input-type=module", "-e", serverScript]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    defer {
      proc.terminate()
      proc.waitUntilExit()
    }

    // Read READY line
    let readyLine = await readFirstLine(from: outPipe.fileHandleForReading)
    guard readyLine.hasPrefix("READY ") else {
      let stderrStr =
        String(data: errPipe.fileHandleForReading.availableData, encoding: .utf8) ?? ""
      XCTFail("TypeScript server failed to start. stdout='\(readyLine)' stderr='\(stderrStr)'")
      return
    }
    let serverUrl = String(readyLine.dropFirst("READY ".count))

    let client = try StreamingRpcClient(
      target: serverUrl,
      defaultHeaders: ["x-client-lang": "swift"],
      requestCompression: "gzip",
      minCompressionBytes: 32
    )
    defer { Task { await client.close() } }

    // 1. Unary + gzip + headers + trailers
    let big = String(repeating: "swift-to-ts-", count: 10)
    let seenHeaders = InteropBox<Headers>(.empty)
    let seenTrailers = InteropBox<Headers>(.empty)
    let unaryRes = try await client.invokeRemote(
      echoMethod,
      request: big,
      options: CallOptions(
        onHeaders: { seenHeaders.set($0) },
        onTrailers: { seenTrailers.set($0) }
      )
    )
    XCTAssertEqual(unaryRes, "ts(swift):\(big)")
    XCTAssertEqual(seenHeaders.get().getFirst("x-server-lang"), "typescript")
    XCTAssertEqual(seenTrailers.get().getFirst("x-echo-trailer"), "ts-ok")

    // 2. Response streaming
    var counts: [Int32] = []
    let countCall = client.invokeRemote(countStreamMethod, request: 4)
    for try await v in countCall {
      counts.append(v)
    }
    XCTAssertEqual(counts, [0, 1, 2, 3])
    let cTrl = await countCall.trailers
    XCTAssertEqual(cTrl.getFirst("x-count-done"), "1")

    // 3. Request streaming
    let sum = try await client.invokeRemote(sumStreamMethod, requests: [5, 10, 15])
    XCTAssertEqual(sum, 30)

    // 4. Bidi streaming
    let duplex = client.openStream(chatMethod)
    try await duplex.write("alpha")
    try await duplex.write("beta")
    await duplex.end()
    var replies: [String] = []
    for try await r in duplex {
      replies.append(r)
    }
    XCTAssertEqual(replies, ["ts-reply:alpha", "ts-reply:beta"])

    // 5. Typed RpcError details (TS -> Swift)
    do {
      _ = try await client.invokeRemote(failDetailMethod, request: "secret")
      XCTFail("Expected RpcError")
    } catch let err as RpcError {
      XCTAssertEqual(err.code, .permissionDenied)
      XCTAssertEqual(err.message, "denied:secret")
      XCTAssertEqual(err.headers.getFirst("x-err-src"), "ts")
      XCTAssertEqual(err.getDetail(Serializers.string), "ts-detail:secret")
      XCTAssertEqual(err.getDetail(Serializers.int32), 777)
    }

    // 6. Mid-stream error (TS -> Swift)
    let mid = client.invokeRemote(midStreamFailMethod, request: "x")
    var midItems: [String] = []
    do {
      for try await item in mid {
        midItems.append(item)
      }
      XCTFail("Expected mid-stream RpcError")
    } catch let err as RpcError {
      XCTAssertEqual(midItems, ["ts-chunk-1"])
      XCTAssertEqual(err.code, .dataLoss)
      XCTAssertEqual(err.getDetail(Serializers.string), "mid-ts")
    }

    // 7. Health check (TS -> Swift)
    let health = try await client.checkHealth()
    XCTAssertEqual(health, .serving)

    // 8. SimpleRpcClient (HTTP/1.1) -> TypeScript RpcServer
    let simple = try SimpleRpcClient(
      serviceUrl: serverUrl,
      defaultHeaders: ["x-client-lang": "swift-simple"]
    )
    defer { simple.close() }
    let simpleRes = try await simple.invokeRemote(echoMethod, request: "hello")
    XCTAssertEqual(simpleRes, "ts(swift-simple):hello")
  }

  // MARK: - Direction 2: TypeScript (StreamingRpcClient, WebStreamingRpcClient, SimpleRpcClient) -> Swift RpcServer

  func testTypeScriptClientsAgainstSwiftServer() async throws {
    guard let repoRoot = locateRepoRoot() else {
      throw XCTSkip("TypeScript skir-rpc dist not found; run npm run build first")
    }
    let tsRpcPath = repoRoot.appendingPathComponent(
      "client-libraries/typescript-rpc/dist/esm/index.js"
    ).path
    let tsClientPath = repoRoot.appendingPathComponent(
      "client-libraries/typescript/dist/esm/skir-client.js"
    ).path

    let server = RpcServer<Void>(
      basePath: "/interop",
      responseCompression: "gzip",
      minCompressionBytes: 32,
      enableCors: true,
      errorLogger: { _ in }
    )
    server
      .addMethod(echoMethod) { req, ctx in
        let hdr = ctx.requestHeaders.getFirst("x-client-lang") ?? "none"
        ctx.responseHeaders.set("x-server-lang", "swift")
        ctx.responseTrailers.set("x-echo-trailer", "swift-ok")
        return "swift(\(hdr)):\(req)"
      }
      .addMethod(
        countStreamMethod,
        handler: usingStreamWriter { n, writer, ctx in
          ctx.responseHeaders.set("x-count", String(n))
          ctx.flushResponseHeaders()
          for i in 0..<n {
            writer.write(i)
          }
          ctx.responseTrailers.set("x-count-done", "1")
        }
      )
      .addMethod(sumStreamMethod) { reqs, ctx in
        var sum: Int32 = 0
        for try await v in reqs { sum += v }
        ctx.responseTrailers.set("x-sum-trailer", String(sum))
        return sum
      }
      .addMethod(
        chatMethod,
        handler: usingStreamWriter { reqs, writer, _ in
          for try await m in reqs {
            writer.write("swift-reply:\(m)")
          }
        }
      )
      .addMethod(failDetailMethod) { req, _ in
        throw RpcError(.permissionDenied, "denied:\(req)", headers: ["x-err-src": "swift"])
          .withDetail(Serializers.string, "swift-detail:\(req)")
          .withDetail(Serializers.int32, 888)
      }
      .addMethod(
        midStreamFailMethod,
        handler: usingStreamWriter { _, writer, _ in
          writer.write("swift-chunk-1")
          throw RpcError(.dataLoss, "swift mid-stream failure")
            .withDetail(Serializers.string, "mid-swift")
        }
      )

    let addr = try await server.listen()
    defer { Task { await server.shutdown(gracePeriod: 1.0) } }

    let clientScript = """
      import assert from "node:assert/strict";
      import {
        StreamingRpcClient,
        WebStreamingRpcClient,
        SimpleRpcClient,
        RpcError,
      } from \(jsonQuote(tsRpcPath));
      import { primitiveSerializer } from \(jsonQuote(tsClientPath));

      const url = \(jsonQuote(addr.url));
      const strSer = primitiveSerializer("string");
      const i32Ser = primitiveSerializer("int32");

      const Echo = { name: "Echo", number: 101, requestSerializer: strSer, responseSerializer: strSer, doc: "" };
      const CountStream = { name: "CountStream", number: 102, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" };
      const SumStream = { name: "SumStream", number: 103, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" };
      const Chat = { name: "Chat", number: 104, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" };
      const FailDetail = { name: "FailDetail", number: 105, requestSerializer: strSer, responseSerializer: strSer, doc: "" };
      const MidStreamFail = { name: "MidStreamFail", number: 106, requestSerializer: strSer, responseSerializer: strSer, responseStream: true, doc: "" };

      // 1. StreamingRpcClient (HTTP/2 h2c)
      const h2 = new StreamingRpcClient(url, {
        headers: { "x-client-lang": "ts-h2" },
        requestCompression: "gzip",
        minCompressionBytes: 32,
      });

      const big = "ts-to-swift-".repeat(10);
      let hdrVal = "";
      let trlVal = "";
      const echoRes = await h2.invokeRemote(Echo, big, {
        onHeaders: (h) => { hdrVal = h.get("x-server-lang") ?? ""; },
        onTrailers: (t) => { trlVal = t.get("x-echo-trailer") ?? ""; },
      });
      assert.equal(echoRes, `swift(ts-h2):${big}`);
      assert.equal(hdrVal, "swift");
      assert.equal(trlVal, "swift-ok");

      const counts = [];
      const cStream = h2.invokeRemote(CountStream, 4);
      for await (const v of cStream) counts.push(v);
      assert.deepEqual(counts, [0, 1, 2, 3]);

      const sum = await h2.invokeRemote(SumStream, [10, 20, 30]);
      assert.equal(sum, 60);

      const duplex = h2.openStream(Chat);
      await duplex.write("x");
      await duplex.write("y");
      duplex.end();
      const replies = [];
      for await (const r of duplex) replies.push(r);
      assert.deepEqual(replies, ["swift-reply:x", "swift-reply:y"]);

      await assert.rejects(
        () => h2.invokeRemote(FailDetail, "top-secret"),
        (err) => {
          assert(err instanceof RpcError);
          assert.equal(err.code, "permission_denied");
          assert.equal(err.getDetail(strSer), "swift-detail:top-secret");
          assert.equal(err.getDetail(i32Ser), 888);
          return true;
        },
      );

      const midItems = [];
      await assert.rejects(
        async () => {
          for await (const item of h2.invokeRemote(MidStreamFail, "go")) {
            midItems.push(item);
          }
        },
        (err) => {
          assert(err instanceof RpcError);
          assert.equal(err.code, "data_loss");
          assert.equal(err.getDetail(strSer), "mid-swift");
          return true;
        },
      );
      assert.deepEqual(midItems, ["swift-chunk-1"]);

      assert.equal(await h2.checkHealth(), "SERVING");
      await h2.close();

      // 2. WebStreamingRpcClient (HTTP/1.1 chunked application/skir)
      const web = new WebStreamingRpcClient(url, {
        headers: { "x-client-lang": "ts-web" },
      });
      assert.equal(await web.invokeRemote(Echo, "web-hi"), "swift(ts-web):web-hi");
      const webCounts = [];
      for await (const v of web.invokeRemote(CountStream, 3)) webCounts.push(v);
      assert.deepEqual(webCounts, [0, 1, 2]);

      // 3. SimpleRpcClient (HTTP/1.1 POST & GET)
      const simple = new SimpleRpcClient(url, {
        headers: { "x-client-lang": "ts-simple" },
      });
      assert.equal(await simple.invokeRemote(Echo, "post-hi"), "swift(ts-simple):post-hi");
      assert.equal(
        await simple.invokeRemote(Echo, "get-hi", { httpMethod: "GET" }),
        "swift(ts-simple):get-hi",
      );

      console.log("ALL_TS_INTEROP_OK");
      """

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    proc.arguments = ["node", "--input-type=module", "-e", clientScript]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()

    let outStr =
      String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let errStr =
      String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    XCTAssertEqual(
      proc.terminationStatus, 0,
      "TypeScript interop client failed.\nstdout:\n\(outStr)\nstderr:\n\(errStr)"
    )
    XCTAssertTrue(outStr.contains("ALL_TS_INTEROP_OK"))
  }

  private func jsonQuote(_ s: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: [s])
    let arrStr = String(data: data, encoding: .utf8)!
    return String(arrStr.dropFirst().dropLast())
  }

  private func readFirstLine(from handle: FileHandle) async -> String {
    await Task.detached {
      var data = Data()
      while true {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        data.append(chunk)
        if let nl = data.firstIndex(of: 0x0A) {
          return String(decoding: data[..<nl], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        }
      }
      return String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }.value
  }
}

private final class InteropBox<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: T
  init(_ value: T) { self.value = value }
  func get() -> T { lock.withLock { value } }
  func set(_ v: T) { lock.withLock { value = v } }
}
