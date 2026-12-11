(* Shared in-memory UserStore and standalone Rpc_server setup used by
   standalone_server.ml and test_rpc.ml. *)

module User_skir = Skirout_user
module Service_skir = Skirout_service
open Skir_rpc

module User_store = struct
  type t = {
    mutex : Mutex.t;
    users : (int64, User_skir.User.t) Hashtbl.t;
    events : Service_skir.UserAddedEvent.t Dynarray.t;
  }

  let create () =
    {
      mutex = Mutex.create ();
      users = Hashtbl.create 16;
      events = Dynarray.create ();
    }

  let with_lock store f =
    Mutex.lock store.mutex;
    Fun.protect ~finally:(fun () -> Mutex.unlock store.mutex) f

  let get store user_id =
    with_lock store (fun () -> Hashtbl.find_opt store.users user_id)

  let put store (user : User_skir.User.t) =
    let now = Skir.Timestamp.from_unix_seconds (Unix.gettimeofday ()) in
    let event = Service_skir.UserAddedEvent.make ~user ~added_at:now () in
    with_lock store (fun () ->
        Hashtbl.replace store.users user.user_id user;
        Dynarray.add_last store.events event)

  let snapshot_users store =
    with_lock store (fun () ->
        let list =
          Hashtbl.fold (fun _ u acc -> u :: acc) store.users []
        in
        (list, Dynarray.length store.events))

  let current_cursor store =
    with_lock store (fun () -> Dynarray.length store.events)

  let next_event store cursor =
    with_lock store (fun () ->
        if !cursor < Dynarray.length store.events then (
          let ev = Dynarray.get store.events !cursor in
          incr cursor;
          Some ev)
        else None)
end

let validate_user (user : User_skir.User.t) =
  if user.user_id <= 0L then (
    let detail_json =
      Skir.to_dense_json_code
        (Service_skir.InvalidUserDetail.serializer ())
        (Service_skir.InvalidUserDetail.make
           ~field:"user_id"
           ~reason:"must be greater than 0"
           ())
    in
    let err =
      Rpc_error.create Skir.Invalid_argument "user_id must be positive"
      |> Rpc_error.with_detail detail_json
    in
    raise (Rpc_error.Rpc_exn err))
  else if String.trim user.name = "" then (
    let detail_json =
      Skir.to_dense_json_code
        (Service_skir.InvalidUserDetail.serializer ())
        (Service_skir.InvalidUserDetail.make
           ~field:"name"
           ~reason:"must not be blank"
           ())
    in
    let err =
      Rpc_error.create Skir.Invalid_argument "name must not be empty"
      |> Rpc_error.with_detail detail_json
    in
    raise (Rpc_error.Rpc_exn err))

let create_server (store : User_store.t) : unit Rpc_server.t =
  let server =
    Rpc_server.create ~base_path:"/myapi" ~response_compression:"gzip" ()
  in

  (* 1. Unary: GetUser *)
  Rpc_server.add_method server Service_skir.get_user_method (fun req _ctx ->
      let user = User_store.get store req.user_id in
      Service_skir.GetUserResponse.make ~user ());

  (* 2. Unary: AddUser (with InvalidUserDetail JSON in Rpc_error.detail) *)
  Rpc_server.add_method server Service_skir.add_user_method (fun req _ctx ->
      validate_user req.user;
      User_store.put store req.user;
      Service_skir.AddUserResponse.default);

  (* 3. Response-streaming: WatchUsers *)
  Rpc_server.add_response_streaming_method server Service_skir.watch_users_method
    (Rpc_server.using_stream_writer
       (fun (req : Service_skir.WatchUsersRequest.t) writer ctx ->
         Rpc_server.flush_response_headers ctx;
         let cursor = ref 0 in
         if req.include_existing then (
           let existing, cur = User_store.snapshot_users store in
           cursor := cur;
           let now = Skir.Timestamp.from_unix_seconds (Unix.gettimeofday ()) in
           List.iter
             (fun u ->
               if not (Rpc_server.is_cancelled ctx) then
                 writer.write
                   (Service_skir.UserAddedEvent.make ~user:u ~added_at:now ()))
             existing)
         else cursor := User_store.current_cursor store;
         while not (Rpc_server.is_cancelled ctx) do
           match User_store.next_event store cursor with
           | Some ev -> writer.write ev
           | None -> Unix.sleepf 0.01
         done));

  (* 4. Request-streaming: BatchAddUsers *)
  Rpc_server.add_request_streaming_method server
    Service_skir.batch_add_users_method (fun reader _ctx ->
      let ids = ref [] in
      Rpc_server.stream_reader_iter
        (fun user ->
          validate_user user;
          User_store.put store user;
          ids := user.user_id :: !ids)
        reader;
      let user_ids = List.rev !ids in
      Service_skir.BatchAddUsersSummary.make
        ~added_count:(Int32.of_int (List.length user_ids))
        ~user_ids
        ());

  (* 5. Bidirectional-streaming: SupportChat *)
  Rpc_server.add_bidi_streaming_method server Service_skir.support_chat_method
    (Rpc_server.using_stream_writer (fun reader writer _ctx ->
         Rpc_server.stream_reader_iter
           (fun (msg : Service_skir.ChatMessage.t) ->
             let reply =
               Service_skir.ChatMessage.make
                 ~sender:"support-bot"
                 ~text:(Printf.sprintf "Thanks %s, we received: %s" msg.sender msg.text)
                 ()
             in
             writer.write reply)
           reader));

  Rpc_server.set_health_status server ~service:"users" Health.Serving;
  server
