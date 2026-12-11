import Foundation
import SkirClient
import XCTest

@testable import SkirRpc

final class WireProtocolTests: XCTestCase {
  func testTimeoutEncodeDecode() {
    XCTAssertEqual(encodeSkirTimeout(0.5), "500m")
    XCTAssertEqual(encodeSkirTimeout(1.0), "1000m")
    XCTAssertEqual(parseSkirTimeout("500m"), 0.5)
    XCTAssertEqual(parseSkirTimeout("2S"), 2.0)
    XCTAssertEqual(parseSkirTimeout("3M"), 180.0)
    XCTAssertEqual(parseSkirTimeout("1H"), 3600.0)
    XCTAssertEqual(parseSkirTimeout("1000u"), 0.001)
    XCTAssertEqual(parseSkirTimeout("1000000n"), 0.001)
    XCTAssertNil(parseSkirTimeout(""))
    XCTAssertNil(parseSkirTimeout("abc"))
    XCTAssertNil(parseSkirTimeout("10X"))
  }

  func testGzipAndDeflateRoundTripAndZipBombProtection() throws {
    let payload = Array(String(repeating: "skir-rpc-compression-test-", count: 100).utf8)
    for codec in [GzipCodec() as any CompressionCodec, DeflateCodec() as any CompressionCodec] {
      let compressed = try codec.compress(payload)
      XCTAssertLessThan(compressed.count, payload.count)
      let decompressed = try codec.decompress(compressed, maxBytes: 10_000)
      XCTAssertEqual(decompressed, payload)

      // Zip bomb protection: small limit must throw resourceExhausted
      XCTAssertThrowsError(try codec.decompress(compressed, maxBytes: 100)) { err in
        guard let rpcErr = err as? RpcError else {
          XCTFail("Expected RpcError, got \(err)")
          return
        }
        XCTAssertEqual(rpcErr.code, .resourceExhausted)
      }
    }
  }

  func testFrameEncodeDecodeAndTruncatedDataLoss() throws {
    let codec = GzipCodec()
    let bigPayload = Array(String(repeating: "A", count: 512).utf8)
    let frame1 = try encodeSkirFrame(payload: bigPayload, codec: codec, minCompressionBytes: 256)
    let eos = EndOfStreamPayload(
      code: 0,
      trailers: Headers.of(("x-trailer", "v1"), ("x-trailer", "v2"))
    )
    let frame2 = try encodeSkirFrame(
      payload: eos.encodeJson(), isEndOfStream: true, codec: codec, minCompressionBytes: 256
    )

    var decoder = FrameDecoder(codec: codec)
    // Feed byte-by-byte to test incremental reassembly
    var combined = frame1 + frame2
    var decoded: [DecodedFrame] = []
    while !combined.isEmpty {
      let chunk = Array(combined.prefix(7))
      combined.removeFirst(chunk.count)
      decoded.append(contentsOf: try decoder.push(chunk))
    }
    try decoder.finish()

    XCTAssertEqual(decoded.count, 2)
    XCTAssertFalse(decoded[0].isEndOfStream)
    XCTAssertEqual(decoded[0].payload, bigPayload)
    XCTAssertTrue(decoded[1].isEndOfStream)
    let parsedEos = try EndOfStreamPayload.decodeJson(decoded[1].payload)
    XCTAssertEqual(parsedEos.code, 0)
    XCTAssertNil(parsedEos.detail)
    XCTAssertEqual(parsedEos.trailers.getAll("x-trailer"), ["v1", "v2"])

    // Non-empty detail round-trips, empty detail is omitted
    let errEos = EndOfStreamPayload(
      code: RpcErrorCode.invalidArgument.wireNumber,
      message: "bad input",
      detail: "{\"field\":\"user_id\"}"
    )
    let errDecoded = try EndOfStreamPayload.decodeJson(errEos.encodeJson())
    XCTAssertEqual(errDecoded.code, RpcErrorCode.invalidArgument.wireNumber)
    XCTAssertEqual(errDecoded.message, "bad input")
    XCTAssertEqual(errDecoded.detail, "{\"field\":\"user_id\"}")

    let emptyDetailEos = EndOfStreamPayload(code: 3, message: "bad", detail: "")
    let emptyJson = String(decoding: emptyDetailEos.encodeJson(), as: UTF8.self)
    XCTAssertFalse(emptyJson.contains("\"detail\""))

    // Truncated trailing bytes must throw dataLoss
    var truncatedDecoder = FrameDecoder()
    _ = try truncatedDecoder.push([0x00, 0x00, 0x00])
    XCTAssertThrowsError(try truncatedDecoder.finish()) { err in
      XCTAssertEqual((err as? RpcError)?.code, .dataLoss)
    }
  }
}
