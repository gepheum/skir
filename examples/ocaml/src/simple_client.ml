(* Zero-dependency HTTP/1.1 unary client (`Skir.Simple_rpc_client`).
   Compatible with both the embedded `Skir.Service` (`dune exec ./start_service.exe`)
   and the standalone HTTP/2 `Rpc_server` (`dune exec ./standalone_server.exe`).
   Run with:
     dune exec ./simple_client.exe *)

module User_skir = Skirout_user
module Service_skir = Skirout_service

let assert_ok = function
  | Ok v -> v
  | Error (err : Skir.Rpc_error.t) ->
    failwith ("RPC failed: " ^ Skir.Rpc_error.to_string err)

let () =
  let client = Skir.Simple_rpc_client.create "http://127.0.0.1:8787/myapi" in

  print_endline "";
  print_endline "About to add 2 users: John Doe and Tarzan";

  let _ =
    assert_ok
      (Skir.Simple_rpc_client.invoke_remote client Service_skir.add_user_method
         (Service_skir.AddUserRequest.make
            ~user:(User_skir.User.make ~user_id:42L ~name:"John Doe" ())
            ()))
  in

  let _ =
    assert_ok
      (Skir.Simple_rpc_client.invoke_remote client Service_skir.add_user_method
         ~headers:(Skir.Headers.of_list [ ("x-foo", "hi") ])
         (Service_skir.AddUserRequest.make ~user:User_skir.tarzan_const ()))
  in

  print_endline "Done";

  let found =
    assert_ok
      (Skir.Simple_rpc_client.invoke_remote client Service_skir.get_user_method
         (Service_skir.GetUserRequest.make ~user_id:123L ()))
  in

  Printf.printf "Found user: %s\n"
    (Skir.to_readable_json_code
       (Service_skir.GetUserResponse.serializer ())
       found)
