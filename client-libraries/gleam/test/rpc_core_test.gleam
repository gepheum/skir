import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import skir_client
import skir_client/headers
import skir_client/method
import skir_client/rpc_error
import skir_client/service
import skir_client/simple_rpc_client

// =============================================================================
// Method Descriptors
// =============================================================================

pub fn all_four_method_descriptors_test() {
  let m1 =
    method.Method(
      name: "GetUser",
      number: 1,
      doc: "Fetch a user",
      request_serializer: skir_client.string_serializer(),
      response_serializer: skir_client.int32_serializer(),
    )
  let m2 =
    method.ResponseStreamingMethod(
      name: "WatchUsers",
      number: 2,
      doc: "Stream users",
      request_serializer: skir_client.string_serializer(),
      response_serializer: skir_client.int32_serializer(),
    )
  let m3 =
    method.RequestStreamingMethod(
      name: "UploadLogs",
      number: 3,
      doc: "Upload logs",
      request_serializer: skir_client.string_serializer(),
      response_serializer: skir_client.int32_serializer(),
    )
  let m4 =
    method.BidiStreamingMethod(
      name: "Chat",
      number: 4,
      doc: "Bidi chat",
      request_serializer: skir_client.string_serializer(),
      response_serializer: skir_client.int32_serializer(),
    )

  let a1 = method.UnaryMethod(m1)
  let a2 = method.ResponseStreamMethod(m2)
  let a3 = method.RequestStreamMethod(m3)
  let a4 = method.BidiStreamMethod(m4)

  method.any_name(a1) |> should.equal("GetUser")
  method.any_number(a1) |> should.equal(1)
  method.any_doc(a1) |> should.equal("Fetch a user")
  method.any_request_stream(a1) |> should.equal(False)
  method.any_response_stream(a1) |> should.equal(False)

  method.any_request_stream(a2) |> should.equal(False)
  method.any_response_stream(a2) |> should.equal(True)

  method.any_request_stream(a3) |> should.equal(True)
  method.any_response_stream(a3) |> should.equal(False)

  method.any_request_stream(a4) |> should.equal(True)
  method.any_response_stream(a4) |> should.equal(True)
}

// =============================================================================
// Headers
// =============================================================================

pub fn headers_case_insensitive_multi_value_test() {
  let h0 = headers.empty()
  headers.is_empty(h0) |> should.be_true()
  headers.has(h0, "Authorization") |> should.be_false()

  let h1 =
    headers.of([
      #("X-Custom", "a"),
      #("x-custom", "b"),
      #("Content-Type", "application/skir"),
    ])
  headers.is_empty(h1) |> should.be_false()
  headers.has(h1, "X-CUSTOM") |> should.be_true()
  headers.get_first(h1, "x-custom") |> should.equal(Ok("a"))
  headers.get(h1, "X-Custom") |> should.equal(Ok("a, b"))
  headers.get_all(h1, "x-custom") |> should.equal(["a", "b"])

  // set replaces all existing values
  let h2 = headers.set(h1, "X-CUSTOM", "only")
  headers.get_all(h2, "x-custom") |> should.equal(["only"])
  // original is immutable
  headers.get_all(h1, "x-custom") |> should.equal(["a", "b"])

  // append adds without replacing
  let h3 = headers.append(h2, "x-custom", "second")
  headers.get_all(h3, "x-custom") |> should.equal(["only", "second"])

  // delete removes key
  let h4 = headers.delete(h3, "X-Custom")
  headers.has(h4, "x-custom") |> should.be_false()
  headers.get(h4, "x-custom") |> should.equal(Error(Nil))
  headers.get_all(h4, "x-custom") |> should.equal([])

  // overridden_with replaces matching keys
  let base = headers.of([#("x-a", "1"), #("x-b", "2")])
  let over = headers.of([#("X-B", "99"), #("x-c", "3")])
  let ov = headers.overridden_with(base, over)
  headers.get_all(ov, "x-a") |> should.equal(["1"])
  headers.get_all(ov, "x-b") |> should.equal(["99"])
  headers.get_all(ov, "x-c") |> should.equal(["3"])

  // merged_with appends matching keys
  let mg = headers.merged_with(base, over)
  headers.get_all(mg, "x-b") |> should.equal(["2", "99"])

  // to_multi_map / from_multi_map / entries
  let mm = headers.to_multi_map(mg)
  dict.get(mm, "x-b") |> should.equal(Ok(["2", "99"]))
  let rebuilt = headers.from_multi_map(mm)
  headers.get_all(rebuilt, "x-b") |> should.equal(["2", "99"])
  list.length(headers.entries(rebuilt)) |> should.equal(4)
}

// =============================================================================
// RpcError & RpcErrorCode
// =============================================================================

pub fn rpc_error_codes_roundtrip_test() {
  let all_codes = [
    #(rpc_error.Cancelled, 1, "cancelled", 499),
    #(rpc_error.Unknown, 2, "unknown", 500),
    #(rpc_error.InvalidArgument, 3, "invalid_argument", 400),
    #(rpc_error.DeadlineExceeded, 4, "deadline_exceeded", 504),
    #(rpc_error.NotFound, 5, "not_found", 404),
    #(rpc_error.AlreadyExists, 6, "already_exists", 409),
    #(rpc_error.PermissionDenied, 7, "permission_denied", 403),
    #(rpc_error.ResourceExhausted, 8, "resource_exhausted", 429),
    #(rpc_error.FailedPrecondition, 9, "failed_precondition", 400),
    #(rpc_error.Aborted, 10, "aborted", 409),
    #(rpc_error.OutOfRange, 11, "out_of_range", 400),
    #(rpc_error.Unimplemented, 12, "unimplemented", 501),
    #(rpc_error.Internal, 13, "internal", 500),
    #(rpc_error.Unavailable, 14, "unavailable", 503),
    #(rpc_error.DataLoss, 15, "data_loss", 500),
    #(rpc_error.Unauthenticated, 16, "unauthenticated", 401),
  ]

  list.each(all_codes, fn(item) {
    let #(code, num, name, http_status) = item
    rpc_error.wire_number(code) |> should.equal(num)
    rpc_error.from_wire_number(num) |> should.equal(Ok(code))
    rpc_error.to_string(code) |> should.equal(name)
    rpc_error.from_string(name) |> should.equal(Ok(code))
    rpc_error.from_string(string.uppercase(name)) |> should.equal(Ok(code))
    rpc_error.to_http_status(code) |> should.equal(http_status)
  })

  rpc_error.from_wire_number(0) |> should.equal(Error(Nil))
  rpc_error.from_wire_number(17) |> should.equal(Error(Nil))
  rpc_error.from_http_status(400) |> should.equal(rpc_error.InvalidArgument)
  rpc_error.from_http_status(422) |> should.equal(rpc_error.InvalidArgument)
  rpc_error.from_http_status(401) |> should.equal(rpc_error.Unauthenticated)
  rpc_error.from_http_status(403) |> should.equal(rpc_error.PermissionDenied)
  rpc_error.from_http_status(404) |> should.equal(rpc_error.NotFound)
  rpc_error.from_http_status(408) |> should.equal(rpc_error.DeadlineExceeded)
  rpc_error.from_http_status(504) |> should.equal(rpc_error.DeadlineExceeded)
  rpc_error.from_http_status(409) |> should.equal(rpc_error.AlreadyExists)
  rpc_error.from_http_status(412) |> should.equal(rpc_error.FailedPrecondition)
  rpc_error.from_http_status(416) |> should.equal(rpc_error.OutOfRange)
  rpc_error.from_http_status(429) |> should.equal(rpc_error.ResourceExhausted)
  rpc_error.from_http_status(499) |> should.equal(rpc_error.Cancelled)
  rpc_error.from_http_status(501) |> should.equal(rpc_error.Unimplemented)
  rpc_error.from_http_status(502) |> should.equal(rpc_error.Unavailable)
  rpc_error.from_http_status(503) |> should.equal(rpc_error.Unavailable)
  rpc_error.from_http_status(500) |> should.equal(rpc_error.Internal)
  rpc_error.from_http_status(418) |> should.equal(rpc_error.FailedPrecondition)
  rpc_error.from_http_status(507) |> should.equal(rpc_error.Internal)
}

pub fn rpc_error_typed_details_and_packing_test() {
  let str_ser = skir_client.string_serializer()
  let int_ser = skir_client.int32_serializer()

  rpc_error.type_id(str_ser) |> should.equal("primitive:string")
  rpc_error.type_id(int_ser) |> should.equal("primitive:int32")

  let err =
    rpc_error.new(rpc_error.InvalidArgument, "bad input")
    |> rpc_error.with_detail(str_ser, "field_x")
    |> rpc_error.with_detail(int_ser, 42)
    |> rpc_error.with_detail(str_ser, "field_y")

  rpc_error.get_detail(err, str_ser) |> should.equal(Ok("field_x"))
  rpc_error.get_details(err, str_ser) |> should.equal(["field_x", "field_y"])
  rpc_error.get_detail(err, int_ser) |> should.equal(Ok(42))
  rpc_error.get_detail(err, skir_client.bool_serializer())
  |> should.equal(Error(Nil))

  // Pack & unpack Base64 wire format
  let packed = rpc_error.pack_details_base64(err.details)
  let assert Ok(unpacked) = rpc_error.unpack_details_base64(packed)
  let restored = rpc_error.RpcError(..err, details: unpacked)
  rpc_error.get_details(restored, str_ser)
  |> should.equal(["field_x", "field_y"])
  rpc_error.get_detail(restored, int_ser) |> should.equal(Ok(42))
}

pub fn rpc_error_status_message_percent_encoding_test() {
  let raw = "Hello 100% world\n日本語 🚀"
  let encoded = rpc_error.encode_status_message(raw)
  string.contains(encoded, "\n") |> should.be_false()
  string.contains(encoded, "%25") |> should.be_true()
  rpc_error.decode_status_message(encoded) |> should.equal(raw)
}

// =============================================================================
// Service with add_rpc_method
// =============================================================================

pub fn service_add_rpc_method_test() {
  let echo_method =
    method.Method(
      name: "Echo",
      number: 10,
      doc: "Echoes a string",
      request_serializer: skir_client.string_serializer(),
      response_serializer: skir_client.string_serializer(),
    )

  let svc =
    service.new(empty_message: Nil)
    |> service.add_rpc_method(echo_method, fn(req, meta, _state) {
      case req {
        "fail" -> #(
          Error(rpc_error.new(rpc_error.NotFound, "item not found")),
          meta,
          Nil,
        )
        _ -> #(Ok("echo:" <> req), meta, Nil)
      }
    })

  let #(ok_resp, _) =
    service.handle_request(svc, "Echo:10::\"hello\"", Nil, Nil)
  ok_resp.status_code |> should.equal(200)
  ok_resp.data |> should.equal("\"echo:hello\"")

  let #(err_resp, _) =
    service.handle_request(svc, "Echo:10::\"fail\"", Nil, Nil)
  err_resp.status_code |> should.equal(404)
  err_resp.data |> should.equal("item not found")

  let #(list_resp, _) = service.handle_request(svc, "list", Nil, Nil)
  list_resp.status_code |> should.equal(200)
  string.contains(list_resp.data, "\"Echo\"") |> should.be_true()

  let #(studio_resp, _) = service.handle_request(svc, "studio", Nil, Nil)
  studio_resp.status_code |> should.equal(200)
  string.contains(studio_resp.data, "skir-studio-app") |> should.be_true()
}

// =============================================================================
// SimpleRpcClient URL validation & defaults
// =============================================================================

pub fn simple_rpc_client_validation_test() {
  let opts = simple_rpc_client.default_options()
  opts.keep_unrecognized_values |> should.equal(True)
  opts.default_timeout_ms |> should.equal(None)
  headers.is_empty(opts.default_headers) |> should.be_true()

  simple_rpc_client.new("http://127.0.0.1:8787/myapi?foo=1")
  |> should.be_error()
  simple_rpc_client.new("http://127.0.0.1:8787/myapi#frag")
  |> should.be_error()
  simple_rpc_client.new("ftp://127.0.0.1:8787/myapi")
  |> should.be_error()

  let assert Ok(client) = simple_rpc_client.new("http://127.0.0.1:8787/myapi")
  simple_rpc_client.close(client)
}

pub fn simple_call_options_defaults_test() {
  let opts = simple_rpc_client.default_call_options()
  opts.timeout_ms |> should.equal(None)
  opts.deadline_ms |> should.equal(None)
  opts.on_headers |> should.equal(None)
  let _ = Some(100)
  Nil
}

pub fn service_max_nesting_depth_test() {
  let nested_ser =
    skir_client.list_serializer(
      skir_client.list_serializer(skir_client.int32_serializer()),
    )
  let nested_method =
    method.Method(
      name: "Nested",
      number: 11,
      doc: "Echoes nested list",
      request_serializer: nested_ser,
      response_serializer: nested_ser,
    )

  let svc =
    service.new(empty_message: Nil)
    |> service.set_max_nesting_depth(2)
    |> service.add_rpc_method(nested_method, fn(req, meta, _state) {
      #(Ok(req), meta, Nil)
    })

  // Colon format: depth 2 accepted, depth 3 rejected with 400
  let #(ok_colon, _) =
    service.handle_request(svc, "Nested:11::[[1,2]]", Nil, Nil)
  ok_colon.status_code |> should.equal(200)

  let #(err_colon, _) =
    service.handle_request(svc, "Nested:11::[[[1]]]", Nil, Nil)
  err_colon.status_code |> should.equal(400)
  string.contains(err_colon.data, "nesting depth") |> should.be_true()

  // JSON object format: request depth 2 (outer + 2 = 3) accepted, depth 3 rejected
  let #(ok_json, _) =
    service.handle_request(
      svc,
      "{\"method\":\"Nested\",\"request\":[[1,2]]}",
      Nil,
      Nil,
    )
  ok_json.status_code |> should.equal(200)

  let #(err_json, _) =
    service.handle_request(
      svc,
      "{\"method\":\"Nested\",\"request\":[[[1]]]}",
      Nil,
      Nil,
    )
  err_json.status_code |> should.equal(400)
  string.contains(err_json.data, "nesting depth") |> should.be_true()
}

pub fn service_expose_schema_test() {
  let echo_method =
    method.Method(
      name: "Echo",
      number: 10,
      doc: "Echoes a string",
      request_serializer: skir_client.string_serializer(),
      response_serializer: skir_client.string_serializer(),
    )

  let default_svc =
    service.new(empty_message: Nil)
    |> service.add_rpc_method(echo_method, fn(req, meta, _state) {
      #(Ok("echo:" <> req), meta, Nil)
    })

  // Default (expose_schema = True) serves list, studio, and empty query
  let #(list_ok, _) = service.handle_request(default_svc, "list", Nil, Nil)
  list_ok.status_code |> should.equal(200)
  let #(studio_ok, _) = service.handle_request(default_svc, "studio", Nil, Nil)
  studio_ok.status_code |> should.equal(200)
  let #(empty_ok, _) = service.handle_request(default_svc, "", Nil, Nil)
  empty_ok.status_code |> should.equal(200)

  // expose_schema = False returns 404 for list, studio, and empty query
  let hidden_svc =
    default_svc
    |> service.set_expose_schema(False)

  let #(list_404, _) = service.handle_request(hidden_svc, "list", Nil, Nil)
  list_404.status_code |> should.equal(404)
  list_404.content_type |> should.equal("text/plain; charset=utf-8")
  list_404.data |> should.equal("not found")

  let #(studio_404, _) = service.handle_request(hidden_svc, "studio", Nil, Nil)
  studio_404.status_code |> should.equal(404)
  studio_404.content_type |> should.equal("text/plain; charset=utf-8")
  studio_404.data |> should.equal("not found")

  let #(empty_404, _) = service.handle_request(hidden_svc, "", Nil, Nil)
  empty_404.status_code |> should.equal(404)
  empty_404.content_type |> should.equal("text/plain; charset=utf-8")
  empty_404.data |> should.equal("not found")

  // Normal RPC calls still succeed
  let #(rpc_ok, _) =
    service.handle_request(hidden_svc, "Echo:10::\"hello\"", Nil, Nil)
  rpc_ok.status_code |> should.equal(200)
  rpc_ok.data |> should.equal("\"echo:hello\"")
}
