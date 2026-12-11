(* Automated end-to-end tests covering embedded Skir.Service, standalone
   Skir_rpc.Rpc_server, Skir.Simple_rpc_client, and Skir_rpc.Streaming_rpc_client. *)

module User_skir = Skirout_user
module Service_skir = Skirout_service
open Skir_rpc

let assert_ok label = function
  | Ok v -> v
  | Error err ->
    failwith (Printf.sprintf "%s failed: %s" label (Rpc_error.to_string err))

let test_embedded_service () =
  let store = User_rpc_server.User_store.create () in
  let svc : unit Skir.Service.t = Skir.Service.create () in
  Skir.Service.add_method svc Service_skir.add_user_method (fun req () ->
      User_rpc_server.User_store.put store req.user;
      Service_skir.AddUserResponse.default);
  Skir.Service.add_method svc Service_skir.get_user_method (fun req () ->
      let user = User_rpc_server.User_store.get store req.user_id in
      Service_skir.GetUserResponse.make ~user ());

  let add_json =
    Skir.to_dense_json_code
      (Service_skir.AddUserRequest.serializer ())
      (Service_skir.AddUserRequest.make ~user:User_skir.tarzan_const ())
  in
  let add_resp =
    Skir.Service.handle_request svc ("AddUser:23456::" ^ add_json) ()
  in
  assert (add_resp.status_code = 200);

  let get_json =
    Skir.to_dense_json_code
      (Service_skir.GetUserRequest.serializer ())
      (Service_skir.GetUserRequest.make ~user_id:123L ())
  in
  let get_resp =
    Skir.Service.handle_request svc ("GetUser:12345::" ^ get_json) ()
  in
  assert (get_resp.status_code = 200);

  let decoded =
    match
      Skir.from_json_code
        (Service_skir.GetUserResponse.serializer ())
        get_resp.data
    with
    | Ok v -> v
    | Error msg -> failwith ("Decode GetUserResponse failed: " ^ msg)
  in
  match decoded.user with
  | Some u -> assert (u.name = "Tarzan")
  | None -> failwith "Expected Tarzan from embedded Skir.Service"

let test_rpc_server_end_to_end () =
  let store = User_rpc_server.User_store.create () in
  let server = User_rpc_server.create_server store in
  let addr = Rpc_server.listen ~host:"127.0.0.1" ~port:0 server in
  Fun.protect
    ~finally:(fun () -> Rpc_server.shutdown ~grace_period_ms:2000 server)
    (fun () ->
      (* 1. Simple_rpc_client (HTTP/1.1) against standalone Rpc_server *)
      let simple = Skir.Simple_rpc_client.create addr.url in
      ignore
        (assert_ok "Simple AddUser"
           (Skir.Simple_rpc_client.invoke_remote simple
              Service_skir.add_user_method
              (Service_skir.AddUserRequest.make ~user:User_skir.tarzan_const ())));
      let simple_get =
        assert_ok "Simple GetUser"
          (Skir.Simple_rpc_client.invoke_remote simple
             Service_skir.get_user_method
             (Service_skir.GetUserRequest.make ~user_id:123L ()))
      in
      (match simple_get.user with
      | Some u -> assert (u.name = "Tarzan")
      | None -> failwith "Expected Tarzan from Simple_rpc_client");

      (* 2. Streaming_rpc_client (HTTP/2) *)
      let client =
        Streaming_rpc_client.create ~request_compression:"gzip" [ addr.url ]
      in
      Fun.protect
        ~finally:(fun () -> Streaming_rpc_client.close client)
        (fun () ->
          (* Health check *)
          let status =
            assert_ok "CheckHealth"
              (Streaming_rpc_client.check_health ~service:"users" client)
          in
          assert (status = Health.Serving);

          (* Structured error detail (InvalidUserDetail JSON in Rpc_error.detail) *)
          (match
             Streaming_rpc_client.invoke_remote client
               Service_skir.add_user_method
               (Service_skir.AddUserRequest.make
                  ~user:(User_skir.User.make ~user_id:0L ~name:"Bad" ())
                  ())
           with
          | Ok _ -> failwith "Expected Invalid_argument error"
          | Error err ->
            assert (err.code = Skir.Invalid_argument);
            (match
               Skir.from_json_code
                 (Service_skir.InvalidUserDetail.serializer ())
                 err.detail
             with
            | Ok detail -> assert (detail.field = "user_id")
            | Error msg -> failwith ("Expected InvalidUserDetail: " ^ msg)));

          (* Request-streaming BatchAddUsers *)
          let batch_call =
            assert_ok "open_client_stream"
              (Streaming_rpc_client.open_client_stream client
                 Service_skir.batch_add_users_method)
          in
          ignore
            (assert_ok "batch write 1"
               (batch_call.write
                  (User_skir.User.make ~user_id:1001L ~name:"Ada" ())));
          ignore
            (assert_ok "batch write 2"
               (batch_call.write
                  (User_skir.User.make ~user_id:1002L ~name:"Grace" ())));
          batch_call.end_write ();
          let summary = assert_ok "batch response" (batch_call.response ()) in
          assert (summary.added_count = 2l);
          assert (summary.user_ids = [ 1001L; 1002L ]);

          (* Response-streaming WatchUsers (existing + live event) *)
          let watch_stream =
            assert_ok "invoke_response_stream"
              (Streaming_rpc_client.invoke_response_stream client
                 Service_skir.watch_users_method
                 (Service_skir.WatchUsersRequest.make ~include_existing:true ()))
          in
          ignore
            (assert_ok "live AddUser"
               (Streaming_rpc_client.invoke_remote client
                  Service_skir.add_user_method
                  (Service_skir.AddUserRequest.make
                     ~user:(User_skir.User.make ~user_id:1003L ~name:"Alan" ())
                     ())));
          let seen = Hashtbl.create 8 in
          for _ = 1 to 4 do
            match watch_stream.next () with
            | Ok (Some ev) -> Hashtbl.replace seen ev.user.user_id true
            | Error err ->
              failwith ("WatchUsers error: " ^ Rpc_error.to_string err)
            | Ok None -> failwith "WatchUsers ended prematurely"
          done;
          watch_stream.cancel ();
          assert (Hashtbl.mem seen 123L);
          assert (Hashtbl.mem seen 1001L);
          assert (Hashtbl.mem seen 1002L);
          assert (Hashtbl.mem seen 1003L);

          (* Bidirectional-streaming SupportChat *)
          let chat =
            assert_ok "open_bidi_stream"
              (Streaming_rpc_client.open_bidi_stream client
                 Service_skir.support_chat_method)
          in
          ignore
            (assert_ok "chat write 1"
               (chat.write
                  (Service_skir.ChatMessage.make ~sender:"Alice" ~text:"hi" ())));
          ignore
            (assert_ok "chat write 2"
               (chat.write
                  (Service_skir.ChatMessage.make ~sender:"Alice" ~text:"bye" ())));
          chat.end_write ();
          let replies = ref [] in
          let rec drain () =
            match chat.next () with
            | Ok (Some msg) ->
              replies := msg :: !replies;
              drain ()
            | Error err ->
              failwith ("SupportChat error: " ^ Rpc_error.to_string err)
            | Ok None -> ()
          in
          drain ();
          chat.cancel ();
          let replies = List.rev !replies in
          assert (List.length replies = 2);
          assert ((List.nth replies 0).sender = "support-bot")))

let () =
  test_embedded_service ();
  test_rpc_server_end_to_end ();
  print_endline "All OCaml SkirRPC tests passed!"
