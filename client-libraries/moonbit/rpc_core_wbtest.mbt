///|
test "method descriptors and metadata" {
  let unary : Method[String, Int32] = {
    name: "GetUser",
    number: 1001,
    request_serializer: string_serializer(),
    response_serializer: int32_serializer(),
    doc: "Fetches a user.",
  }
  let resp_stream : ResponseStreamingMethod[String, Int32] = {
    name: "WatchUsers",
    number: 1002,
    request_serializer: string_serializer(),
    response_serializer: int32_serializer(),
    doc: "",
  }
  let req_stream : RequestStreamingMethod[String, Int32] = {
    name: "UploadLogs",
    number: 1003,
    request_serializer: string_serializer(),
    response_serializer: int32_serializer(),
    doc: "",
  }
  let bidi : BidiStreamingMethod[String, Int32] = {
    name: "Chat",
    number: 1004,
    request_serializer: string_serializer(),
    response_serializer: int32_serializer(),
    doc: "Full duplex chat.",
  }

  assert_eq(unary.metadata().request_stream, false)
  assert_eq(unary.metadata().response_stream, false)
  assert_eq(resp_stream.metadata().request_stream, false)
  assert_eq(resp_stream.metadata().response_stream, true)
  assert_eq(req_stream.metadata().request_stream, true)
  assert_eq(req_stream.metadata().response_stream, false)
  assert_eq(bidi.metadata().request_stream, true)
  assert_eq(bidi.metadata().response_stream, true)

  let any_bidi : AnyMethod[String, Int32] = AnyMethod::BidiStreaming(bidi)
  assert_eq(any_bidi.metadata().name, "Chat")
  assert_eq(any_bidi.metadata().number, 1004)
}

///|
test "headers case-insensitive multi-value operations" {
  let h = Headers::empty()
  assert_eq(h.is_empty(), true)
  h.set("X-Request-Id", "req-1")
  assert_eq(h.is_empty(), false)
  assert_eq(h.has("x-request-id"), true)
  assert_eq(h.get("X-REQUEST-ID"), Some("req-1"))
  assert_eq(h.get_first("x-request-id"), Some("req-1"))

  h.append("x-tag", "blue")
  h.append("X-TAG", "green")
  assert_eq(h.get("x-tag"), Some("blue, green"))
  assert_eq(h.get_first("x-tag"), Some("blue"))
  assert_eq(h.get_all("x-tag"), ["blue", "green"])

  h.set("x-tag", "red")
  assert_eq(h.get_all("x-tag"), ["red"])

  let other = Headers::of([("x-tag", "yellow"), ("Authorization", "Bearer tok")])
  let overridden = h.overridden_with(other)
  assert_eq(overridden.get_all("x-tag"), ["yellow"])
  assert_eq(overridden.get("authorization"), Some("Bearer tok"))
  assert_eq(overridden.get("x-request-id"), Some("req-1"))

  let merged = h.merged_with(other)
  assert_eq(merged.get_all("x-tag"), ["red", "yellow"])

  merged.delete("X-Tag")
  assert_eq(merged.has("x-tag"), false)
  assert_eq(merged.get("x-tag"), None)

  let from_m = Headers::from_map({ "Content-Type": "application/skir" })
  assert_eq(from_m.get("content-type"), Some("application/skir"))

  let from_mm = Headers::from_multi_map({ "X-Multi": ["a", "b"] })
  assert_eq(from_mm.get_all("x-multi"), ["a", "b"])
  assert_eq(from_mm.to_multi_map().get("x-multi"), Some(["a", "b"]))
}

///|
test "rpc error codes canonical mappings" {
  let all_codes : Array[(RpcErrorCode, Int32, String, Int32)] = [
    (Cancelled, 1, "cancelled", 499),
    (Unknown, 2, "unknown", 500),
    (InvalidArgument, 3, "invalid_argument", 400),
    (DeadlineExceeded, 4, "deadline_exceeded", 504),
    (NotFound, 5, "not_found", 404),
    (AlreadyExists, 6, "already_exists", 409),
    (PermissionDenied, 7, "permission_denied", 403),
    (ResourceExhausted, 8, "resource_exhausted", 429),
    (FailedPrecondition, 9, "failed_precondition", 400),
    (Aborted, 10, "aborted", 409),
    (OutOfRange, 11, "out_of_range", 400),
    (Unimplemented, 12, "unimplemented", 501),
    (Internal, 13, "internal", 500),
    (Unavailable, 14, "unavailable", 503),
    (DataLoss, 15, "data_loss", 500),
    (Unauthenticated, 16, "unauthenticated", 401),
  ]
  for entry in all_codes {
    let (code, wire, name, http) = entry
    assert_eq(code.wire_number(), wire)
    assert_eq(code.to_string(), name)
    assert_eq(code.to_http_status(), http)
    assert_eq(RpcErrorCode::from_wire_number(wire), Some(code))
    assert_eq(RpcErrorCode::from_string(name), Some(code))
  }
  assert_eq(RpcErrorCode::from_wire_number(0), None)
  assert_eq(RpcErrorCode::from_wire_number(17), None)
  assert_eq(RpcErrorCode::from_http_status(400), InvalidArgument)
  assert_eq(RpcErrorCode::from_http_status(422), InvalidArgument)
  assert_eq(RpcErrorCode::from_http_status(408), DeadlineExceeded)
  assert_eq(RpcErrorCode::from_http_status(504), DeadlineExceeded)
  assert_eq(RpcErrorCode::from_http_status(412), FailedPrecondition)
  assert_eq(RpcErrorCode::from_http_status(418), FailedPrecondition)
  assert_eq(RpcErrorCode::from_http_status(416), OutOfRange)
  assert_eq(RpcErrorCode::from_http_status(502), Unavailable)
  assert_eq(RpcErrorCode::from_http_status(503), Unavailable)
  assert_eq(RpcErrorCode::from_http_status(505), Internal)
}

///|
test "rpc error typed details and wire encoding" {
  let err = RpcError::new(
      ResourceExhausted,
      "quota exceeded",
      headers=Headers::of([("x-retry-after-ms", "1000")]),
    )
    .with_detail(string_serializer(), "user:42")
    .with_detail(int32_serializer(), 100)
    .with_detail(string_serializer(), "second-tag")

  assert_eq(err.code(), ResourceExhausted)
  assert_eq(err.message(), "quota exceeded")
  assert_eq(err.headers().get("x-retry-after-ms"), Some("1000"))
  assert_eq(err.get_detail(string_serializer()), Some("user:42"))
  assert_eq(err.get_details(string_serializer()), ["user:42", "second-tag"])
  assert_eq(err.get_detail(int32_serializer()), Some(100))
  assert_eq(err.get_detail(bool_serializer()), None)

  // Deterministic type_id checks
  assert_eq(serializer_type_id(string_serializer()), "primitive:string")
  assert_eq(
    serializer_type_id(optional_serializer(int32_serializer())),
    "optional:{\"kind\":\"primitive\",\"value\":\"int32\"}",
  )

  // Round-trip binary + base64 packing
  let b64 = encode_error_details_base64(err.raw_details())
  let decoded = decode_error_details_base64(b64)
  let err2 = RpcError::new(ResourceExhausted, "quota exceeded", details=decoded)
  assert_eq(err2.get_details(string_serializer()), ["user:42", "second-tag"])
  assert_eq(err2.get_detail(int32_serializer()), Some(100))

  // Percent-encoding for skir-message
  let msg = "Hello 100% 世界!\nLine 2"
  let enc = percent_encode_rpc_message(msg)
  assert_eq(percent_decode_rpc_message(enc), msg)
}
