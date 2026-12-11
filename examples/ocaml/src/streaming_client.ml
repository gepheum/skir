(* Full-featured HTTP/2 SkirRPC client (`Skir_rpc.Streaming_rpc_client`).
   Demonstrates unary RPCs, typed error details, request-streaming,
   response-streaming, bidirectional streaming, and health checking.
   Run with:
     1) Terminal 1: dune exec ./standalone_server.exe
     2) Terminal 2: dune exec ./streaming_client.exe *)

module User_skir = Skirout_user
module Service_skir = Skirout_service
open Skir_rpc

let assert_ok = function
  | Ok v -> v
  | Error err -> failwith ("RPC failed: " ^ Rpc_error.to_string err)

let () =
  let client =
    Streaming_rpc_client.create
      ~request_compression:"gzip"
      [ "http://127.0.0.1:8787/myapi" ]
  in
  Fun.protect ~finally:(fun () -> Streaming_rpc_client.close client) (fun () ->
      (* 1. Health check *)
      print_endline "=== 1. Health check ===";
      let status =
        assert_ok (Streaming_rpc_client.check_health ~service:"users" client)
      in
      Printf.printf "Health(users): %s\n"
        (Health.serving_status_to_string status);

      (* 2. Unary AddUser + GetUser *)
      print_endline "\n=== 2. Unary AddUser & GetUser ===";
      ignore
        (assert_ok
           (Streaming_rpc_client.invoke_remote client
              Service_skir.add_user_method
              (Service_skir.AddUserRequest.make ~user:User_skir.tarzan_const ())));
      let fetched =
        assert_ok
          (Streaming_rpc_client.invoke_remote client
             Service_skir.get_user_method
             (Service_skir.GetUserRequest.make ~user_id:123L ()))
      in
      (match fetched.user with
      | Some u -> Printf.printf "Fetched user: %s (id=%Ld)\n" u.name u.user_id
      | None -> print_endline "User not found");

      (* 3. Error detail (InvalidUserDetail JSON in Rpc_error.detail) *)
      print_endline "\n=== 3. Error detail ===";
      (match
         Streaming_rpc_client.invoke_remote client Service_skir.add_user_method
           (Service_skir.AddUserRequest.make
              ~user:(User_skir.User.make ~user_id:0L ~name:"Invalid" ())
              ())
       with
      | Ok _ -> failwith "Expected Invalid_argument error"
      | Error err ->
        Printf.printf "Caught Rpc_error: %s\n" (Rpc_error.to_string err);
        if err.detail <> "" then (
          match
            Skir.from_json_code
              (Service_skir.InvalidUserDetail.serializer ())
              err.detail
          with
          | Ok d ->
            Printf.printf "  InvalidUserDetail: field=%s, reason=%s\n" d.field
              d.reason
          | Error _ -> ()));

      (* 4. Request-streaming BatchAddUsers *)
      print_endline "\n=== 4. Request-streaming BatchAddUsers ===";
      let batch_call =
        assert_ok
          (Streaming_rpc_client.open_client_stream client
             Service_skir.batch_add_users_method)
      in
      ignore
        (assert_ok
           (batch_call.write
              (User_skir.User.make ~user_id:1001L ~name:"Ada Lovelace"
                 ~quote:"Imagination is the Discovering Faculty."
                 ~subscription_status:User_skir.SubscriptionStatus.Premium ())));
      ignore
        (assert_ok
           (batch_call.write
              (User_skir.User.make ~user_id:1002L ~name:"Grace Hopper"
                 ~quote:"It is easier to ask forgiveness than permission."
                 ~subscription_status:User_skir.SubscriptionStatus.Free ())));
      batch_call.end_write ();
      let summary = assert_ok (batch_call.response ()) in
      Printf.printf "Batch added %ld users: [%s]\n" summary.added_count
        (String.concat ", " (List.map Int64.to_string summary.user_ids));

      (* 5. Response-streaming WatchUsers *)
      print_endline "\n=== 5. Response-streaming WatchUsers ===";
      let watch_stream =
        assert_ok
          (Streaming_rpc_client.invoke_response_stream client
             Service_skir.watch_users_method
             (Service_skir.WatchUsersRequest.make ~include_existing:true ()))
      in
      let rec read_n n =
        if n <= 0 then ()
        else
          match watch_stream.next () with
          | Ok (Some ev) ->
            Printf.printf "  Watched user: %s (id=%Ld)\n" ev.user.name
              ev.user.user_id;
            read_n (n - 1)
          | Error err ->
            failwith ("WatchUsers failed: " ^ Rpc_error.to_string err)
          | Ok None -> ()
      in
      read_n 3;
      watch_stream.cancel ();

      (* 6. Bidirectional-streaming SupportChat *)
      print_endline "\n=== 6. Bidirectional-streaming SupportChat ===";
      let chat =
        assert_ok
          (Streaming_rpc_client.open_bidi_stream client
             Service_skir.support_chat_method)
      in
      ignore
        (assert_ok
           (chat.write
              (Service_skir.ChatMessage.make ~sender:"Alice"
                 ~text:"Hello support!" ())));
      ignore
        (assert_ok
           (chat.write
              (Service_skir.ChatMessage.make ~sender:"Alice"
                 ~text:"How do I upgrade my plan?" ())));
      chat.end_write ();
      let rec read_chat () =
        match chat.next () with
        | Ok (Some reply) ->
          Printf.printf "  [%s]: %s\n" reply.sender reply.text;
          read_chat ()
        | Error err ->
          failwith ("SupportChat failed: " ^ Rpc_error.to_string err)
        | Ok None -> ()
      in
      read_chat ();
      chat.cancel ())
