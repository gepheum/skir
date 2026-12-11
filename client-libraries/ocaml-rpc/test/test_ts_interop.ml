open Skir_rpc

let assert_ok = function
  | Ok v -> v
  | Error err -> failwith ("Expected Ok, got Error: " ^ Rpc_error.to_string err)

let assert_err = function
  | Error err -> err
  | Ok _ -> failwith "Expected Error, got Ok"

let echo_method : (string, string) Skir.Method.t =
  {
    name = "Echo";
    number = 2001L;
    request_serializer = Skir.string_serializer;
    response_serializer = Skir.string_serializer;
    doc = "Echo method";
  }

let count_method : (int32, int32) Skir.Response_streaming_method.t =
  {
    name = "CountStream";
    number = 2002L;
    request_serializer = Skir.int32_serializer;
    response_serializer = Skir.int32_serializer;
    doc = "Response streaming";
  }

let sum_method : (int32, int32) Skir.Request_streaming_method.t =
  {
    name = "SumStream";
    number = 2003L;
    request_serializer = Skir.int32_serializer;
    response_serializer = Skir.int32_serializer;
    doc = "Request streaming";
  }

let chat_method : (string, string) Skir.Bidi_streaming_method.t =
  {
    name = "Chat";
    number = 2004L;
    request_serializer = Skir.string_serializer;
    response_serializer = Skir.string_serializer;
    doc = "Bidi streaming";
  }

(* Direction 1: OCaml clients (Streaming_rpc_client + Simple_rpc_client) -> TypeScript RpcServer *)
let test_ocaml_client_to_ts_server () =
  let ic, oc = Unix.open_process "node ts_interop_peer.mjs server" in
  Fun.protect
    ~finally:(fun () ->
      (try close_out_noerr oc with _ -> ());
      ignore (Unix.close_process (ic, oc)))
    (fun () ->
      let ready_line = String.trim (input_line ic) in
      let prefix = "READY " in
      if
        String.length ready_line <= String.length prefix
        || String.sub ready_line 0 (String.length prefix) <> prefix
      then failwith ("Unexpected TS server output: " ^ ready_line);
      let url =
        String.sub ready_line (String.length prefix)
          (String.length ready_line - String.length prefix)
      in
      let client =
        Streaming_rpc_client.create
          ~default_headers:(Headers.of_list [ ("x-client-hdr", "from-ocaml") ])
          ~request_compression:"gzip"
          ~min_compression_bytes:32
          [ url ]
      in
      Fun.protect
        ~finally:(fun () -> Streaming_rpc_client.close client)
        (fun () ->
          (* Unary + gzip + headers + trailers *)
          let got_hdrs = ref Headers.empty in
          let got_trailers = ref Headers.empty in
          let big_msg = String.make 200 'O' in
          let resp =
            assert_ok
              (Streaming_rpc_client.invoke_remote
                 ~options:
                   {
                     Streaming_rpc_client.default_call_options with
                     on_headers = Some (fun h -> got_hdrs := h);
                     on_trailers = Some (fun t -> got_trailers := t);
                   }
                 client echo_method big_msg)
          in
          assert (resp = "ts:" ^ big_msg ^ ":from-ocaml");
          assert (Headers.get_first "x-ts-server" !got_hdrs = Some "hello");
          assert (Headers.get "x-ts-trailer" !got_trailers = Some "a, b");

          (* String error detail (TS -> OCaml) *)
          let err =
            assert_err
              (Streaming_rpc_client.invoke_remote client echo_method
                 "error_detail")
          in
          assert (err.code = Skir.Invalid_argument);
          assert (err.message = "ts bad arg");
          assert (err.detail = "ts-detail-str\n100% 🚀");

          (* Response streaming *)
          let rs =
            assert_ok
              (Streaming_rpc_client.invoke_response_stream client count_method
                 4l)
          in
          let items =
            assert_ok (Streaming_rpc_client.response_stream_to_list rs)
          in
          assert (items = [ 1l; 2l; 3l; 4l ]);
          assert (
            Headers.get_first "x-ts-count-done" (rs.trailers ()) = Some "1");

          (* Mid-stream error *)
          let rs_err =
            assert_ok
              (Streaming_rpc_client.invoke_response_stream client count_method
                 77l)
          in
          assert (assert_ok (rs_err.next ()) = Some 1l);
          assert (assert_ok (rs_err.next ()) = Some 2l);
          let merr = assert_err (rs_err.next ()) in
          assert (merr.code = Skir.Aborted);
          assert (merr.message = "ts mid-stream error");

          (* Early cancellation *)
          let rs_c =
            assert_ok
              (Streaming_rpc_client.invoke_response_stream client count_method
                 50l)
          in
          assert (assert_ok (rs_c.next ()) = Some 1l);
          rs_c.cancel ();

          (* Request streaming *)
          let sum =
            assert_ok
              (Streaming_rpc_client.invoke_request_stream client sum_method
                 (List.to_seq [ 10l; 20l; 12l ]))
          in
          assert (sum = 42l);

          (* Bidi streaming *)
          let bidi =
            assert_ok (Streaming_rpc_client.open_bidi_stream client chat_method)
          in
          assert_ok (bidi.write "alpha");
          assert (assert_ok (bidi.next ()) = Some "ts-chat:alpha");
          assert_ok (bidi.write "beta");
          assert (assert_ok (bidi.next ()) = Some "ts-chat:beta");
          bidi.end_write ();
          assert (assert_ok (bidi.next ()) = None);

          (* Health check *)
          assert (
            assert_ok (Streaming_rpc_client.check_health client)
            = Health.Serving);

          (* Simple_rpc_client -> TS RpcServer *)
          let simple =
            Simple_rpc_client.create
              ~default_headers:
                (Headers.of_list [ ("x-client-hdr", "from-ocaml-simple") ])
              url
          in
          let sr =
            assert_ok
              (Simple_rpc_client.invoke_remote simple echo_method "simple")
          in
          assert (sr = "ts:simple:from-ocaml-simple");
          let s_err =
            assert_err
              (Simple_rpc_client.invoke_remote simple echo_method
                 "error_detail")
          in
          assert (s_err.code = Skir.Invalid_argument);
          assert (s_err.detail = "ts-detail-str\n100% 🚀")))

(* Direction 2: TypeScript clients (StreamingRpcClient + WebStreamingRpcClient + SimpleRpcClient) -> OCaml Rpc_server *)
let test_ts_client_to_ocaml_server () =
  let srv =
    Rpc_server.create ~base_path:"/interop" ~response_compression:"gzip"
      ~min_compression_bytes:32 ()
  in
  Rpc_server.add_method srv echo_method (fun req ctx ->
      if req = "error_detail" then
        let err =
          Rpc_error.create Skir.Invalid_argument "ocaml bad arg"
          |> Rpc_error.with_detail "ocaml-detail-str\n100% 🚀"
        in
        raise (Rpc_error.Rpc_exn err)
      else
        let hdr =
          Option.value ~default:"none"
            (Headers.get_first "x-client-hdr" ctx.request_headers)
        in
        Headers.Builder.set ctx.response_headers "x-ocaml-server" "yes";
        Headers.Builder.append ctx.response_trailers "x-ocaml-trailer" "t1";
        Headers.Builder.append ctx.response_trailers "x-ocaml-trailer" "t2";
        "ocaml:" ^ req ^ ":" ^ hdr);

  Rpc_server.add_response_streaming_method srv count_method
    (Rpc_server.using_stream_writer (fun n writer ctx ->
         Rpc_server.flush_response_headers ctx;
         let n_int = Int32.to_int n in
         for i = 1 to n_int do
           if not (Rpc_server.is_cancelled ctx) then (
             if n_int = 77 && i = 3 then
               Rpc_error.raise_error Skir.Aborted "ocaml mid-stream error";
             writer.write (Int32.of_int i);
             if n_int = 50 then Thread.delay 0.015)
         done));

  Rpc_server.add_request_streaming_method srv sum_method (fun reader _ctx ->
      let acc = ref 0l in
      Rpc_server.stream_reader_iter (fun x -> acc := Int32.add !acc x) reader;
      !acc);

  Rpc_server.add_bidi_streaming_method srv chat_method
    (Rpc_server.using_stream_writer (fun reader writer _ctx ->
         Rpc_server.stream_reader_iter
           (fun msg -> writer.write ("ocaml-chat:" ^ msg))
           reader));

  let addr = Rpc_server.listen srv in
  Fun.protect
    ~finally:(fun () -> Rpc_server.shutdown srv)
    (fun () ->
      let cmd =
        Printf.sprintf "node ts_interop_peer.mjs client %s"
          (Filename.quote addr.url)
      in
      let ic = Unix.open_process_in cmd in
      let buf = Buffer.create 128 in
      (try
         while true do
           Buffer.add_string buf (input_line ic);
           Buffer.add_char buf '\n'
         done
       with End_of_file -> ());
      match Unix.close_process_in ic with
      | Unix.WEXITED 0 ->
        let out = String.trim (Buffer.contents buf) in
        if out <> "TS_CLIENT_INTEROP_OK" then
          failwith ("Unexpected TS client output: " ^ out)
      | _ ->
        failwith
          ("TS client interop failed with output:\n" ^ Buffer.contents buf))

let () =
  test_ocaml_client_to_ts_server ();
  test_ts_client_to_ocaml_server ();
  print_endline "All bidirectional OCaml <-> TypeScript SkirRPC interop tests passed!"
