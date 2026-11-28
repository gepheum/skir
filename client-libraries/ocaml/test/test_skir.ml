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
      Skir.Service_client.create
        (Printf.sprintf "http://localhost:%d/myapi" port)
    in
    let rpc_res =
      assert_ok
        (Skir.Service_client.invoke_remote client echo_method "ping")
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

let () =
  test_timestamps ();
  test_primitive_serializers ();
  test_struct_and_enum_adapters ();
  test_service ();
  test_invalid_wire_tags ();
  print_endline "All OCaml skir_client unit tests passed!"
