(* Discovers C compiler and linker flags for OpenSSL and zlib using pkg-config
   with sensible macOS Homebrew / Linux fallbacks, writing s-expression files
   for Dune's (:include ...) stanzas. *)

let run_cmd cmd =
  try
    let ic = Unix.open_process_in cmd in
    let buf = Buffer.create 128 in
    (try
       while true do
         Buffer.add_string buf (input_line ic);
         Buffer.add_char buf ' '
       done
     with End_of_file -> ());
    match Unix.close_process_in ic with
    | Unix.WEXITED 0 -> Some (String.trim (Buffer.contents buf))
    | _ -> None
  with _ -> None

let split_words s =
  String.split_on_char ' ' s
  |> List.map String.trim
  |> List.filter (fun w -> w <> "")

let write_sexp path words =
  let oc = open_out path in
  output_string oc "(";
  List.iteri
    (fun i w ->
      if i > 0 then output_char oc ' ';
      output_string oc (Printf.sprintf "%S" w))
    words;
  output_string oc ")\n";
  close_out oc

let () =
  let cflags =
    match run_cmd "pkg-config --cflags openssl zlib 2>/dev/null" with
    | Some s when s <> "" -> split_words s
    | _ -> (
      match run_cmd "brew --prefix openssl 2>/dev/null" with
      | Some prefix when prefix <> "" -> [ "-I" ^ prefix ^ "/include" ]
      | _ -> [])
  in
  let libs =
    match run_cmd "pkg-config --libs openssl zlib 2>/dev/null" with
    | Some s when s <> "" -> split_words s
    | _ -> (
      match run_cmd "brew --prefix openssl 2>/dev/null" with
      | Some prefix when prefix <> "" ->
        [ "-L" ^ prefix ^ "/lib"; "-lssl"; "-lcrypto"; "-lz" ]
      | _ -> [ "-lssl"; "-lcrypto"; "-lz" ])
  in
  write_sexp "c_flags.sexp" cflags;
  write_sexp "c_library_flags.sexp" libs
