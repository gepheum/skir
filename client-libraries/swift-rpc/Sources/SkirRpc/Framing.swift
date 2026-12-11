import Foundation
import SkirClient

/// Frame flag indicating the frame payload is compressed using the stream's `skir-encoding` codec.
public let skirFrameFlagCompressed: UInt8 = 0x01
/// Frame flag indicating a terminal End-Of-Stream UTF-8 JSON status/trailers envelope.
public let skirFrameFlagEndStream: UInt8 = 0x02

/// Default maximum message size (4 MiB) for both sending and receiving.
public let defaultMaxMessageBytes: Int = 4 * 1024 * 1024
/// Default minimum payload size (256 bytes) before outbound compression is applied.
public let defaultMinCompressionBytes: Int = 256

/// A decoded 5-byte length-prefixed SkirRPC frame.
public struct DecodedFrame: Sendable {
  public let isEndOfStream: Bool
  public let payload: [UInt8]

  public init(isEndOfStream: Bool, payload: [UInt8]) {
    self.isEndOfStream = isEndOfStream
    self.payload = payload
  }
}

/// Terminal End-Of-Stream JSON envelope sent by `RpcServer` as the final `0x02` frame.
public struct EndOfStreamPayload: Sendable {
  /// Wire status number (`0` = OK, `1..16` = canonical `RpcErrorCode`).
  public let code: Int
  /// Optional human-readable error message.
  public let message: String?
  /// Optional UTF-8 error detail string.
  public let detail: String?
  /// Optional response trailing headers.
  public let trailers: Headers

  public init(
    code: Int = 0,
    message: String? = nil,
    detail: String? = nil,
    trailers: Headers = .empty
  ) {
    self.code = code
    self.message = message
    self.detail = detail
    self.trailers = trailers
  }

  /// Encodes this envelope into compact UTF-8 JSON bytes.
  public func encodeJson() -> [UInt8] {
    var obj: [String: Any] = ["code": code]
    if let message, !message.isEmpty {
      obj["message"] = message
    }
    if let detail, !detail.isEmpty {
      obj["detail"] = detail
    }
    if !trailers.isEmpty {
      obj["trailers"] = trailers.toMultiMap()
    }
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else {
      return Array("{\"code\":\(code)}".utf8)
    }
    return Array(data)
  }

  /// Decodes a UTF-8 JSON End-Of-Stream envelope.
  public static func decodeJson(_ bytes: [UInt8]) throws -> EndOfStreamPayload {
    guard let json = try? JSONSerialization.jsonObject(with: Data(bytes)),
      let obj = json as? [String: Any]
    else {
      throw RpcError(.dataLoss, "Malformed End-Of-Stream JSON envelope")
    }
    let code: Int
    if let num = obj["code"] as? Int {
      code = num
    } else if let num = obj["code"] as? NSNumber {
      code = num.intValue
    } else if let str = obj["code"] as? String, let parsed = RpcErrorCode.fromCode(str) {
      code = parsed.wireNumber
    } else {
      code = 0
    }
    let message = obj["message"] as? String
    let rawDetail = obj["detail"] as? String
    let detail = (rawDetail?.isEmpty == false) ? rawDetail : nil
    var trailers = Headers()
    if let rawTrailers = obj["trailers"] as? [String: Any] {
      for (k, v) in rawTrailers {
        if let arr = v as? [String] {
          for item in arr {
            trailers.append(k, item)
          }
        } else if let s = v as? String {
          trailers.append(k, s)
        }
      }
    }
    return EndOfStreamPayload(
      code: code,
      message: message,
      detail: detail,
      trailers: trailers
    )
  }
}

/// Encodes a message or End-Of-Stream payload into a 5-byte length-prefixed SkirRPC frame.
public func encodeSkirFrame(
  payload: [UInt8],
  isEndOfStream: Bool = false,
  codec: any CompressionCodec = IdentityCodec(),
  minCompressionBytes: Int = defaultMinCompressionBytes,
  maxSendMessageBytes: Int = defaultMaxMessageBytes
) throws -> [UInt8] {
  if !isEndOfStream && payload.count > maxSendMessageBytes {
    throw RpcError(
      .resourceExhausted,
      "Outbound message size \(payload.count) exceeds limit of \(maxSendMessageBytes) bytes"
    )
  }
  var flags: UInt8 = isEndOfStream ? skirFrameFlagEndStream : 0x00
  let wirePayload: [UInt8]
  if codec.name != "identity" && payload.count >= minCompressionBytes {
    wirePayload = try codec.compress(payload)
    flags |= skirFrameFlagCompressed
  } else {
    wirePayload = payload
  }
  let len = UInt32(wirePayload.count)
  var out = [UInt8]()
  out.reserveCapacity(5 + wirePayload.count)
  out.append(flags)
  out.append(UInt8((len >> 24) & 0xFF))
  out.append(UInt8((len >> 16) & 0xFF))
  out.append(UInt8((len >> 8) & 0xFF))
  out.append(UInt8(len & 0xFF))
  out.append(contentsOf: wirePayload)
  return out
}

/// Incremental streaming decoder for 5-byte length-prefixed `application/skir` frames.
public struct FrameDecoder: Sendable {
  private var buffer: [UInt8] = []
  private var readOffset: Int = 0
  private let codec: any CompressionCodec
  private let maxReceiveMessageBytes: Int

  public init(
    codec: any CompressionCodec = IdentityCodec(),
    maxReceiveMessageBytes: Int = defaultMaxMessageBytes
  ) {
    self.codec = codec
    self.maxReceiveMessageBytes = maxReceiveMessageBytes
  }

  /// Feeds raw bytes from the transport and returns all complete decoded frames.
  public mutating func push(_ chunk: [UInt8]) throws -> [DecodedFrame] {
    if !chunk.isEmpty {
      buffer.append(contentsOf: chunk)
    }
    var frames: [DecodedFrame] = []
    while true {
      let available = buffer.count - readOffset
      if available < 5 {
        break
      }
      let flags = buffer[readOffset]
      if (flags & ~UInt8(0x03)) != 0 {
        throw RpcError(.internal, "Unknown SkirRPC frame flags: 0x\(String(flags, radix: 16))")
      }
      let length = Int(
        (UInt32(buffer[readOffset + 1]) << 24)
          | (UInt32(buffer[readOffset + 2]) << 16)
          | (UInt32(buffer[readOffset + 3]) << 8)
          | UInt32(buffer[readOffset + 4])
      )
      if length > maxReceiveMessageBytes {
        throw RpcError(
          .resourceExhausted,
          "Inbound frame length \(length) exceeds limit of \(maxReceiveMessageBytes) bytes"
        )
      }
      if available < 5 + length {
        break
      }
      let start = readOffset + 5
      let end = start + length
      let rawPayload = Array(buffer[start..<end])
      readOffset = end

      let isCompressed = (flags & skirFrameFlagCompressed) != 0
      let isEndOfStream = (flags & skirFrameFlagEndStream) != 0
      let payload: [UInt8]
      if isCompressed {
        if codec.name == "identity" {
          throw RpcError(
            .internal,
            "Received compressed SkirRPC frame but no skir-encoding codec was negotiated"
          )
        }
        payload = try codec.decompress(rawPayload, maxBytes: maxReceiveMessageBytes)
      } else {
        payload = rawPayload
      }
      frames.append(DecodedFrame(isEndOfStream: isEndOfStream, payload: payload))
    }

    // Compact buffer if we've consumed data.
    if readOffset > 0 {
      if readOffset == buffer.count {
        buffer.removeAll(keepingCapacity: true)
        readOffset = 0
      } else if readOffset > 4096 {
        buffer.removeFirst(readOffset)
        readOffset = 0
      }
    }
    return frames
  }

  /// Verifies that no partial truncated frame bytes remain at EOF.
  public func finish() throws {
    let remaining = buffer.count - readOffset
    if remaining > 0 {
      throw RpcError(
        .dataLoss,
        "Truncated SkirRPC frame at end of stream (\(remaining) leftover byte(s))"
      )
    }
  }
}
