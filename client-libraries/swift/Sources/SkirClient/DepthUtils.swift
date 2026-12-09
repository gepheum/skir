import Foundation

/// Rejects JSON whose container nesting exceeds `maxNestingDepth`, without recursive parsing.
/// Scalars have depth 0; arrays and objects add one level, even when empty.
/// This is a depth check, not a full JSON validator.
internal func expectDepthWithinLimit(_ jsonCode: String, maxNestingDepth: Int) throws {
  guard maxNestingDepth >= 0 else {
    throw SkirError("maxNestingDepth must be non-negative")
  }
  var depth = 0
  var inString = false
  var escaped = false
  for byte in jsonCode.utf8 {
    if inString {
      if escaped {
        escaped = false
      } else if byte == 0x5c {  // '\'
        escaped = true
      } else if byte == 0x22 {  // '"'
        inString = false
      }
    } else {
      switch byte {
      case 0x22:  // '"'
        inString = true
      case 0x5b, 0x7b:  // '[', '{'
        depth += 1
        guard depth <= maxNestingDepth else {
          throw SkirError("Maximum JSON nesting depth \(maxNestingDepth) exceeded")
        }
      case 0x5d, 0x7d:  // ']', '}'
        depth -= 1
        guard depth >= 0 else {
          throw SkirError("Unmatched JSON closing delimiter")
        }
      default:
        break
      }
    }
  }
  guard !inString && depth == 0 else {
    throw SkirError("Unterminated JSON string or container")
  }
}

/// Checks Skir binary data positioned after the `"skir"` prefix.
/// Leaves `bytes` unchanged. Binary arrays and value-bearing enum wrappers add
/// one nesting level; scalar values have depth 0.
internal func expectDepthWithinLimit(_ bytes: [UInt8], maxNestingDepth: Int) throws {
  guard maxNestingDepth >= 0 else {
    throw SkirError("maxNestingDepth must be non-negative")
  }
  var offset = 0
  var remaining: [Int64] = [1]
  while let last = remaining.last {
    if last == 0 {
      remaining.removeLast()
      continue
    }
    remaining[remaining.count - 1] = last - 1
    let wire = try readDepthByte(from: bytes, offset: &offset)
    let children: Int64
    switch wire {
    case 232, 236:
      try skipDepthBytes(2, in: bytes, offset: &offset)
      children = 0
    case 233, 237, 240:
      try skipDepthBytes(4, in: bytes, offset: &offset)
      children = 0
    case 234, 238, 239, 241:
      try skipDepthBytes(8, in: bytes, offset: &offset)
      children = 0
    case 235:
      try skipDepthBytes(1, in: bytes, offset: &offset)
      children = 0
    case 243, 245:
      let length = try decodeDepthNumber(from: bytes, offset: &offset)
      guard length >= 0, let intLength = Int(exactly: length) else {
        throw SkirError("Negative binary byte length")
      }
      try skipDepthBytes(intLength, in: bytes, offset: &offset)
      children = 0
    case 247, 251...254:
      children = 1
    case 248:
      children = 2
    case 249:
      children = 3
    case 250:
      let count = try decodeDepthNumber(from: bytes, offset: &offset)
      guard count >= 0 else {
        throw SkirError("Negative binary element count")
      }
      children = count
    default:
      children = 0
    }
    if wire >= 246 && wire <= 254 {
      guard remaining.count <= maxNestingDepth else {
        throw SkirError("Maximum binary nesting depth \(maxNestingDepth) exceeded")
      }
    }
    if children > 0 {
      remaining.append(children)
    }
  }
  guard offset == bytes.count else {
    throw SkirError("Extra bytes after binary value")
  }
}

private func readDepthByte(from bytes: [UInt8], offset: inout Int) throws -> UInt8 {
  guard offset < bytes.count else {
    throw SkirError("Unexpected EOF in Skir binary stream")
  }
  let b = bytes[offset]
  offset += 1
  return b
}

private func skipDepthBytes(_ count: Int, in bytes: [UInt8], offset: inout Int) throws {
  guard count >= 0, count <= bytes.count - offset else {
    throw SkirError("Unexpected EOF in Skir binary stream")
  }
  offset += count
}

private func readDepthU16(from bytes: [UInt8], offset: inout Int) throws -> UInt16 {
  guard bytes.count - offset >= 2 else {
    throw SkirError("Unexpected EOF in Skir binary stream")
  }
  let v = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
  offset += 2
  return v
}

private func readDepthU32(from bytes: [UInt8], offset: inout Int) throws -> UInt32 {
  guard bytes.count - offset >= 4 else {
    throw SkirError("Unexpected EOF in Skir binary stream")
  }
  let v =
    UInt32(bytes[offset])
    | (UInt32(bytes[offset + 1]) << 8)
    | (UInt32(bytes[offset + 2]) << 16)
    | (UInt32(bytes[offset + 3]) << 24)
  offset += 4
  return v
}

private func readDepthU64(from bytes: [UInt8], offset: inout Int) throws -> UInt64 {
  guard bytes.count - offset >= 8 else {
    throw SkirError("Unexpected EOF in Skir binary stream")
  }
  let v =
    UInt64(bytes[offset])
    | (UInt64(bytes[offset + 1]) << 8)
    | (UInt64(bytes[offset + 2]) << 16)
    | (UInt64(bytes[offset + 3]) << 24)
    | (UInt64(bytes[offset + 4]) << 32)
    | (UInt64(bytes[offset + 5]) << 40)
    | (UInt64(bytes[offset + 6]) << 48)
    | (UInt64(bytes[offset + 7]) << 56)
  offset += 8
  return v
}

private func decodeDepthNumber(from bytes: [UInt8], offset: inout Int) throws -> Int64 {
  let wire = try readDepthByte(from: bytes, offset: &offset)
  switch wire {
  case 0...231:
    return Int64(wire)
  case 232:
    return Int64(try readDepthU16(from: bytes, offset: &offset))
  case 233:
    return Int64(try readDepthU32(from: bytes, offset: &offset))
  case 234:
    return Int64(bitPattern: try readDepthU64(from: bytes, offset: &offset))
  case 235:
    return Int64(try readDepthByte(from: bytes, offset: &offset)) - 256
  case 236:
    return Int64(try readDepthU16(from: bytes, offset: &offset)) - 65_536
  case 237:
    return Int64(Int32(bitPattern: try readDepthU32(from: bytes, offset: &offset)))
  case 238, 239:
    return Int64(bitPattern: try readDepthU64(from: bytes, offset: &offset))
  case 240:
    let f = Float(bitPattern: try readDepthU32(from: bytes, offset: &offset))
    return clampDepthInt64(Double(f))
  case 241:
    let d = Double(bitPattern: try readDepthU64(from: bytes, offset: &offset))
    return clampDepthInt64(d)
  default:
    throw SkirError("Invalid number wire tag: \(wire)")
  }
}

private func clampDepthInt64(_ value: Double) -> Int64 {
  if value.isNaN {
    return 0
  }
  let truncated = value.rounded(.towardZero)
  if truncated >= Double(Int64.max) {
    return Int64.max
  }
  if truncated <= Double(Int64.min) {
    return Int64.min
  }
  return Int64(truncated)
}
