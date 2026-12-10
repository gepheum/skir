let assert_ok = function
  | Ok v -> v
  | Error msg -> failwith ("Expected Ok, got Error: " ^ msg)

let test_timestamps () =
  let t0 = Skir.Timestamp.unix_epoch in
  assert (Skir.Timestamp.unix_millis t0 = 0L);
  assert (Skir.Timestamp.to_iso8601 t0 = "1970-01-01T00:00:00.000Z");

  let t1 = Skir.Timestamp.from_unix_millis 1234567890000L in
  assert (Skir.Timestamp.to_iso8601 t1 = "2009-02-13T23:31:30.000Z");

  let t_low = Skir.Timestamp.from_unix_millis (-9000000000000000L) in
  assert (Skir.Timestamp.equal t_low Skir.Timestamp.min);

  let t_high = Skir.Timestamp.from_unix_millis 9000000000000000L in
  assert (Skir.Timestamp.equal t_high Skir.Timestamp.max)

let test_primitive_serializers () =
  (* bool *)
  let b_ser = Skir.bool_serializer in
  assert (Skir.to_dense_json_code b_ser true = "1");
  assert (Skir.to_readable_json_code b_ser true = "true");
  assert (assert_ok (Skir.from_json_code b_ser "true") = true);
  assert (assert_ok (Skir.from_json_code b_ser "false") = false);
  assert (assert_ok (Skir.from_json_code b_ser "0") = false);
  assert (assert_ok (Skir.from_json_code b_ser "\"0\"") = false);
  assert (assert_ok (Skir.from_json_code b_ser "1") = true);
  assert (assert_ok (Skir.from_bytes b_ser (Skir.to_bytes b_ser true)) = true);
  assert (assert_ok (Skir.from_bytes b_ser (Skir.to_bytes b_ser false)) = false);

  (* int32 *)
  let i32_ser = Skir.int32_serializer in
  assert (Skir.to_dense_json_code i32_ser 42l = "42");
  assert (assert_ok (Skir.from_json_code i32_ser "3.14") = 3l);
  assert (assert_ok (Skir.from_json_code i32_ser "-3.14") = -3l);
  List.iter
    (fun v ->
      assert (
        assert_ok (Skir.from_bytes i32_ser (Skir.to_bytes i32_ser v)) = v))
    [ 0l; 1l; 231l; 232l; 257l; 65535l; 65536l; -1l; -256l; -257l; -65536l; -100000l ];

  (* int64 & hash64 *)
  let i64_ser = Skir.int64_serializer in
  assert (
    Skir.to_dense_json_code i64_ser 9007199254740991L = "9007199254740991");
  assert (
    Skir.to_dense_json_code i64_ser 9007199254740992L = "\"9007199254740992\"");
  assert (
    assert_ok (Skir.from_json_code i64_ser "\"9007199254740992\"")
    = 9007199254740992L);
  List.iter
    (fun v ->
      assert (
        assert_ok (Skir.from_bytes i64_ser (Skir.to_bytes i64_ser v)) = v))
    [ 0L; 1L; -1L; 42L; -42L; Int64.max_int; Int64.min_int ];

  let h64_ser = Skir.hash64_serializer in
  assert (Skir.to_dense_json_code h64_ser (-1L) = "\"18446744073709551615\"");
  assert (
    assert_ok (Skir.from_json_code h64_ser "\"18446744073709551615\"") = -1L);
  assert (
    assert_ok (Skir.from_bytes h64_ser (Skir.to_bytes h64_ser (-1L))) = -1L);

  (* floats *)
  let f32_ser = Skir.float32_serializer in
  assert (Skir.to_dense_json_code f32_ser 1.5 = "1.5");
  assert (Skir.to_dense_json_code f32_ser Float.infinity = "\"Infinity\"");
  assert (Skir.to_dense_json_code f32_ser Float.neg_infinity = "\"-Infinity\"");
  assert (Skir.to_dense_json_code f32_ser Float.nan = "\"NaN\"");
  assert (
    Float.is_nan (assert_ok (Skir.from_json_code f32_ser "\"NaN\"")));

  let f64_ser = Skir.float64_serializer in
  assert (Skir.to_dense_json_code f64_ser 3.14 = "3.14");
  assert (
    assert_ok (Skir.from_bytes f64_ser (Skir.to_bytes f64_ser 3.14)) = 3.14);

  (* string & bytes *)
  let str_ser = Skir.string_serializer in
  assert (Skir.to_dense_json_code str_ser "hello" = "\"hello\"");
  assert (
    assert_ok (Skir.from_bytes str_ser (Skir.to_bytes str_ser "🚀")) = "🚀");

  let bytes_ser = Skir.bytes_serializer in
  assert (Skir.to_dense_json_code bytes_ser "\x01\x02\x03" = "\"AQID\"");
  assert (Skir.to_readable_json_code bytes_ser "\x01\x02\x03" = "\"hex:010203\"");
  assert (
    assert_ok (Skir.from_json_code bytes_ser "\"hex:010203\"") = "\x01\x02\x03");
  assert (
    assert_ok (Skir.from_json_code bytes_ser "\"AQID\"") = "\x01\x02\x03");

  (* timestamp *)
  let ts_ser = Skir.timestamp_serializer in
  let ts3 = Skir.Timestamp.from_unix_millis 3L in
  assert (Skir.to_dense_json_code ts_ser ts3 = "3");
  assert (
    Skir.to_readable_json_code ts_ser ts3
    = "{\n  \"unix_millis\": 3,\n  \"formatted\": \"1970-01-01T00:00:00.003Z\"\n}");
  assert (
    Skir.Timestamp.equal
      (assert_ok
         (Skir.from_json_code ts_ser
            "{\"unix_millis\": 3, \"formatted\": \"FOO\"}"))
      ts3)

let test_struct_and_enum_adapters () =
  (* Point struct: x (0), removed (1), y (2) *)
  let default_pt = (0l, 0l, None) in
  let sa =
    Skir.Internal.make_struct_adapter ~record_id:"test.skir:Point"
      ~doc:"A point" ~default:default_pt
      ~new_mutable:(fun () -> (ref 0l, ref 0l, ref None))
      ~to_frozen:(fun (rx, ry, ru) -> (!rx, !ry, !ru))
      ~get_unrecognized:(fun (_, _, u) -> u)
      ~set_unrecognized:(fun (_, _, ru) u -> ru := u)
  in
  Skir.Internal.add_struct_field sa ~name:"x" ~number:0
    ~serializer:Skir.int32_serializer
    ~getter:(fun (x, _, _) -> x)
    ~setter:(fun (rx, _, _) v -> rx := v)
    ~doc:"X coord";
  Skir.Internal.add_struct_field sa ~name:"y" ~number:2
    ~serializer:Skir.int32_serializer
    ~getter:(fun (_, y, _) -> y)
    ~setter:(fun (_, ry, _) v -> ry := v)
    ~doc:"";
  Skir.Internal.add_struct_removed_number sa 1;
  Skir.Internal.finalize_struct sa;
  let pt_ser = Skir.Internal.struct_serializer sa in

  let p1 = (10l, 20l, None) in
  assert (Skir.to_dense_json_code pt_ser p1 = "[10,0,20]");
  assert (Skir.to_readable_json_code pt_ser p1 = "{\n  \"x\": 10,\n  \"y\": 20\n}");
  let p_keep =
    assert_ok
      (Skir.from_json_code ~unrecognized_values:Skir.Keep pt_ser "[10,0,20,99]")
  in
  assert (Skir.to_dense_json_code pt_ser p_keep = "[10,0,20,99]");
  let p_drop = assert_ok (Skir.from_json_code pt_ser "[10,0,20,99]") in
  assert (Skir.to_dense_json_code pt_ser p_drop = "[10,0,20]");

  (* Type descriptor round-trip *)
  let td = Skir.type_descriptor pt_ser in
  let td_code = Skir.Type_descriptor.to_json_code td in
  let td_parsed = assert_ok (Skir.Type_descriptor.from_json_code td_code) in
  assert (Skir.Type_descriptor.to_json_code td_parsed = td_code)

let test_service () =
  let echo_method : (string, string) Skir.Method.t =
    {
      name = "Echo";
      number = 101L;
      request_serializer = Skir.string_serializer;
      response_serializer = Skir.string_serializer;
      doc = "Echoes a string";
    }
  in
  let svc = Skir.Service.create () in
  Skir.Service.add_method svc echo_method (fun req meta -> req ^ ":" ^ meta);
  let resp =
    Skir.Service.handle_request svc "Echo:101::\"hello\"" "world"
  in
  assert (resp.status_code = 200);
  assert (resp.data = "\"hello:world\"");

  let list_resp = Skir.Service.handle_request svc "list" "" in
  assert (list_resp.status_code = 200);

  let studio_resp = Skir.Service.handle_request svc "studio" "" in
  assert (studio_resp.status_code = 200);

  let empty_resp = Skir.Service.handle_request svc "" "" in
  assert (empty_resp.status_code = 200);

  (* expose_schema = false returns 404 for list, studio, and empty query,
     while normal RPC calls continue to succeed *)
  let hidden_svc = Skir.Service.create ~expose_schema:false () in
  Skir.Service.add_method hidden_svc echo_method (fun req meta ->
      req ^ ":" ^ meta);
  let hidden_list = Skir.Service.handle_request hidden_svc "list" "" in
  assert (hidden_list.status_code = 404);
  assert (hidden_list.content_type = "text/plain; charset=utf-8");
  assert (hidden_list.data = "not found");

  let hidden_studio = Skir.Service.handle_request hidden_svc "studio" "" in
  assert (hidden_studio.status_code = 404);
  assert (hidden_studio.content_type = "text/plain; charset=utf-8");
  assert (hidden_studio.data = "not found");

  let hidden_empty = Skir.Service.handle_request hidden_svc "" "" in
  assert (hidden_empty.status_code = 404);
  assert (hidden_empty.content_type = "text/plain; charset=utf-8");
  assert (hidden_empty.data = "not found");

  let hidden_rpc =
    Skir.Service.handle_request hidden_svc "Echo:101::\"hello\"" "world"
  in
  assert (hidden_rpc.status_code = 200);
  assert (hidden_rpc.data = "\"hello:world\"");

  (* End-to-end TCP loopback test for Service_client.invoke_remote *)
  let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt sock Unix.SO_REUSEADDR true;
  Unix.bind sock (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  Unix.listen sock 1;
  let port =
    match Unix.getsockname sock with
    | Unix.ADDR_INET (_, p) -> p
    | _ -> failwith "expected ADDR_INET"
  in
  match Unix.fork () with
  | 0 ->
    let client_sock, _ = Unix.accept sock in
    let ic = Unix.in_channel_of_descr client_sock in
    let oc = Unix.out_channel_of_descr client_sock in
    let content_length = ref 0 in
    (try
       while true do
         let line = String.trim (input_line ic) in
         if line = "" then raise Exit;
         match String.index_opt line ':' with
         | Some idx ->
           let k =
             String.lowercase_ascii (String.trim (String.sub line 0 idx))
           in
           let v =
             String.trim
               (String.sub line (idx + 1) (String.length line - idx - 1))
           in
           if k = "content-length" then content_length := int_of_string v
         | None -> ()
       done
     with Exit -> ());
    let req_body = really_input_string ic !content_length in
    let raw = Skir.Service.handle_request svc req_body "from_tcp" in
    Printf.fprintf oc
      "HTTP/1.1 %d OK\r\nContent-Type: %s\r\nContent-Length: %d\r\n\r\n%s%!"
      raw.status_code raw.content_type (String.length raw.data) raw.data;
    close_out_noerr oc;
    close_in_noerr ic;
    Unix.close sock;
    exit 0
  | pid ->
    let client =
      (Skir.Service_client.create [@alert "-deprecated"])
        (Printf.sprintf "http://localhost:%d/myapi" port)
    in
    let rpc_res =
      assert_ok
        ((Skir.Service_client.invoke_remote [@alert "-deprecated"]) client
           echo_method "ping")
    in
    assert (rpc_res = "ping:from_tcp");
    ignore (Unix.waitpid [] pid);
    Unix.close sock

let assert_error = function
  | Error _ -> ()
  | Ok _ -> failwith "Expected Error, got Ok"

let test_invalid_wire_tags () =
  (* wire 255 (None) or wire 246 (empty array) when expecting a number/bool/float *)
  assert_error (Skir.from_bytes Skir.bool_serializer "skir\xff");
  assert_error (Skir.from_bytes Skir.int32_serializer "skir\xff");
  assert_error (Skir.from_bytes Skir.int64_serializer "skir\xf6");
  assert_error (Skir.from_bytes Skir.hash64_serializer "skir\xf6");
  assert_error (Skir.from_bytes Skir.float32_serializer "skir\xff");
  assert_error (Skir.from_bytes Skir.float64_serializer "skir\xf6");

  (* invalid wire tag when expecting string (only 0, 242, 243 are valid) *)
  assert_error (Skir.from_bytes Skir.string_serializer "skir\xff");
  assert_error (Skir.from_bytes Skir.string_serializer "skir\x01");
  assert_error (Skir.from_bytes Skir.string_serializer "skir\xf4");

  (* invalid wire tag when expecting bytes (only 0, 244, 245 are valid) *)
  assert_error (Skir.from_bytes Skir.bytes_serializer "skir\xff");
  assert_error (Skir.from_bytes Skir.bytes_serializer "skir\x01");
  assert_error (Skir.from_bytes Skir.bytes_serializer "skir\xf2");

  (* invalid wire tag when expecting list (only 0, 246..250 are valid) *)
  let list_ser = Skir.list_serializer Skir.int32_serializer in
  assert_error (Skir.from_bytes list_ser "skir\xff");
  assert_error (Skir.from_bytes list_ser "skir\x01");
  assert_error (Skir.from_bytes list_ser "skir\xf2");

  (* invalid wire tag when expecting struct (only 0, 246..250 are valid) *)
  let default_pt = (0l, None) in
  let sa =
    Skir.Internal.make_struct_adapter ~record_id:"test.skir:Pt" ~doc:""
      ~default:default_pt
      ~new_mutable:(fun () -> (ref 0l, ref None))
      ~to_frozen:(fun (rx, ru) -> (!rx, !ru))
      ~get_unrecognized:(fun (_, u) -> u)
      ~set_unrecognized:(fun (_, ru) u -> ru := u)
  in
  Skir.Internal.add_struct_field sa ~name:"x" ~number:0
    ~serializer:Skir.int32_serializer
    ~getter:(fun (x, _) -> x)
    ~setter:(fun (rx, _) v -> rx := v)
    ~doc:"";
  Skir.Internal.finalize_struct sa;
  let pt_ser = Skir.Internal.struct_serializer sa in
  assert_error (Skir.from_bytes pt_ser "skir\xff");
  assert_error (Skir.from_bytes pt_ser "skir\x01");
  assert_error (Skir.from_bytes pt_ser "skir\xf2");

  (* invalid wire tag when expecting enum (only 0..241, 248, 251..254 are valid) *)
  let ea =
    Skir.Internal.make_enum_adapter ~record_id:"test.skir:En" ~doc:""
      ~default:0
      ~get_kind_ordinal:(fun x -> x)
      ~wrap_unrecognized:(fun _ -> 0)
      ~get_unrecognized:(fun _ -> None)
  in
  Skir.Internal.add_enum_constant_variant ea ~name:"a" ~number:1
    ~kind_ordinal:1 ~doc:"" ~instance:1;
  Skir.Internal.finalize_enum ea;
  let en_ser = Skir.Internal.enum_serializer ea in
  assert_error (Skir.from_bytes en_ser "skir\xff");
  assert_error (Skir.from_bytes en_ser "skir\xf2");
  assert_error (Skir.from_bytes en_ser "skir\xf6");

  (* Float wire tags (240, 241) decoded as numbers should clamp NaN/Infinity/out-of-range safely *)
  let nan_f64_bytes = Skir.to_bytes Skir.float64_serializer Float.nan in
  let pos_inf_f64_bytes = Skir.to_bytes Skir.float64_serializer Float.infinity in
  let neg_inf_f64_bytes =
    Skir.to_bytes Skir.float64_serializer Float.neg_infinity
  in
  assert (assert_ok (Skir.from_bytes Skir.int32_serializer nan_f64_bytes) = 0l);
  assert (
    assert_ok (Skir.from_bytes Skir.int32_serializer pos_inf_f64_bytes)
    = Int32.max_int);
  assert (
    assert_ok (Skir.from_bytes Skir.int32_serializer neg_inf_f64_bytes)
    = Int32.min_int);
  assert (assert_ok (Skir.from_bytes Skir.int64_serializer nan_f64_bytes) = 0L);
  assert (
    assert_ok (Skir.from_bytes Skir.int64_serializer pos_inf_f64_bytes)
    = Int64.max_int);
  assert (
    assert_ok (Skir.from_bytes Skir.int64_serializer neg_inf_f64_bytes)
    = Int64.min_int);
  assert (assert_ok (Skir.from_bytes Skir.hash64_serializer nan_f64_bytes) = 0L);
  assert (
    assert_ok (Skir.from_bytes Skir.hash64_serializer pos_inf_f64_bytes) = -1L);
  assert (
    assert_ok (Skir.from_bytes Skir.hash64_serializer neg_inf_f64_bytes) = 0L)

let test_method_descriptors () =
  let m1 : (string, string) Skir.method_ =
    {
      name = "Unary";
      number = 1L;
      request_serializer = Skir.string_serializer;
      response_serializer = Skir.string_serializer;
      doc = "Unary doc";
    }
  in
  let m2 : (string, string) Skir.response_streaming_method =
    {
      name = "RespStream";
      number = 2L;
      request_serializer = Skir.string_serializer;
      response_serializer = Skir.string_serializer;
      doc = "";
    }
  in
  let m3 : (string, string) Skir.request_streaming_method =
    {
      name = "ReqStream";
      number = 3L;
      request_serializer = Skir.string_serializer;
      response_serializer = Skir.string_serializer;
      doc = "";
    }
  in
  let m4 : (string, string) Skir.bidi_streaming_method =
    {
      name = "BidiStream";
      number = 4L;
      request_serializer = Skir.string_serializer;
      response_serializer = Skir.string_serializer;
      doc = "";
    }
  in
  assert (not (Skir.Method.request_stream m1));
  assert (not (Skir.Method.response_stream m1));
  assert (not (Skir.Response_streaming_method.request_stream m2));
  assert (Skir.Response_streaming_method.response_stream m2);
  assert (Skir.Request_streaming_method.request_stream m3);
  assert (not (Skir.Request_streaming_method.response_stream m3));
  assert (Skir.Bidi_streaming_method.request_stream m4);
  assert (Skir.Bidi_streaming_method.response_stream m4);
  let a1 = Skir.Any_method.of_method m1 in
  let a2 = Skir.Any_method.of_response_streaming_method m2 in
  let a3 = Skir.Any_method.of_request_streaming_method m3 in
  let a4 = Skir.Any_method.of_bidi_streaming_method m4 in
  assert (a1.name = "Unary" && (not a1.request_stream) && not a1.response_stream);
  assert (a2.name = "RespStream" && (not a2.request_stream) && a2.response_stream);
  assert (a3.name = "ReqStream" && a3.request_stream && not a3.response_stream);
  assert (a4.name = "BidiStream" && a4.request_stream && a4.response_stream)

let test_headers () =
  let h0 = Skir.Headers.empty in
  assert (Skir.Headers.is_empty h0);
  let h1 =
    h0
    |> Skir.Headers.set "X-Test" "one"
    |> Skir.Headers.append "x-test" "two"
    |> Skir.Headers.set "Authorization" "Bearer tok"
  in
  assert (Skir.Headers.is_empty h0);
  assert (not (Skir.Headers.is_empty h1));
  assert (Skir.Headers.has "X-TEST" h1);
  assert (Skir.Headers.get_first "x-test" h1 = Some "one");
  assert (Skir.Headers.get_all "X-Test" h1 = [ "one"; "two" ]);
  assert (Skir.Headers.get "x-test" h1 = Some "one, two");
  let h2 = Skir.Headers.set "X-Test" "replaced" h1 in
  assert (Skir.Headers.get_all "x-test" h2 = [ "replaced" ]);
  let h3 = Skir.Headers.delete "authorization" h2 in
  assert (not (Skir.Headers.has "authorization" h3));
  let h_from_mm =
    Skir.Headers.from_multi_map [ ("X-A", [ "1"; "2" ]); ("X-B", [ "3" ]) ]
  in
  assert (Skir.Headers.to_multi_map h_from_mm = [ ("x-a", [ "1"; "2" ]); ("x-b", [ "3" ]) ]);
  let overridden =
    Skir.Headers.overridden_with h_from_mm
      (Skir.Headers.of_list [ ("x-a", "9"); ("x-c", "4") ])
  in
  assert (Skir.Headers.get_all "x-a" overridden = [ "9" ]);
  assert (Skir.Headers.get_all "x-b" overridden = [ "3" ]);
  assert (Skir.Headers.get_all "x-c" overridden = [ "4" ]);
  let merged =
    Skir.Headers.merged_with h_from_mm (Skir.Headers.of_list [ ("x-a", "9") ])
  in
  assert (Skir.Headers.get_all "x-a" merged = [ "1"; "2"; "9" ])

let test_rpc_error () =
  let all_codes =
    [
      Skir.Cancelled;
      Skir.Unknown;
      Skir.Invalid_argument;
      Skir.Deadline_exceeded;
      Skir.Not_found;
      Skir.Already_exists;
      Skir.Permission_denied;
      Skir.Resource_exhausted;
      Skir.Failed_precondition;
      Skir.Aborted;
      Skir.Out_of_range;
      Skir.Unimplemented;
      Skir.Internal;
      Skir.Unavailable;
      Skir.Data_loss;
      Skir.Unauthenticated;
    ]
  in
  List.iteri
    (fun idx code ->
      let wire = idx + 1 in
      assert (Skir.Rpc_error.wire_number code = wire);
      assert (Skir.Rpc_error.of_wire_number wire = Some code);
      let s = Skir.Rpc_error.code_to_string code in
      assert (Skir.Rpc_error.code_of_string s = Some code);
      let http = Skir.Rpc_error.to_http_status code in
      assert (http >= 400 && http < 600))
    all_codes;
  assert (Skir.Rpc_error.of_http_status 404 = Skir.Not_found);
  assert (Skir.Rpc_error.of_http_status 401 = Skir.Unauthenticated);
  assert (Skir.Rpc_error.of_http_status 503 = Skir.Unavailable);
  assert (Skir.Rpc_error.of_http_status 429 = Skir.Resource_exhausted);
  let err =
    Skir.Rpc_error.create Skir.Invalid_argument "bad input"
    |> Skir.Rpc_error.with_detail Skir.string_serializer "field:name"
    |> Skir.Rpc_error.with_detail Skir.int32_serializer 42l
    |> Skir.Rpc_error.with_detail Skir.string_serializer "field:age"
  in
  assert (Skir.Rpc_error.get_detail Skir.string_serializer err = Some "field:name");
  assert (Skir.Rpc_error.get_details Skir.string_serializer err = [ "field:name"; "field:age" ]);
  assert (Skir.Rpc_error.get_detail Skir.int32_serializer err = Some 42l);
  assert (Skir.Rpc_error.get_detail Skir.bool_serializer err = None);
  let b64 = Skir.Rpc_error.encode_details_base64 err.raw_details in
  let decoded_raw = Skir.Rpc_error.decode_details_base64 b64 in
  let err2 = Skir.Rpc_error.create ~raw_details:decoded_raw Skir.Invalid_argument "bad input" in
  assert (Skir.Rpc_error.get_details Skir.string_serializer err2 = [ "field:name"; "field:age" ]);
  assert (Skir.Rpc_error.get_detail Skir.int32_serializer err2 = Some 42l)

let test_simple_rpc_client_and_service_errors () =
  let fail_method : (string option, string) Skir.Method.t =
    {
      name = "FailOrEcho";
      number = 202L;
      request_serializer = Skir.optional_serializer Skir.string_serializer;
      response_serializer = Skir.string_serializer;
      doc = "";
    }
  in
  let logged = ref 0 in
  let svc =
    Skir.Service.create ~error_logger:(fun _ -> incr logged) ()
  in
  Skir.Service.add_method svc fail_method (fun req _meta ->
      match req with
      | None -> "was_null"
      | Some "not_found" ->
        Skir.Rpc_error.raise_error Skir.Not_found "missing item"
      | Some "boom" -> failwith "secret internal crash"
      | Some s -> "ok:" ^ s);
  (* JSON object with explicit null request *)
  let r_null =
    Skir.Service.handle_request svc "{\"method\":\"FailOrEcho\",\"request\":null}" ()
  in
  assert (r_null.status_code = 200);
  assert (r_null.data = "\"was_null\"");
  (* Rpc_error maps to 404 and preserves message *)
  let r_nf =
    Skir.Service.handle_request svc "FailOrEcho:202::\"not_found\"" ()
  in
  assert (r_nf.status_code = 404);
  assert (r_nf.data = "missing item");
  assert (!logged = 1);
  (* Unexpected error is masked by default *)
  let r_boom = Skir.Service.handle_request svc "FailOrEcho:202::\"boom\"" () in
  assert (r_boom.status_code = 500);
  assert (r_boom.data = "server error");
  assert (!logged = 2);

  (* Simple_rpc_client with custom transport (structured error + headers + deadline) *)
  let detail_b64 =
    let e =
      Skir.Rpc_error.create Skir.Permission_denied "denied"
      |> Skir.Rpc_error.with_detail Skir.string_serializer "need_admin"
    in
    Skir.Rpc_error.encode_details_base64 e.raw_details
  in
  let seen_req_hdrs = ref Skir.Headers.empty in
  let mock_transport ~url:_ ~headers ~body:_ ~timeout_ms:_ =
    seen_req_hdrs := headers;
    Ok
      {
        Skir.Simple_rpc_client.status_code = 403;
        headers =
          Skir.Headers.of_list
            [
              ("skir-status", "7");
              ("skir-message", "access%20denied");
              ("skir-status-details-bin", detail_b64);
              ("x-resp", "yes");
            ];
        body = "access denied";
      }
  in
  let client =
    Skir.Simple_rpc_client.create
      ~default_headers:(Skir.Headers.of_list [ ("x-auth", "default"); ("x-keep", "1") ])
      ~transport:mock_transport "https://example.com/rpc"
  in
  let seen_resp_hdrs = ref Skir.Headers.empty in
  (match
     Skir.Simple_rpc_client.invoke_remote
       ~headers:(Skir.Headers.of_list [ ("x-auth", "override") ])
       ~on_headers:(fun h -> seen_resp_hdrs := h)
       client fail_method (Some "hi")
   with
  | Ok _ -> failwith "Expected Rpc_error"
  | Error err ->
    assert (err.code = Skir.Permission_denied);
    assert (err.message = "access denied");
    assert (Skir.Rpc_error.get_detail Skir.string_serializer err = Some "need_admin");
    assert (Skir.Headers.get_first "x-resp" !seen_resp_hdrs = Some "yes");
    assert (Skir.Headers.get_first "x-auth" !seen_req_hdrs = Some "override");
    assert (Skir.Headers.get_first "x-keep" !seen_req_hdrs = Some "1"));
  (* Expired deadline returns Deadline_exceeded without calling transport *)
  (match
     Skir.Simple_rpc_client.invoke_remote ~deadline_ms:1L client fail_method
       (Some "hi")
   with
  | Error err -> assert (err.code = Skir.Deadline_exceeded)
  | Ok _ -> failwith "Expected Deadline_exceeded");
  Skir.Simple_rpc_client.close client;
  match Skir.Simple_rpc_client.invoke_remote client fail_method (Some "hi") with
  | Error err -> assert (err.code = Skir.Cancelled)
  | Ok _ -> failwith "Expected Cancelled after close"

let test_max_nesting_depth () =
  let assert_ok = function
    | Ok _ -> ()
    | Error e -> failwith ("expected Ok, got Error: " ^ e)
  in
  let assert_err = function
    | Ok _ -> failwith "expected Error, got Ok"
    | Error _ -> ()
  in
  (* JSON depth counts containers rather than scalar values *)
  List.iter
    (fun json ->
      assert_ok (Skir.Depth_utils.expect_json_depth_within_limit json 0))
    [ "0"; "true"; "null"; "\"text\"" ];
  List.iter
    (fun json ->
      assert_ok (Skir.Depth_utils.expect_json_depth_within_limit json 1);
      assert_err (Skir.Depth_utils.expect_json_depth_within_limit json 0))
    [ "[]"; "{}"; "[0]"; "{\"key\":0}"; "[0,1,2]" ];
  List.iter
    (fun json ->
      assert_ok (Skir.Depth_utils.expect_json_depth_within_limit json 2);
      assert_err (Skir.Depth_utils.expect_json_depth_within_limit json 1))
    [ "[[0]]"; "{\"key\":[]}"; "[{},[]]" ];

  (* JSON strings ignore delimiters and handle escaped quotes and backslashes *)
  let tricky = "[{]}\"\\\"\\\\" in
  let encoded_str = Skir.to_dense_json_code Skir.string_serializer tricky in
  assert_ok (Skir.Depth_utils.expect_json_depth_within_limit encoded_str 0);
  let list_str_ser = Skir.list_serializer Skir.string_serializer in
  assert_ok
    (Skir.Depth_utils.expect_json_depth_within_limit
       (Skir.to_dense_json_code list_str_ser [ tricky ])
       1);
  assert_ok (Skir.Depth_utils.expect_json_depth_within_limit "{\"[\\\"{\":0}" 1);
  assert_err
    (Skir.Depth_utils.expect_json_depth_within_limit
       ("[" ^ encoded_str ^ ",[]]")
       1);
  assert_err (Skir.Depth_utils.expect_json_depth_within_limit "]" 1);
  assert_err (Skir.Depth_utils.expect_json_depth_within_limit "[0" 1);
  assert_err (Skir.Depth_utils.expect_json_depth_within_limit "\"abc" 1);

  (* Binary depth counts arrays including empty arrays *)
  let strip_prefix s = String.sub s 4 (String.length s - 4) in
  let scalar_bytes = strip_prefix (Skir.to_bytes Skir.int32_serializer 42l) in
  assert_ok (Skir.Depth_utils.expect_binary_depth_within_limit scalar_bytes 0);

  let list_i32 = Skir.list_serializer Skir.int32_serializer in
  List.iter
    (fun values ->
      let payload = strip_prefix (Skir.to_bytes list_i32 values) in
      assert_ok (Skir.Depth_utils.expect_binary_depth_within_limit payload 1);
      assert_err (Skir.Depth_utils.expect_binary_depth_within_limit payload 0))
    [ []; [ 0l ]; [ 0l; 1l ]; [ 0l; 1l; 2l ]; [ 0l; 1l; 2l; 3l ] ];

  let nested_i32 = Skir.list_serializer list_i32 in
  List.iter
    (fun values ->
      let payload = strip_prefix (Skir.to_bytes nested_i32 values) in
      assert_ok (Skir.Depth_utils.expect_binary_depth_within_limit payload 2);
      assert_err (Skir.Depth_utils.expect_binary_depth_within_limit payload 1))
    [ [ [] ]; [ [ 0l ] ] ];

  (* Binary skips scalar payloads rather than interpreting them as nesting *)
  let scalar_payloads =
    [
      Skir.to_bytes Skir.int32_serializer (-1l);
      Skir.to_bytes Skir.int32_serializer (-1000l);
      Skir.to_bytes Skir.int32_serializer Int32.min_int;
      Skir.to_bytes Skir.int32_serializer 1000l;
      Skir.to_bytes Skir.int32_serializer Int32.max_int;
      Skir.to_bytes Skir.int64_serializer Int64.min_int;
      Skir.to_bytes Skir.hash64_serializer (-1L);
      Skir.to_bytes Skir.float32_serializer 1.5;
      Skir.to_bytes Skir.float64_serializer 1.5;
      Skir.to_bytes Skir.string_serializer "[[[{";
      Skir.to_bytes Skir.bytes_serializer "\247\250";
    ]
  in
  List.iter
    (fun payload ->
      assert_ok
        (Skir.Depth_utils.expect_binary_depth_within_limit
           (strip_prefix payload) 0))
    scalar_payloads;

  (* Binary enum wrappers add nesting levels *)
  List.iter
    (fun wire ->
      let payload = Printf.sprintf "%c\247\000" (Char.chr wire) in
      assert_ok (Skir.Depth_utils.expect_binary_depth_within_limit payload 2);
      assert_err (Skir.Depth_utils.expect_binary_depth_within_limit payload 1))
    [ 251; 252; 253; 254 ];

  (* Trailing binary bytes rejected *)
  assert_err (Skir.Depth_utils.expect_binary_depth_within_limit "\000\000" 0);

  (* Deep nesting (depth 10,000) handled iteratively without stack overflow *)
  let depth = 10_000 in
  let deep_json = String.make depth '[' ^ "0" ^ String.make depth ']' in
  assert_ok (Skir.Depth_utils.expect_json_depth_within_limit deep_json depth);
  assert_err
    (Skir.Depth_utils.expect_json_depth_within_limit deep_json (depth - 1));
  let deep_binary = String.make depth (Char.chr 247) ^ "\000" in
  assert_ok
    (Skir.Depth_utils.expect_binary_depth_within_limit deep_binary depth);
  assert_err
    (Skir.Depth_utils.expect_binary_depth_within_limit deep_binary (depth - 1));

  (* Negative depth limits rejected by Depth_utils *)
  assert_err (Skir.Depth_utils.expect_json_depth_within_limit "0" (-1));
  assert_err (Skir.Depth_utils.expect_binary_depth_within_limit "\000" (-1));

  (* Public serializer APIs *)
  let value = [ [ 42l ] ] in
  let json = Skir.to_dense_json_code nested_i32 value in
  let binary = Skir.to_bytes nested_i32 value in
  List.iter
    (fun policy ->
      assert (
        Skir.from_json_code ~unrecognized_values:policy ~max_nesting_depth:2
          nested_i32 json
        = Ok value);
      assert_err
        (Skir.from_json_code ~unrecognized_values:policy ~max_nesting_depth:1
           nested_i32 json);
      List.iter
        (fun bytes ->
          assert (
            Skir.from_bytes ~unrecognized_values:policy ~max_nesting_depth:2
              nested_i32 bytes
            = Ok value);
          assert_err
            (Skir.from_bytes ~unrecognized_values:policy ~max_nesting_depth:1
               nested_i32 bytes))
        [ binary; json ])
    [ Skir.Drop; Skir.Keep ];

  (* Negative depth limits disable checks in public APIs *)
  let v1 = [ 42l ] in
  let j1 = Skir.to_dense_json_code list_i32 v1 in
  let b1 = Skir.to_bytes list_i32 v1 in
  List.iter
    (fun max_d ->
      assert (Skir.from_json_code ~max_nesting_depth:max_d list_i32 j1 = Ok v1);
      assert (Skir.from_bytes ~max_nesting_depth:max_d list_i32 b1 = Ok v1);
      assert (Skir.from_bytes ~max_nesting_depth:max_d list_i32 j1 = Ok v1))
    [ -1; -2 ];

  (* Zero depth allows scalars and rejects containers *)
  assert (Skir.from_json_code ~max_nesting_depth:0 Skir.int32_serializer "42" = Ok 42l);
  assert (
    Skir.from_bytes ~max_nesting_depth:0 Skir.int32_serializer
      (Skir.to_bytes Skir.int32_serializer 42l)
    = Ok 42l);
  assert (Skir.from_bytes ~max_nesting_depth:0 Skir.int32_serializer "42" = Ok 42l);
  assert_err (Skir.from_json_code ~max_nesting_depth:0 list_i32 "[]");
  assert_err
    (Skir.from_bytes ~max_nesting_depth:0 list_i32 (Skir.to_bytes list_i32 []));
  assert_err (Skir.from_bytes ~max_nesting_depth:0 list_i32 "[]");

  (* Service max_nesting_depth enforcement *)
  let nested_method : (int32 list list, int32 list list) Skir.Method.t =
    {
      name = "Nested";
      number = 42L;
      request_serializer = nested_i32;
      response_serializer = nested_i32;
      doc = "";
    }
  in
  let svc = Skir.Service.create ~max_nesting_depth:2 () in
  Skir.Service.add_method svc nested_method (fun req _meta -> req);
  let r_ok_colon =
    Skir.Service.handle_request svc "Nested:42::[[1,2]]" ()
  in
  assert (r_ok_colon.status_code = 200);
  let r_err_colon =
    Skir.Service.handle_request svc "Nested:42::[[[1]]]" ()
  in
  assert (r_err_colon.status_code = 400);
  let r_ok_json =
    Skir.Service.handle_request svc
      "{\"method\":\"Nested\",\"request\":[[1,2]]}" ()
  in
  assert (r_ok_json.status_code = 200);
  let r_err_json =
    Skir.Service.handle_request svc
      "{\"method\":\"Nested\",\"request\":[[[1]]]}" ()
  in
  assert (r_err_json.status_code = 400)

let () =
  test_timestamps ();
  test_primitive_serializers ();
  test_struct_and_enum_adapters ();
  test_service ();
  test_invalid_wire_tags ();
  test_method_descriptors ();
  test_headers ();
  test_rpc_error ();
  test_simple_rpc_client_and_service_errors ();
  test_max_nesting_depth ();
  print_endline "All OCaml skir_client unit tests passed!"
