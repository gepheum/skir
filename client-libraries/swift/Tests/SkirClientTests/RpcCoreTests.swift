import Foundation
import XCTest

@testable import SkirClient

final class RpcCoreTests: XCTestCase {

  // MARK: - Method Descriptors

  func testAllFourMethodDescriptors() {
    let unary = Method(
      name: "GetUser", number: 1,
      requestSerializer: Serializers.string, responseSerializer: Serializers.int32, doc: "Get user"
    )
    let respStream = ResponseStreamingMethod(
      name: "WatchUsers", number: 2,
      requestSerializer: Serializers.string, responseSerializer: Serializers.int32
    )
    let reqStream = RequestStreamingMethod(
      name: "UploadLogs", number: 3,
      requestSerializer: Serializers.string, responseSerializer: Serializers.int32
    )
    let bidi = BidiStreamingMethod(
      name: "Chat", number: 4,
      requestSerializer: Serializers.string, responseSerializer: Serializers.int32
    )

    let all: [any AnyMethod<String, Int32>] = [unary, respStream, reqStream, bidi]
    XCTAssertEqual(all.map(\.name), ["GetUser", "WatchUsers", "UploadLogs", "Chat"])
    XCTAssertEqual(all.map(\.number), [1, 2, 3, 4])
    XCTAssertEqual(all.map(\.requestStream), [false, false, true, true])
    XCTAssertEqual(all.map(\.responseStream), [false, true, false, true])
    XCTAssertEqual(unary.doc, "Get user")
    XCTAssertEqual(respStream.doc, "")
  }

  // MARK: - Headers

  func testHeadersOperations() {
    XCTAssertTrue(Headers.empty.isEmpty)
    XCTAssertNil(Headers.empty.get("x-test"))

    var h = Headers.of(("X-Request-Id", "req-1"), ("x-tag", "blue"))
    h.append("X-TAG", "green")
    XCTAssertEqual(h.get("x-request-id"), "req-1")
    XCTAssertEqual(h.getFirst("X-Tag"), "blue")
    XCTAssertEqual(h.getAll("x-tag"), ["blue", "green"])
    XCTAssertEqual(h.get("x-tag"), "blue, green")
    XCTAssertTrue(h.has("X-REQUEST-ID"))
    XCTAssertFalse(h.has("missing"))

    h.set("X-Tag", "red")
    XCTAssertEqual(h.getAll("x-tag"), ["red"])

    h.delete("x-request-id")
    XCTAssertFalse(h.has("x-request-id"))
    XCTAssertEqual(h.entries.count, 1)

    let base = Headers.fromMap(["a": "1", "b": "2"])
    let override = Headers.fromMultiMap(["B": ["20", "21"], "c": ["3"]])
    let overridden = base.overridden(with: override)
    XCTAssertEqual(overridden.getAll("a"), ["1"])
    XCTAssertEqual(overridden.getAll("b"), ["20", "21"])
    XCTAssertEqual(overridden.getAll("c"), ["3"])

    let merged = base.merged(with: Headers.of(("a", "10")))
    XCTAssertEqual(merged.getAll("a"), ["1", "10"])

    let dictLit: Headers = ["Authorization": "Bearer tok"]
    XCTAssertEqual(dictLit.get("authorization"), "Bearer tok")

    let multi = overridden.toMultiMap()
    XCTAssertEqual(multi["b"], ["20", "21"])
    XCTAssertEqual(
      Headers.of(("X-A", "1")),
      Headers.of(("x-a", "1"))
    )
  }

  // MARK: - RpcErrorCode & RpcError

  func testRpcErrorCodesRoundTrip() {
    XCTAssertEqual(RpcErrorCode.allCases.count, 16)
    for code in RpcErrorCode.allCases {
      XCTAssertEqual(RpcErrorCode.fromWireNumber(code.wireNumber), code)
      XCTAssertEqual(RpcErrorCode.fromCode(code.code), code)
      XCTAssertEqual(RpcErrorCode.fromCode(String(code.wireNumber)), code)
    }
    XCTAssertNil(RpcErrorCode.fromWireNumber(0))
    XCTAssertNil(RpcErrorCode.fromWireNumber(17))
    XCTAssertEqual(RpcErrorCode.notFound.httpStatus, 404)
    XCTAssertEqual(RpcErrorCode.unauthenticated.httpStatus, 401)
    XCTAssertEqual(RpcErrorCode.resourceExhausted.httpStatus, 429)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(400), .invalidArgument)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(422), .invalidArgument)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(408), .deadlineExceeded)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(504), .deadlineExceeded)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(502), .unavailable)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(503), .unavailable)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(418), .failedPrecondition)
    XCTAssertEqual(RpcErrorCode.fromHttpStatus(500), .internal)
  }

  func testRpcErrorTypedDetails() {
    XCTAssertEqual(skirErrorDetailTypeId(for: Serializers.string), "primitive:string")
    XCTAssertEqual(skirErrorDetailTypeId(for: Serializers.int32), "primitive:int32")

    let err = RpcError(.resourceExhausted, "quota exceeded", headers: ["x-retry": "1000"])
      .withDetail(Serializers.string, "user:42")
      .withDetail(Serializers.int32, 100)
      .withDetail(Serializers.string, "second")

    XCTAssertEqual(err.getDetail(Serializers.string), "user:42")
    XCTAssertEqual(err.getDetails(Serializers.string), ["user:42", "second"])
    XCTAssertEqual(err.getDetail(Serializers.int32), 100)
    XCTAssertNil(err.getDetail(Serializers.bool))

    // Wire round-trip
    let encoded = encodeRpcErrorDetailsBase64(err.rawDetails)
    let decoded = decodeRpcErrorDetailsBase64(encoded)
    let reconstructed = RpcError(err.code, err.message, headers: err.headers, details: decoded)
    XCTAssertEqual(reconstructed.getDetails(Serializers.string), ["user:42", "second"])
    XCTAssertEqual(reconstructed.getDetail(Serializers.int32), 100)

    // Message percent encoding
    let tricky = "hello 世界\n100%!"
    let encMsg = encodeSkirStatusMessage(tricky)
    XCTAssertEqual(decodeSkirStatusMessage(encMsg), tricky)
  }

  // MARK: - Service

  func testServiceDispatchAndErrors() async throws {
    let echoMethod = Method(
      name: "Echo", number: 10,
      requestSerializer: Serializers.optional(Serializers.string),
      responseSerializer: Serializers.string,
      doc: "Echo optional string"
    )
    let failRpcMethod = Method(
      name: "FailRpc", number: 11,
      requestSerializer: Serializers.string,
      responseSerializer: Serializers.string
    )
    let failUnknownMethod = Method(
      name: "FailUnknown", number: 12,
      requestSerializer: Serializers.string,
      responseSerializer: Serializers.string
    )

    let service = try Service<String>(
      methods: [
        .init(echoMethod) { req, meta in
          "\(meta):\(req ?? "<nil>")"
        },
        .init(failRpcMethod) { req, _ in
          throw RpcError(.notFound, "missing \(req)")
            .withDetail(Serializers.string, "detail-\(req)")
        },
        .init(failUnknownMethod) { _, _ in
          throw SkirError("secret internal failure")
        },
      ],
      errorLogger: { _ in }
    )

    // Studio & List
    let studioResp = await service.handleRequest("studio", meta: "u1")
    XCTAssertEqual(studioResp.statusCode, 200)
    XCTAssertTrue(studioResp.data.contains("skir-studio-app"))

    let listResp = await service.handleRequest("list", meta: "u1")
    XCTAssertEqual(listResp.statusCode, 200)
    XCTAssertTrue(listResp.data.contains("\"Echo\""))

    // Colon format
    let colonResp = await service.handleRequest("Echo:10::\"hi\"", meta: "u1")
    XCTAssertEqual(colonResp.statusCode, 200)
    XCTAssertEqual(colonResp.data, "\"u1:hi\"")

    // JSON object format with null optional request
    let nullJsonResp = await service.handleRequest(
      #"{"method": "Echo", "request": null}"#, meta: "u2")
    XCTAssertEqual(nullJsonResp.statusCode, 200)
    XCTAssertEqual(nullJsonResp.data, "\"u2:<nil>\"")

    // RpcError returns mapped HTTP status + structured headers
    let rpcErrResp = await service.handleRequest("FailRpc:11::\"abc\"", meta: "u1")
    XCTAssertEqual(rpcErrResp.statusCode, 404)
    XCTAssertEqual(rpcErrResp.data, "missing abc")
    XCTAssertEqual(rpcErrResp.headers.getFirst("skir-status"), "5")
    XCTAssertNotNil(rpcErrResp.headers.getFirst("skir-status-details-bin"))

    // Unknown error is masked by default
    let unknownErrResp = await service.handleRequest("FailUnknown:12::\"x\"", meta: "u1")
    XCTAssertEqual(unknownErrResp.statusCode, 500)
    XCTAssertEqual(unknownErrResp.data, "server error")
  }

  func testServiceMaxNestingDepth() async throws {
    let listMethod = Method(
      name: "EchoNested",
      number: 20,
      requestSerializer: Serializers.array(Serializers.array(Serializers.int32)),
      responseSerializer: Serializers.array(Serializers.array(Serializers.int32))
    )
    let service = try Service<Void>(
      methods: [
        .init(listMethod) { req, _ in req }
      ],
      maxNestingDepth: 2,
      errorLogger: { _ in }
    )

    // Colon-separated: depth 2 accepted
    let okColon = await service.handleRequest("EchoNested:20::[[1,2]]", meta: ())
    XCTAssertEqual(okColon.statusCode, 200)
    XCTAssertEqual(okColon.data, "[[1,2]]")

    // Colon-separated: depth 3 rejected with 400
    let deepColon = await service.handleRequest("EchoNested:20::[[[1]]]", meta: ())
    XCTAssertEqual(deepColon.statusCode, 400)
    XCTAssertTrue(deepColon.data.contains("Maximum JSON nesting depth"))

    // JSON object format: request depth 2 (outer object + 2 = 3) accepted
    let okJson = await service.handleRequest(
      #"{"method":"EchoNested","request":[[1,2]]}"#, meta: ())
    XCTAssertEqual(okJson.statusCode, 200)
    XCTAssertEqual(okJson.data, "[\n  [\n    1,\n    2\n  ]\n]")

    // JSON object format: request depth 3 (outer object + 3 = 4 > 3) rejected with 400
    let deepJson = await service.handleRequest(
      #"{"method":"EchoNested","request":[[[1]]]}"#, meta: ())
    XCTAssertEqual(deepJson.statusCode, 400)
    XCTAssertTrue(deepJson.data.contains("Maximum JSON nesting depth"))
  }

  func testServiceExposeSchema() async throws {
    let echoMethod = Method(
      name: "Echo",
      number: 30,
      requestSerializer: Serializers.string,
      responseSerializer: Serializers.string
    )

    // Default (exposeSchema: true)
    let defaultService = try Service<Void>(
      methods: [.init(echoMethod) { req, _ in "echo:\(req)" }],
      errorLogger: { _ in }
    )
    for query in ["list", "studio", ""] {
      let resp = await defaultService.handleRequest(query, meta: ())
      XCTAssertEqual(resp.statusCode, 200)
    }

    // exposeSchema: false
    let hiddenService = try Service<Void>(
      methods: [.init(echoMethod) { req, _ in "echo:\(req)" }],
      errorLogger: { _ in },
      exposeSchema: false
    )
    for query in ["list", "studio", ""] {
      let resp = await hiddenService.handleRequest(query, meta: ())
      XCTAssertEqual(resp.statusCode, 404)
      XCTAssertEqual(resp.contentType, "text/plain; charset=utf-8")
      XCTAssertEqual(resp.data, "not found")
    }
    let rpcResp = await hiddenService.handleRequest("Echo:30::\"hi\"", meta: ())
    XCTAssertEqual(rpcResp.statusCode, 200)
    XCTAssertEqual(rpcResp.data, "\"echo:hi\"")
  }

  // MARK: - SimpleRpcClient validation

  func testSimpleRpcClientValidation() async throws {
    XCTAssertThrowsError(try SimpleRpcClient(serviceUrl: "http://localhost:8080/api?foo=1"))
    XCTAssertThrowsError(try SimpleRpcClient(serviceUrl: "http://localhost:8080/api#frag"))
    XCTAssertThrowsError(try SimpleRpcClient(serviceUrl: "ftp://localhost:8080/api"))

    let client = try SimpleRpcClient(serviceUrl: "http://127.0.0.1:1/api")
    let m = Method(
      name: "Echo", number: 1,
      requestSerializer: Serializers.string, responseSerializer: Serializers.string
    )
    do {
      _ = try await client.invokeRemote(
        m, request: "hi",
        options: SimpleCallOptions(deadline: Date().addingTimeInterval(-1))
      )
      XCTFail("Expected deadlineExceeded")
    } catch let err as RpcError {
      XCTAssertEqual(err.code, .deadlineExceeded)
    }
    client.close()
  }
}
