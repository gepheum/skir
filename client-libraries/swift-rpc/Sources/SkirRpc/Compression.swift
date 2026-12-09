import Foundation
import SkirClient

#if canImport(zlib)
  import zlib
#else
  import CSkirZlib
#endif

/// Pluggable message-level compression codec for SkirRPC framed streams.
public protocol CompressionCodec: Sendable {
  /// Wire name sent in `skir-encoding` / `skir-accept-encoding` headers (e.g. `"gzip"`, `"deflate"`).
  var name: String { get }

  /// Compresses `data`.
  func compress(_ data: [UInt8]) throws -> [UInt8]

  /// Decompresses `data`, aborting immediately with `RpcError(.resourceExhausted, ...)`
  /// if the uncompressed output exceeds `maxBytes`.
  func decompress(_ data: [UInt8], maxBytes: Int) throws -> [UInt8]
}

/// No-op identity codec.
public struct IdentityCodec: CompressionCodec {
  public let name = "identity"
  public init() {}

  public func compress(_ data: [UInt8]) throws -> [UInt8] {
    data
  }

  public func decompress(_ data: [UInt8], maxBytes: Int) throws -> [UInt8] {
    if data.count > maxBytes {
      throw RpcError(
        .resourceExhausted,
        "Decompressed message size exceeds limit of \(maxBytes) bytes"
      )
    }
    return data
  }
}

/// Built-in `gzip` compression codec backed by zlib, with streaming zip-bomb protection.
public struct GzipCodec: CompressionCodec {
  public let name = "gzip"
  public init() {}

  public func compress(_ data: [UInt8]) throws -> [UInt8] {
    try zlibCompress(data, windowBits: 15 + 16)
  }

  public func decompress(_ data: [UInt8], maxBytes: Int) throws -> [UInt8] {
    try zlibDecompress(data, windowBits: 15 + 16, maxBytes: maxBytes)
  }
}

/// Built-in `deflate` (zlib-wrapped RFC 1950) compression codec with streaming zip-bomb protection.
public struct DeflateCodec: CompressionCodec {
  public let name = "deflate"
  public init() {}

  public func compress(_ data: [UInt8]) throws -> [UInt8] {
    try zlibCompress(data, windowBits: 15)
  }

  public func decompress(_ data: [UInt8], maxBytes: Int) throws -> [UInt8] {
    try zlibDecompress(data, windowBits: 15, maxBytes: maxBytes)
  }
}

/// Registry of compression codecs indexed by lowercase wire name.
public struct CompressionRegistry: Sendable {
  private var codecs: [String: any CompressionCodec]

  public init(customCodecs: [any CompressionCodec] = []) {
    var map: [String: any CompressionCodec] = [
      "identity": IdentityCodec(),
      "gzip": GzipCodec(),
      "deflate": DeflateCodec(),
    ]
    for codec in customCodecs {
      map[codec.name.lowercased()] = codec
    }
    self.codecs = map
  }

  public func codec(named name: String) -> (any CompressionCodec)? {
    codecs[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
  }

  /// Comma-separated `skir-accept-encoding` header value listing all non-identity codecs.
  public var acceptEncodingHeader: String {
    codecs.keys.filter { $0 != "identity" }.sorted().joined(separator: ", ")
  }

  /// Negotiates a response encoding given the server's preferred encoding and the client's
  /// `skir-accept-encoding` header.
  public func negotiateResponseCodec(
    preferred: String,
    clientAcceptEncoding: String?
  ) -> any CompressionCodec {
    let pref = preferred.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard pref != "identity", !pref.isEmpty, let codec = codecs[pref] else {
      return IdentityCodec()
    }
    guard let accept = clientAcceptEncoding, !accept.isEmpty else {
      return IdentityCodec()
    }
    let accepted = Set(
      accept.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      }
    )
    if accepted.contains(pref) {
      return codec
    }
    return IdentityCodec()
  }
}

// MARK: - Zlib helpers

private func zlibCompress(_ input: [UInt8], windowBits: Int32) throws -> [UInt8] {
  var stream = z_stream()
  let initRet = deflateInit2_(
    &stream,
    Z_DEFAULT_COMPRESSION,
    Z_DEFLATED,
    windowBits,
    8,
    Z_DEFAULT_STRATEGY,
    ZLIB_VERSION,
    Int32(MemoryLayout<z_stream>.size)
  )
  guard initRet == Z_OK else {
    throw RpcError(.internal, "zlib deflateInit2 failed with status \(initRet)")
  }
  defer { deflateEnd(&stream) }

  var output: [UInt8] = []
  let chunkSize = 16_384
  var chunk = [UInt8](repeating: 0, count: chunkSize)

  try input.withUnsafeBytes { inBuf in
    stream.next_in =
      inBuf.baseAddress.map {
        UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: Bytef.self))
      }
    stream.avail_in = uInt(input.count)

    var status: Int32 = Z_OK
    repeat {
      try chunk.withUnsafeMutableBytes { outBuf in
        stream.next_out = outBuf.baseAddress?.assumingMemoryBound(to: Bytef.self)
        stream.avail_out = uInt(chunkSize)
        status = deflate(&stream, Z_FINISH)
        if status == Z_STREAM_ERROR {
          throw RpcError(.internal, "zlib deflate failed")
        }
        let produced = chunkSize - Int(stream.avail_out)
        if produced > 0 {
          output.append(contentsOf: outBuf.prefix(produced))
        }
      }
    } while status != Z_STREAM_END
  }
  return output
}

private func zlibDecompress(_ input: [UInt8], windowBits: Int32, maxBytes: Int) throws -> [UInt8] {
  var stream = z_stream()
  let initRet = inflateInit2_(
    &stream,
    windowBits,
    ZLIB_VERSION,
    Int32(MemoryLayout<z_stream>.size)
  )
  guard initRet == Z_OK else {
    throw RpcError(.internal, "zlib inflateInit2 failed with status \(initRet)")
  }
  defer { inflateEnd(&stream) }

  var output: [UInt8] = []
  let chunkSize = 16_384
  var chunk = [UInt8](repeating: 0, count: chunkSize)
  let hardLimit = maxBytes + 1

  try input.withUnsafeBytes { inBuf in
    stream.next_in =
      inBuf.baseAddress.map {
        UnsafeMutablePointer(mutating: $0.assumingMemoryBound(to: Bytef.self))
      }
    stream.avail_in = uInt(input.count)

    var status: Int32 = Z_OK
    repeat {
      try chunk.withUnsafeMutableBytes { outBuf in
        stream.next_out = outBuf.baseAddress?.assumingMemoryBound(to: Bytef.self)
        stream.avail_out = uInt(chunkSize)
        status = inflate(&stream, Z_NO_FLUSH)
        switch status {
        case Z_OK, Z_STREAM_END:
          let produced = chunkSize - Int(stream.avail_out)
          if output.count + produced > maxBytes {
            throw RpcError(
              .resourceExhausted,
              "Decompressed message size exceeds maximum of \(maxBytes) bytes"
            )
          }
          if produced > 0 {
            output.append(contentsOf: outBuf.prefix(produced))
          }
        case Z_BUF_ERROR:
          if stream.avail_in == 0 {
            throw RpcError(.dataLoss, "Truncated compressed SkirRPC frame")
          }
        default:
          throw RpcError(.dataLoss, "Failed to decompress SkirRPC frame (zlib status \(status))")
        }
      }
      if output.count >= hardLimit {
        throw RpcError(
          .resourceExhausted,
          "Decompressed message size exceeds maximum of \(maxBytes) bytes"
        )
      }
    } while status != Z_STREAM_END
  }
  return output
}
