import SkirClient
import XCTest

@testable import e2e_test

final class GeneratedMethodsTests: XCTestCase {
  func testOneBool() {
    let method: SkirClient.Method<Structs_skir.Point, Enums_skir.JsonValue> = Methods_skir
      .MyProcedure
    XCTAssertEqual(method.number, 674_706_602)
    XCTAssertEqual(method.name, "MyProcedure")
    XCTAssertEqual(method.doc, "My procedure")
    let _: Serializer<Structs_skir.Point> = method.requestSerializer
    let _: Serializer<Enums_skir.JsonValue> = method.responseSerializer

    let watch: SkirClient.ResponseStreamingMethod<String, Structs_skir.Point> =
      Methods_skir.WatchPoints
    XCTAssertEqual(watch.number, 78_902)
    XCTAssertFalse(watch.requestStream)
    XCTAssertTrue(watch.responseStream)

    let upload: SkirClient.RequestStreamingMethod<Structs_skir.Point, Enums_skir.JsonValue> =
      Methods_skir.UploadPoints
    XCTAssertEqual(upload.number, 78_903)
    XCTAssertTrue(upload.requestStream)
    XCTAssertFalse(upload.responseStream)

    let transform: SkirClient.BidiStreamingMethod<Structs_skir.Point, Enums_skir.JsonValue?> =
      Methods_skir.TransformPoints
    XCTAssertEqual(transform.number, 78_904)
    XCTAssertTrue(transform.requestStream)
    XCTAssertTrue(transform.responseStream)
  }
}
