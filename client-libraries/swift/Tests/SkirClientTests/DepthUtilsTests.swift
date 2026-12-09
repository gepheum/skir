import Foundation
import XCTest

@testable import SkirClient

final class DepthUtilsTests: XCTestCase {
  func testJsonDepthCountsContainersRatherThanScalarValues() throws {
    for json in ["0", "true", "null", "\"text\""] {
      try expectDepthWithinLimit(json, maxNestingDepth: 0)
    }
    for json in ["[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]"] {
      try expectDepthWithinLimit(json, maxNestingDepth: 1)
      XCTAssertThrowsError(try expectDepthWithinLimit(json, maxNestingDepth: 0))
    }
    for json in ["[[0]]", "{\"key\":[]}", "[{},[]]"] {
      try expectDepthWithinLimit(json, maxNestingDepth: 2)
      XCTAssertThrowsError(try expectDepthWithinLimit(json, maxNestingDepth: 1))
    }
  }

  func testJsonStringsIgnoreDelimitersAndHandleEscapes() throws {
    let value = "[{]}\"\\\"\\\\"
    try expectDepthWithinLimit(Serializers.string.toJson(value), maxNestingDepth: 0)
    try expectDepthWithinLimit(
      Serializers.array(Serializers.string).toJson([value]),
      maxNestingDepth: 1
    )
    try expectDepthWithinLimit("{\"[\\\"{\":0}", maxNestingDepth: 1)
    XCTAssertThrowsError(
      try expectDepthWithinLimit(
        "[\(Serializers.string.toJson(value)),[]]",
        maxNestingDepth: 1
      )
    )
  }

  func testJsonUnmatchedAndUnterminatedFail() {
    XCTAssertThrowsError(try expectDepthWithinLimit("]", maxNestingDepth: 10))
    XCTAssertThrowsError(try expectDepthWithinLimit("}", maxNestingDepth: 10))
    XCTAssertThrowsError(try expectDepthWithinLimit("[", maxNestingDepth: 10))
    XCTAssertThrowsError(try expectDepthWithinLimit("\"unterminated", maxNestingDepth: 10))
  }

  func testBinaryBufferStartsAtValueAndRemainsUnchanged() throws {
    let buffer: [UInt8] = [247, 0]
    let original = buffer
    try expectDepthWithinLimit(buffer, maxNestingDepth: 1)
    XCTAssertThrowsError(try expectDepthWithinLimit(buffer, maxNestingDepth: 0))
    XCTAssertEqual(buffer, original)
  }

  func testBinaryDepthCountsArraysIncludingEmptyArrays() throws {
    let scalar = Array(Serializers.int32.toBytes(42).dropFirst(4))
    try expectDepthWithinLimit(scalar, maxNestingDepth: 0)
    let lists: [[Int32]] = [[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3]]
    for values in lists {
      let buffer = Array(Serializers.array(Serializers.int32).toBytes(values).dropFirst(4))
      try expectDepthWithinLimit(buffer, maxNestingDepth: 1)
      XCTAssertThrowsError(try expectDepthWithinLimit(buffer, maxNestingDepth: 0))
    }
    let nested = Serializers.array(Serializers.array(Serializers.int32))
    for values in [[[]], [[Int32(0)]]] {
      let buffer = Array(nested.toBytes(values).dropFirst(4))
      try expectDepthWithinLimit(buffer, maxNestingDepth: 2)
      XCTAssertThrowsError(try expectDepthWithinLimit(buffer, maxNestingDepth: 1))
    }
  }

  func testBinarySkipsScalarPayloadsRatherThanInterpretingAsNesting() throws {
    let payloads: [[UInt8]] = [
      Serializers.int32.toBytes(-1),
      Serializers.int32.toBytes(-1000),
      Serializers.int32.toBytes(Int32.min),
      Serializers.int32.toBytes(1000),
      Serializers.int32.toBytes(Int32.max),
      Serializers.int64.toBytes(Int64.min),
      Serializers.hash64.toBytes(UInt64.max),
      Serializers.float32.toBytes(1.5),
      Serializers.float64.toBytes(1.5),
      Serializers.string.toBytes("[[[{"),
      Serializers.bytes.toBytes(Data([247, 250])),
    ]
    for payload in payloads {
      let buffer = Array(payload.dropFirst(4))
      try expectDepthWithinLimit(buffer, maxNestingDepth: 0)
    }
  }

  func testBinaryEnumWrappersAddNestingLevels() throws {
    for wire: UInt8 in 251...254 {
      let buffer: [UInt8] = [wire, 247, 0]
      try expectDepthWithinLimit(buffer, maxNestingDepth: 2)
      XCTAssertThrowsError(try expectDepthWithinLimit(buffer, maxNestingDepth: 1))
    }
  }

  func testDepthChecksAreIterativeForDeeplyNestedInputs() throws {
    let depth = 10_000
    let json = String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)
    try expectDepthWithinLimit(json, maxNestingDepth: depth)
    XCTAssertThrowsError(try expectDepthWithinLimit(json, maxNestingDepth: depth - 1))

    var binary = [UInt8](repeating: 247, count: depth)
    binary.append(0)
    try expectDepthWithinLimit(binary, maxNestingDepth: depth)
    XCTAssertThrowsError(try expectDepthWithinLimit(binary, maxNestingDepth: depth - 1))
  }

  func testNegativeDepthLimitsAreRejectedByDirectUtils() {
    XCTAssertThrowsError(try expectDepthWithinLimit("0", maxNestingDepth: -1))
    XCTAssertThrowsError(try expectDepthWithinLimit([0], maxNestingDepth: -1))
  }

  func testSerializerEnforcesDepthLimitsInJsonAndBinaryFormats() throws {
    let serializer = Serializers.array(Serializers.array(Serializers.int32))
    let value: [[Int32]] = [[42]]
    let json = serializer.toJson(value)
    let binary = serializer.toBytes(value)
    let jsonBytes = Array(json.utf8)

    for keepUnrecognized in [false, true] {
      XCTAssertEqual(
        try serializer.fromJson(json, keepUnrecognized: keepUnrecognized, maxNestingDepth: 2),
        value
      )
      XCTAssertThrowsError(
        try serializer.fromJson(json, keepUnrecognized: keepUnrecognized, maxNestingDepth: 1)
      )
      for bytes in [binary, jsonBytes] {
        XCTAssertEqual(
          try serializer.fromBytes(bytes, keepUnrecognized: keepUnrecognized, maxNestingDepth: 2),
          value
        )
        XCTAssertThrowsError(
          try serializer.fromBytes(bytes, keepUnrecognized: keepUnrecognized, maxNestingDepth: 1)
        )
      }
    }
    XCTAssertEqual(try serializer.fromJson(json, maxNestingDepth: 2), value)
    XCTAssertEqual(try serializer.fromBytes(binary, maxNestingDepth: 2), value)
  }

  func testSerializerNegativeDepthLimitsDisableChecks() throws {
    let serializer = Serializers.array(Serializers.int32)
    let value: [Int32] = [42]
    let json = serializer.toJson(value)
    let binary = serializer.toBytes(value)
    let jsonBytes = Array(json.utf8)

    for maxNestingDepth in [-1, -2] {
      XCTAssertEqual(
        try serializer.fromJson(json, maxNestingDepth: maxNestingDepth),
        value
      )
      for bytes in [binary, jsonBytes] {
        XCTAssertEqual(
          try serializer.fromBytes(bytes, maxNestingDepth: maxNestingDepth),
          value
        )
      }
    }
  }

  func testSerializerZeroDepthAllowsScalarsButRejectsContainers() throws {
    XCTAssertEqual(try Serializers.int32.fromJson("42", maxNestingDepth: 0), 42)
    for bytes in [Serializers.int32.toBytes(42), Array("42".utf8)] {
      XCTAssertEqual(try Serializers.int32.fromBytes(bytes, maxNestingDepth: 0), 42)
    }

    let serializer = Serializers.array(Serializers.int32)
    XCTAssertThrowsError(try serializer.fromJson("[]", maxNestingDepth: 0))
    for bytes in [serializer.toBytes([]), Array("[]".utf8)] {
      XCTAssertThrowsError(try serializer.fromBytes(bytes, maxNestingDepth: 0))
    }
  }
}
