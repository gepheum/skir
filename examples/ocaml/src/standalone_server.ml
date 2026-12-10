(* Starts a standalone HTTP/2 + HTTP/1.1 SkirRPC server (`Skir_rpc.Rpc_server`).
   Run with:
     dune exec ./standalone_server.exe
   While running:
     - Interactive Skir Studio UI: http://127.0.0.1:8787/myapi?studio
     - Health check endpoint:      http://127.0.0.1:8787/myapi/healthz?service=users
   In another terminal, run either:
     dune exec ./streaming_client.exe
     dune exec ./simple_client.exe *)

open Skir_rpc

let () =
  let store = User_rpc_server.User_store.create () in
  let server = User_rpc_server.create_server store in
  let addr = Rpc_server.listen ~host:"127.0.0.1" ~port:8787 server in
  Printf.printf "Standalone SkirRPC server listening on %s\n" addr.url;
  Printf.printf "  Skir Studio:  %s?studio\n" addr.url;
  Printf.printf "  Health check: %s/healthz?service=users\n%!" addr.url;
  while true do
    Unix.sleep 60
  done
