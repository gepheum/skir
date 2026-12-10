open Skir_rpc

let assert_ok = function
  | Ok v -> v
  | Error err -> failwith ("Expected Ok, got Error: " ^ Rpc_error.to_string err)

let assert_err = function
  | Error err -> err
  | Ok _ -> failwith "Expected Error, got Ok"

(* Sample method descriptors *)
let echo_method : (string, string) Skir.Method.t =
  {
    name = "Echo";
    number = 1001L;
    request_serializer = Skir.string_serializer;
    response_serializer = Skir.string_serializer;
    doc = "Echoes the input string.";
  }

let count_stream_method : (int32, int32) Skir.Response_streaming_method.t =
  {
    name = "CountStream";
    number = 1002L;
    request_serializer = Skir.int32_serializer;
    response_serializer = Skir.int32_serializer;
    doc = "Streams numbers 1..N.";
  }

let sum_stream_method : (int32, int32) Skir.Request_streaming_method.t =
  {
    name = "SumStream";
    number = 1003L;
    request_serializer = Skir.int32_serializer;
    response_serializer = Skir.int32_serializer;
    doc = "Sums streamed int32 values.";
  }

let chat_bidi_method : (string, string) Skir.Bidi_streaming_method.t =
  {
    name = "Chat";
    number = 1004L;
    request_serializer = Skir.string_serializer;
    response_serializer = Skir.string_serializer;
    doc = "Bidirectional echo chat.";
  }

(* ============================================================================
   1. Protocol Primitives Tests
   ============================================================================ *)

let test_timeout () =
  assert (Timeout.format_timeout_ms 500L = "500m");
  assert (Timeout.parse_timeout_ms "500m" = Some 500L);
  assert (Timeout.parse_timeout_ms "2S" = Some 2000L);
  assert (Timeout.parse_timeout_ms "3M" = Some 180_000L);
  assert (Timeout.parse_timeout_ms "1H" = Some 3_600_000L);
  assert (Timeout.parse_timeout_ms "1500u" = Some 2L);
  assert (Timeout.parse_timeout_ms "1500000n" = Some 2L);
  assert (Timeout.parse_timeout_ms "invalid" = None)

let test_compression_and_zip_bomb () =
  let payload = String.make 4096 'A' in
  List.iter
    (fun (codec : Compression.codec) ->
      let compressed = codec.compress payload in
      assert (String.length compressed < String.length payload);
      let decompressed =
        assert_ok (codec.decompress ~max_output_bytes:8192 compressed)
      in
      assert (decompressed = payload);
      (* Zip-bomb protection: limit < decompressed size must fail with Resource_exhausted *)
      let bomb_err =
        assert_err (codec.decompress ~max_output_bytes:1024 compressed)
      in
      assert (bomb_err.code = Skir.Resource_exhausted))
    [ Compression.gzip; Compression.deflate ]

let test_framing () =
  let msg = String.make 512 'X' in
  let encoded =
    assert_ok
      (Framing.encode_message_frame ~codec:Compression.gzip
         ~min_compression_bytes:256 ~max_send_message_bytes:4096 msg)
  in
  let dec = Framing.Decoder.create ~max_receive_message_bytes:4096 () in
  (* Feed byte-by-byte to test incremental framing *)
  let frames = ref [] in
  for i = 0 to String.length encoded - 1 do
    let fs = assert_ok (Framing.Decoder.push dec (String.sub encoded i 1)) in
    frames := !frames @ fs
  done;
  assert (List.length !frames = 1);
  assert_ok (Framing.Decoder.finish dec);
  let f = List.hd !frames in
  assert (f.flags = Framing.flag_compressed);
  let decoded =
    assert_ok
      (Framing.decode_frame_payload ~codec:Compression.gzip
         ~max_receive_message_bytes:4096 f)
  in
  assert (decoded = msg);

  (* Truncated frame at EOF must produce Data_loss *)
  let dec2 = Framing.Decoder.create () in
  ignore (assert_ok (Framing.Decoder.push dec2 "\x00\x00\x00"));
  let err = assert_err (Framing.Decoder.finish dec2) in
  assert (err.code = Skir.Data_loss);

  (* EOS frame round-trip with details and trailers *)
  let detail_err =
    Rpc_error.create Skir.Permission_denied "forbidden"
    |> Rpc_error.with_detail Skir.string_serializer "role:admin"
  in
  let eos_bytes =
    Framing.encode_end_stream_frame ~codec:Compression.identity
      ~min_compression_bytes:256
      {
        code = Rpc_error.wire_number detail_err.code;
        message = detail_err.message;
        raw_details = detail_err.raw_details;
        trailers = Headers.of_list [ ("x-tr", "v1"); ("x-tr", "v2") ];
      }
  in
  let dec3 = Framing.Decoder.create () in
  let fs3 = assert_ok (Framing.Decoder.push dec3 eos_bytes) in
  assert (List.length fs3 = 1);
  let eos = assert_ok (Framing.decode_end_stream_json (List.hd fs3).payload) in
  assert (eos.code = Rpc_error.wire_number Skir.Permission_denied);
  assert (eos.message = "forbidden");
  assert (Headers.get_all "x-tr" eos.trailers = [ "v1"; "v2" ]);
  let reconstructed =
    Rpc_error.create ~raw_details:eos.raw_details Skir.Permission_denied
      eos.message
  in
  assert (Rpc_error.get_detail Skir.string_serializer reconstructed = Some "role:admin")

let test_hpack () =
  let enc = Hpack.create_encoder () in
  let dec = Hpack.create_decoder () in
  let hdrs =
    [
      (":method", "POST");
      (":scheme", "http");
      (":path", "/myapi/Echo:1001");
      (":authority", "127.0.0.1:8080");
      ("content-type", "application/skir");
      ("x-custom", "hello-world");
    ]
  in
  let block = Hpack.encode enc hdrs in
  match Hpack.decode dec block with
  | Error e -> failwith ("HPACK decode failed: " ^ e)
  | Ok decoded -> assert (decoded = hdrs)

(* ============================================================================
   2. Full E2E Tests (All 4 Modes, Compression, Headers/Trailers, Errors,
      Interceptors, Deadlines, Cancellation, Parent Context, Retries, DNS LB,
      Wait-For-Ready, Health, HTTP/1.1 & Simple_rpc_client, TLS/mTLS)
   ============================================================================ *)

let http1_raw_request ~host ~port ~raw_req : int * string =
  let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.connect sock (Unix.ADDR_INET (Unix.inet_addr_of_string host, port));
  let tr = Tls_transport.create_plain sock in
  Fun.protect
    ~finally:(fun () -> Tls_transport.close tr)
    (fun () ->
      Tls_transport.write_all tr raw_req;
      let status_line = Option.value ~default:"" (Tls_transport.read_line tr) in
      let status =
        match String.split_on_char ' ' status_line with
        | _ :: s :: _ -> Option.value ~default:0 (int_of_string_opt s)
        | _ -> 0
      in
      let content_len = ref None in
      let is_chunked = ref false in
      let rec read_h () =
        match Tls_transport.read_line tr with
        | None | Some "" -> ()
        | Some line ->
          (match String.index_opt line ':' with
          | Some idx ->
            let k =
              String.lowercase_ascii (String.trim (String.sub line 0 idx))
            in
            let v =
              String.trim
                (String.sub line (idx + 1) (String.length line - idx - 1))
            in
            if k = "content-length" then content_len := int_of_string_opt v
            else if
              k = "transfer-encoding"
              && String.lowercase_ascii v = "chunked"
            then is_chunked := true
          | None -> ());
          read_h ()
      in
      read_h ();
      let body =
        if !is_chunked then (
          let buf = Buffer.create 256 in
          let rec read_chunks () =
            match Tls_transport.read_line tr with
            | None -> ()
            | Some sz_line -> (
              let sz_str =
                match String.index_opt sz_line ';' with
                | Some i -> String.sub sz_line 0 i
                | None -> sz_line
              in
              match int_of_string_opt ("0x" ^ String.trim sz_str) with
              | Some 0 | None -> ()
              | Some n -> (
                match Tls_transport.read_exact tr n with
                | None -> ()
                | Some data ->
                  Buffer.add_string buf data;
                  ignore (Tls_transport.read_line tr);
                  read_chunks ()))
          in
          read_chunks ();
          Buffer.contents buf)
        else
          match !content_len with
        | Some n -> Option.value ~default:"" (Tls_transport.read_exact tr n)
        | None ->
          let buf = Buffer.create 256 in
          let rec drain () =
            match Tls_transport.read_some tr 4096 with
            | None -> Buffer.contents buf
            | Some chunk ->
              Buffer.add_string buf chunk;
              drain ()
          in
          drain ()
      in
      (status, body))

let test_all_four_modes_compression_headers_errors_interceptors () =
  let server_ic_seen = ref [] in
  let server_ic : string Rpc_server.server_interceptor =
   fun call next ->
    server_ic_seen := call.method_.name :: !server_ic_seen;
    Headers.Builder.set call.ctx.response_headers "x-server-ic" "ran";
    next ()
  in
  let server =
    Rpc_server.create_with_auth ~base_path:"/rpc"
      ~response_compression:"gzip"
      ~min_compression_bytes:32
      ~interceptors:[ server_ic ]
      ~auth_extractor:(fun hdrs ->
        match Headers.get_first "authorization" hdrs with
        | Some tok -> tok
        | None -> Rpc_error.raise_error Skir.Unauthenticated "missing auth")
      ()
  in
  Rpc_server.add_method server echo_method (fun req ctx ->
      if req = "error_with_detail" then
        let err =
          Rpc_error.create Skir.Invalid_argument "bad payload"
          |> Rpc_error.with_detail Skir.string_serializer "detail-info"
          |> Rpc_error.with_detail Skir.int32_serializer 77l
        in
        raise (Rpc_error.Rpc_exn err)
      else (
        Headers.Builder.set ctx.response_headers "x-echo-hdr" "ok";
        Headers.Builder.append ctx.response_trailers "x-trailer" "t1";
        Headers.Builder.append ctx.response_trailers "x-trailer" "t2";
        req ^ "|" ^ ctx.auth));

  Rpc_server.add_response_streaming_method server count_stream_method
    (Rpc_server.using_stream_writer (fun n writer ctx ->
         Rpc_server.flush_response_headers ctx;
         for i = 1 to Int32.to_int n do
           if i = 3 && Int32.to_int n = 99 then
             Rpc_error.raise_error Skir.Aborted "mid-stream abort";
           writer.write (Int32.of_int i)
         done;
         Headers.Builder.set ctx.response_trailers "x-stream-done" "yes"));

  Rpc_server.add_request_streaming_method server sum_stream_method
    (fun reader _ctx ->
      let acc = ref 0l in
      Rpc_server.stream_reader_iter (fun x -> acc := Int32.add !acc x) reader;
      !acc);

  Rpc_server.add_bidi_streaming_method server chat_bidi_method
    (Rpc_server.using_stream_writer (fun reader writer _ctx ->
         Rpc_server.stream_reader_iter
           (fun msg -> writer.write ("reply:" ^ msg))
           reader));

  let addr = Rpc_server.listen server in
  Fun.protect
    ~finally:(fun () -> Rpc_server.shutdown server)
    (fun () ->
      let client_ic_count = ref 0 in
      let client_ic : Streaming_rpc_client.client_interceptor =
       fun call next ->
        incr client_ic_count;
        Streaming_rpc_client.with_header call "x-client-ic" "yes";
        next ()
      in
      let client =
        Streaming_rpc_client.create
          ~default_headers:(Headers.of_list [ ("authorization", "Bearer tok1") ])
          ~request_compression:"gzip"
          ~min_compression_bytes:32
          ~interceptors:[ client_ic ]
          [ addr.url ]
      in
      Fun.protect
        ~finally:(fun () -> Streaming_rpc_client.close client)
        (fun () ->
          (* Pre-warm *)
          assert_ok (Streaming_rpc_client.connect client);

          (* 1. Unary + headers + trailers + gzip compression *)
          let seen_hdrs = ref Headers.empty in
          let seen_trailers = ref Headers.empty in
          let long_msg = String.make 128 'z' in
          let resp =
            assert_ok
              (Streaming_rpc_client.invoke_remote
                 ~options:
                   {
                     Streaming_rpc_client.default_call_options with
                     on_headers = Some (fun h -> seen_hdrs := h);
                     on_trailers = Some (fun t -> seen_trailers := t);
                   }
                 client echo_method long_msg)
          in
          assert (resp = long_msg ^ "|Bearer tok1");
          assert (Headers.get_first "x-echo-hdr" !seen_hdrs = Some "ok");
          assert (Headers.get_first "x-server-ic" !seen_hdrs = Some "ran");
          assert (Headers.get_first "skir-encoding" !seen_hdrs = Some "gzip");
          assert (Headers.get_all "x-trailer" !seen_trailers = [ "t1"; "t2" ]);

          (* Typed error details *)
          let err =
            assert_err
              (Streaming_rpc_client.invoke_remote client echo_method
                 "error_with_detail")
          in
          assert (err.code = Skir.Invalid_argument);
          assert (err.message = "bad payload");
          assert (Rpc_error.get_detail Skir.string_serializer err = Some "detail-info");
          assert (Rpc_error.get_detail Skir.int32_serializer err = Some 77l);

          (* 2. Response streaming *)
          let rs =
            assert_ok
              (Streaming_rpc_client.invoke_response_stream client
                 count_stream_method 4l)
          in
          let items = assert_ok (Streaming_rpc_client.response_stream_to_list rs) in
          assert (items = [ 1l; 2l; 3l; 4l ]);
          assert (Headers.get_first "x-stream-done" (rs.trailers ()) = Some "yes");

          (* Mid-stream error *)
          let rs_err =
            assert_ok
              (Streaming_rpc_client.invoke_response_stream client
                 count_stream_method 99l)
          in
          assert (assert_ok (rs_err.next ()) = Some 1l);
          assert (assert_ok (rs_err.next ()) = Some 2l);
          let mid_err = assert_err (rs_err.next ()) in
          assert (mid_err.code = Skir.Aborted);
          assert (mid_err.message = "mid-stream abort");

          (* 3. Request streaming (Seq + push-based) *)
          let sum1 =
            assert_ok
              (Streaming_rpc_client.invoke_request_stream client
                 sum_stream_method
                 (List.to_seq [ 10l; 20l; 30l ]))
          in
          assert (sum1 = 60l);

          let wcall =
            assert_ok
              (Streaming_rpc_client.open_client_stream client sum_stream_method)
          in
          assert_ok (wcall.write 5l);
          assert_ok (wcall.write 7l);
          wcall.end_write ();
          assert (assert_ok (wcall.response ()) = 12l);

          (* 4. Bidi streaming *)
          let bidi =
            assert_ok
              (Streaming_rpc_client.open_bidi_stream client chat_bidi_method)
          in
          assert_ok (bidi.write "hello");
          assert (assert_ok (bidi.next ()) = Some "reply:hello");
          assert_ok (bidi.write "world");
          assert (assert_ok (bidi.next ()) = Some "reply:world");
          bidi.end_write ();
          assert (assert_ok (bidi.next ()) = None);

          assert (!client_ic_count >= 5);
          assert (List.mem "Echo" !server_ic_seen);

          (* 5. Simple_rpc_client against Rpc_server *)
          let simple =
            Simple_rpc_client.create
              ~default_headers:
                (Headers.of_list [ ("authorization", "Bearer simple-tok") ])
              addr.url
          in
          let s_resp =
            assert_ok (Simple_rpc_client.invoke_remote simple echo_method "hi")
          in
          assert (s_resp = "hi|Bearer simple-tok");
          let s_err =
            assert_err
              (Simple_rpc_client.invoke_remote simple echo_method
                 "error_with_detail")
          in
          assert (s_err.code = Skir.Invalid_argument);
          assert (Rpc_error.get_detail Skir.string_serializer s_err = Some "detail-info");

          (* 6. HTTP/1.1 ?list, ?studio, OPTIONS CORS, GET query-string RPC, /healthz *)
          let st_list, body_list =
            http1_raw_request ~host:addr.host ~port:addr.port
              ~raw_req:"GET /rpc?list HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
          in
          assert (st_list = 200);
          assert (
            match Skir.Json.parse body_list with
            | Ok (Skir.Json.Object [ ("methods", Skir.Json.Array ms) ]) ->
              List.length ms = 4 (* excludes health -1 and -2 *)
            | _ -> false);

          let st_studio, body_studio =
            http1_raw_request ~host:addr.host ~port:addr.port
              ~raw_req:"GET /rpc?studio HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
          in
          assert (st_studio = 200);
          assert (String.length body_studio > 50);

          let st_opt, _ =
            http1_raw_request ~host:addr.host ~port:addr.port
              ~raw_req:"OPTIONS /rpc HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
          in
          assert (st_opt = 204);

          let st_get, body_get =
            http1_raw_request ~host:addr.host ~port:addr.port
              ~raw_req:
                "GET /rpc?Echo%3A1001%3A%3A%22from-get%22 HTTP/1.1\r\nHost: \
                 localhost\r\nAuthorization: Bearer g\r\nConnection: \
                 close\r\n\r\n"
          in
          assert (st_get = 200);
          assert (body_get = "\"from-get|Bearer g\"");

          let st_hz, body_hz =
            http1_raw_request ~host:addr.host ~port:addr.port
              ~raw_req:"GET /rpc/healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
          in
          assert (st_hz = 200 && body_hz = "SERVING")))

let test_deadlines_cancellation_and_parent_context () =
  let backend_cancelled = ref false in
  let backend = Rpc_server.create () in
  Rpc_server.add_method backend echo_method (fun req ctx ->
      if req = "slow" then (
        let rec wait i =
          if Rpc_server.is_cancelled ctx then backend_cancelled := true
          else if i < 60 then (
            Thread.delay 0.02;
            wait (i + 1))
        in
        wait 0;
        "slow-done")
      else "fast:" ^ req);
  Rpc_server.add_response_streaming_method backend count_stream_method
    (Rpc_server.using_stream_writer (fun _n writer ctx ->
         let i = ref 1 in
         while not (Rpc_server.is_cancelled ctx) && !i <= 100 do
           writer.write (Int32.of_int !i);
           incr i;
           Thread.delay 0.01
         done;
         if Rpc_server.is_cancelled ctx then backend_cancelled := true));
  let b_addr = Rpc_server.listen backend in

  let b_client = Streaming_rpc_client.create [ b_addr.url ] in
  let frontend = Rpc_server.create () in
  Rpc_server.add_method frontend echo_method (fun req ctx ->
      let opts =
        {
          Streaming_rpc_client.default_call_options with
          parent_context = Some (Streaming_rpc_client.parent_context_of ctx);
        }
      in
      match Streaming_rpc_client.invoke_remote ~options:opts b_client echo_method req with
      | Ok v -> v
      | Error err -> raise (Rpc_error.Rpc_exn err));
  let f_addr = Rpc_server.listen frontend in
  let f_client = Streaming_rpc_client.create [ f_addr.url ] in

  Fun.protect
    ~finally:(fun () ->
      Streaming_rpc_client.close f_client;
      Streaming_rpc_client.close b_client;
      Rpc_server.shutdown frontend;
      Rpc_server.shutdown backend)
    (fun () ->
      (* Cascading deadline via parent_context *)
      let dl_err =
        assert_err
          (Streaming_rpc_client.invoke_remote
             ~options:
               {
                 Streaming_rpc_client.default_call_options with
                 timeout_ms = Some 80;
               }
             f_client echo_method "slow")
      in
      assert (dl_err.code = Skir.Deadline_exceeded);

      (* Early client cancellation propagates RST_STREAM(CANCEL) to server *)
      backend_cancelled := false;
      let rs =
        assert_ok
          (Streaming_rpc_client.invoke_response_stream b_client
             count_stream_method 100l)
      in
      assert (assert_ok (rs.next ()) = Some 1l);
      rs.cancel ();
      Thread.delay 0.1;
      assert !backend_cancelled)

let test_retries_dns_lb_and_wait_for_ready () =
  (* 1. Unary retry policy *)
  let attempts = ref 0 in
  let s1 = Rpc_server.create () in
  Rpc_server.add_method s1 echo_method (fun req _ctx ->
      incr attempts;
      if !attempts < 3 then
        Rpc_error.raise_error Skir.Unavailable "transient error"
      else "ok:" ^ req);
  let a1 = Rpc_server.listen s1 in
  let c1 =
    Streaming_rpc_client.create
      ~retry_policy:
        {
          Streaming_rpc_client.default_retry_policy with
          max_attempts = 3;
          initial_backoff_ms = 10;
        }
      [ a1.url ]
  in
  Fun.protect
    ~finally:(fun () ->
      Streaming_rpc_client.close c1;
      Rpc_server.shutdown s1)
    (fun () ->
      let r = assert_ok (Streaming_rpc_client.invoke_remote c1 echo_method "try") in
      assert (r = "ok:try");
      assert (!attempts = 3));

  (* 2. DNS load balancing (Round_robin & Pick_first) *)
  let s_a = Rpc_server.create () in
  let s_b = Rpc_server.create () in
  Rpc_server.add_method s_a echo_method (fun _ _ -> "A");
  Rpc_server.add_method s_b echo_method (fun _ _ -> "B");
  let aa = Rpc_server.listen s_a in
  let ab = Rpc_server.listen s_b in
  let c_rr =
    Streaming_rpc_client.create ~load_balancing_policy:Round_robin
      [ aa.url; ab.url ]
  in
  let c_pf =
    Streaming_rpc_client.create ~load_balancing_policy:Pick_first
      [ aa.url; ab.url ]
  in
  let c_dns =
    Streaming_rpc_client.create
      ~dns_resolver:(fun _ -> [ "127.0.0.1" ])
      ~dns_refresh_interval_ms:0
      [ Printf.sprintf "dns:///my.svc.local:%d" aa.port ]
  in
  Fun.protect
    ~finally:(fun () ->
      Streaming_rpc_client.close c_rr;
      Streaming_rpc_client.close c_pf;
      Streaming_rpc_client.close c_dns;
      Rpc_server.shutdown s_a;
      Rpc_server.shutdown s_b)
    (fun () ->
      let r1 = assert_ok (Streaming_rpc_client.invoke_remote c_rr echo_method "") in
      let r2 = assert_ok (Streaming_rpc_client.invoke_remote c_rr echo_method "") in
      assert ((r1 = "A" && r2 = "B") || (r1 = "B" && r2 = "A"));
      let p1 = assert_ok (Streaming_rpc_client.invoke_remote c_pf echo_method "") in
      let p2 = assert_ok (Streaming_rpc_client.invoke_remote c_pf echo_method "") in
      assert (p1 = "A" && p2 = "A");
      let d1 = assert_ok (Streaming_rpc_client.invoke_remote c_dns echo_method "") in
      assert (d1 = "A"));

  (* 3. wait_for_ready against delayed server startup *)
  let probe = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.setsockopt probe Unix.SO_REUSEADDR true;
  Unix.bind probe (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  let delayed_port =
    match Unix.getsockname probe with
    | Unix.ADDR_INET (_, p) -> p
    | _ -> failwith "expected inet"
  in
  Unix.close probe;
  let delayed_srv = Rpc_server.create () in
  Rpc_server.add_method delayed_srv echo_method (fun req _ -> "ready:" ^ req);
  ignore
    (Thread.create
       (fun () ->
         Thread.delay 0.08;
         ignore (Rpc_server.listen ~port:delayed_port delayed_srv))
       ());
  let c_wfr =
    Streaming_rpc_client.create
      [ Printf.sprintf "http://127.0.0.1:%d" delayed_port ]
  in
  Fun.protect
    ~finally:(fun () ->
      Streaming_rpc_client.close c_wfr;
      Rpc_server.shutdown delayed_srv)
    (fun () ->
      let res =
        assert_ok
          (Streaming_rpc_client.invoke_remote
             ~options:
               {
                 Streaming_rpc_client.default_call_options with
                 wait_for_ready = true;
                 timeout_ms = Some 2000;
               }
             c_wfr echo_method "go")
      in
      assert (res = "ready:go"))

let test_health_check_and_watch () =
  let srv = Rpc_server.create () in
  let addr = Rpc_server.listen srv in
  let client = Streaming_rpc_client.create [ addr.url ] in
  Fun.protect
    ~finally:(fun () ->
      Streaming_rpc_client.close client;
      Rpc_server.shutdown srv)
    (fun () ->
      assert (assert_ok (Streaming_rpc_client.check_health client) = Health.Serving);
      let nf =
        assert_err (Streaming_rpc_client.check_health ~service:"unknown" client)
      in
      assert (nf.code = Skir.Not_found);
      let ws = assert_ok (Streaming_rpc_client.watch_health client) in
      assert (assert_ok (ws.next ()) = Some Health.Serving);
      Rpc_server.set_health_status srv ~service:"" Health.Not_serving;
      assert (assert_ok (ws.next ()) = Some Health.Not_serving);
      Rpc_server.set_health_status srv ~service:"" Health.Serving;
      assert (assert_ok (ws.next ()) = Some Health.Serving);
      ws.cancel ())

let test_tls_and_mtls () =
  let tmp_dir =
    Printf.sprintf "/tmp/skir_ocaml_tls_%d_%d" (Unix.getpid ())
      (Random.int 100000)
  in
  Unix.mkdir tmp_dir 0o700;
  let run_sh cmd =
    let rc = Sys.command (cmd ^ " >/dev/null 2>&1") in
    if rc <> 0 then failwith ("Command failed: " ^ cmd)
  in
  let read_file p =
    let ic = open_in p in
    let n = in_channel_length ic in
    let s = really_input_string ic n in
    close_in ic;
    s
  in
  Fun.protect
    ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ tmp_dir)))
    (fun () ->
      (* Generate CA, Server cert (with SAN IP:127.0.0.1,DNS:localhost), and Client cert *)
      run_sh
        (Printf.sprintf
           "openssl req -x509 -newkey rsa:2048 -nodes -keyout %s/ca.key -out \
            %s/ca.crt -days 1 -subj '/CN=TestCA'"
           tmp_dir tmp_dir);
      run_sh
        (Printf.sprintf
           "openssl req -newkey rsa:2048 -nodes -keyout %s/server.key -out \
            %s/server.csr -subj '/CN=localhost'"
           tmp_dir tmp_dir);
      let ext_oc = open_out (tmp_dir ^ "/ext.cnf") in
      output_string ext_oc "subjectAltName=DNS:localhost,IP:127.0.0.1\n";
      close_out ext_oc;
      run_sh
        (Printf.sprintf
           "openssl x509 -req -in %s/server.csr -CA %s/ca.crt -CAkey %s/ca.key \
            -CAcreateserial -out %s/server.crt -days 1 -extfile %s/ext.cnf"
           tmp_dir tmp_dir tmp_dir tmp_dir tmp_dir);
      run_sh
        (Printf.sprintf
           "openssl req -newkey rsa:2048 -nodes -keyout %s/client.key -out \
            %s/client.csr -subj '/CN=TestClient'"
           tmp_dir tmp_dir);
      run_sh
        (Printf.sprintf
           "openssl x509 -req -in %s/client.csr -CA %s/ca.crt -CAkey %s/ca.key \
            -CAcreateserial -out %s/client.crt -days 1"
           tmp_dir tmp_dir tmp_dir tmp_dir);

      let ca_pem = read_file (tmp_dir ^ "/ca.crt") in
      let srv_cert = read_file (tmp_dir ^ "/server.crt") in
      let srv_key = read_file (tmp_dir ^ "/server.key") in
      let cli_cert = read_file (tmp_dir ^ "/client.crt") in
      let cli_key = read_file (tmp_dir ^ "/client.key") in

      let srv =
        Rpc_server.create
          ~tls:
            {
              cert_pem = srv_cert;
              key_pem = srv_key;
              ca_pem = Some ca_pem;
              require_client_cert = true;
            }
          ()
      in
      Rpc_server.add_method srv echo_method (fun req ctx ->
          let subj = Option.value ~default:"none" ctx.client_cert_subject in
          req ^ "|cert=" ^ subj);
      let addr = Rpc_server.listen srv in
      let client =
        Streaming_rpc_client.create
          ~tls:
            {
              ca_pem = Some ca_pem;
              cert_pem = Some cli_cert;
              key_pem = Some cli_key;
              insecure_skip_verify = false;
              server_name_override = Some "localhost";
            }
          [ addr.url ]
      in
      Fun.protect
        ~finally:(fun () ->
          Streaming_rpc_client.close client;
          Rpc_server.shutdown srv)
        (fun () ->
          let res =
            assert_ok (Streaming_rpc_client.invoke_remote client echo_method "mtls")
          in
          assert (
            String.length res > 10
            && String.sub res 0 10 = "mtls|cert="
            && String.contains res 'T')))

let test_framed_binary_and_max_nesting_depth () =
  let nested_i32 =
    Skir.list_serializer (Skir.list_serializer Skir.int32_serializer)
  in
  let deep_i32 = Skir.list_serializer nested_i32 in
  let nested_method : (int32 list list, int32 list list) Skir.Method.t =
    {
      name = "Nested";
      number = 111L;
      request_serializer = nested_i32;
      response_serializer = nested_i32;
      doc = "";
    }
  in
  let srv = Rpc_server.create ~max_nesting_depth:2 () in
  Rpc_server.add_method srv echo_method (fun req _ctx -> "echo:" ^ req);
  Rpc_server.add_method srv nested_method (fun req _ctx -> req);
  let addr = Rpc_server.listen srv in
  let client = Streaming_rpc_client.create [ addr.url ] in
  Fun.protect
    ~finally:(fun () ->
      Streaming_rpc_client.close client;
      Rpc_server.shutdown srv)
    (fun () ->
      (* 1. Incoming JSON frame accepted transparently; server replies in Skir binary *)
      let json_frame =
        assert_ok
          (Framing.encode_message_frame ~codec:Compression.identity
             ~min_compression_bytes:256 ~max_send_message_bytes:4194304
             "\"from-json\"")
      in
      let req1 =
        Printf.sprintf
          "POST /Echo:1001 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/skir\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
          (String.length json_frame) json_frame
      in
      let status1, body1 =
        http1_raw_request ~host:addr.host ~port:addr.port ~raw_req:req1
      in
      assert (status1 = 200);
      let dec1 = Framing.Decoder.create () in
      let frames1 = assert_ok (Framing.Decoder.push dec1 body1) in
      (match frames1 with
      | [ msg_f; eos_f ] ->
        assert (msg_f.flags = 0);
        assert (
          String.length msg_f.payload >= 4
          && String.sub msg_f.payload 0 4 = "skir");
        assert (
          Skir.from_bytes Skir.string_serializer msg_f.payload
          = Ok "echo:from-json");
        assert (eos_f.flags land Framing.flag_end_stream <> 0)
      | _ -> failwith "expected 1 message frame and 1 eos frame");

      (* 2. Framed max_nesting_depth: depth 2 accepted via Streaming_rpc_client *)
      assert (
        assert_ok
          (Streaming_rpc_client.invoke_remote client nested_method [ [ 1l; 2l ] ])
        = [ [ 1l; 2l ] ]);

      (* 3. Framed max_nesting_depth: depth 3 Skir binary rejected with Invalid_argument (3) *)
      let deep_bin = Skir.to_bytes deep_i32 [ [ [ 1l ] ] ] in
      let deep_frame =
        assert_ok
          (Framing.encode_message_frame ~codec:Compression.identity
             ~min_compression_bytes:256 ~max_send_message_bytes:4194304 deep_bin)
      in
      let req_bin =
        Printf.sprintf
          "POST /Nested:111 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/skir\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
          (String.length deep_frame) deep_frame
      in
      let status_bin, body_bin =
        http1_raw_request ~host:addr.host ~port:addr.port ~raw_req:req_bin
      in
      assert (status_bin = 200);
      let dec_bin = Framing.Decoder.create () in
      let frames_bin = assert_ok (Framing.Decoder.push dec_bin body_bin) in
      (match frames_bin with
      | [ eos_f ] ->
        let env = assert_ok (Framing.decode_end_stream_json eos_f.payload) in
        assert (env.code = 3)
      | _ -> failwith "expected eos error frame for deep binary");

      (* 4. HTTP/1.1 unary fallback: colon & JSON object depth limits *)
      let post_plain body =
        let raw =
          Printf.sprintf
            "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s"
            (String.length body) body
        in
        http1_raw_request ~host:addr.host ~port:addr.port ~raw_req:raw
      in
      let s_ok_c, _ = post_plain "Nested:111::[[1,2]]" in
      assert (s_ok_c = 200);
      let s_err_c, _ = post_plain "Nested:111::[[[1]]]" in
      assert (s_err_c = 400);
      let s_ok_j, _ =
        post_plain "{\"method\":\"Nested\",\"request\":[[1,2]]}"
      in
      assert (s_ok_j = 200);
      let s_err_j, _ =
        post_plain "{\"method\":\"Nested\",\"request\":[[[1]]]}"
      in
      assert (s_err_j = 400))

let () =
  test_timeout ();
  test_compression_and_zip_bomb ();
  test_framing ();
  test_hpack ();
  test_all_four_modes_compression_headers_errors_interceptors ();
  test_deadlines_cancellation_and_parent_context ();
  test_retries_dns_lb_and_wait_for_ready ();
  test_health_check_and_watch ();
  test_tls_and_mtls ();
  test_framed_binary_and_max_nesting_depth ();
  print_endline "All OCaml skir_rpc unit and E2E tests passed!"
