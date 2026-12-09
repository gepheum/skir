(** Message compression codecs ([identity], [gzip], [deflate], and custom codecs)
    with streaming decompression-bomb protection ([max_output_bytes]). *)

external zlib_compress : string -> int -> string = "skir_zlib_compress"
external zlib_decompress : string -> int -> int -> string = "skir_zlib_decompress"

type codec = {
  name : string;
  compress : string -> string;
  decompress : max_output_bytes:int -> string -> (string, Skir.Rpc_error.t) result;
}

let identity : codec =
  {
    name = "identity";
    compress = (fun s -> s);
    decompress =
      (fun ~max_output_bytes s ->
        if String.length s > max_output_bytes then
          Error
            (Skir.Rpc_error.create Skir.Resource_exhausted
               (Printf.sprintf
                  "Message size %d exceeds max_receive_message_bytes (%d)"
                  (String.length s) max_output_bytes))
        else Ok s);
  }

let make_zlib_codec ~name ~wbits : codec =
  {
    name;
    compress = (fun s -> zlib_compress s wbits);
    decompress =
      (fun ~max_output_bytes s ->
        try Ok (zlib_decompress s wbits max_output_bytes)
        with Failure msg ->
          if msg = "LIMIT_EXCEEDED" then
            Error
              (Skir.Rpc_error.create Skir.Resource_exhausted
                 (Printf.sprintf
                    "Decompressed message exceeds max_receive_message_bytes (%d)"
                    max_output_bytes))
          else
            Error
              (Skir.Rpc_error.create Skir.Data_loss
                 (Printf.sprintf "Failed to decompress %s payload: %s" name msg)));
  }

let gzip : codec = make_zlib_codec ~name:"gzip" ~wbits:(15 + 16)
let deflate : codec = make_zlib_codec ~name:"deflate" ~wbits:15

let default_min_compression_bytes = 256
let default_max_message_bytes = 4 * 1024 * 1024

module Registry = struct
  type t = (string, codec) Hashtbl.t

  let create ?(custom_codecs = []) () : t =
    let tbl = Hashtbl.create 8 in
    Hashtbl.replace tbl "identity" identity;
    Hashtbl.replace tbl "gzip" gzip;
    Hashtbl.replace tbl "deflate" deflate;
    List.iter
      (fun (c : codec) ->
        Hashtbl.replace tbl (String.lowercase_ascii (String.trim c.name)) c)
      custom_codecs;
    tbl

  let find (reg : t) (name : string) : codec option =
    Hashtbl.find_opt reg (String.lowercase_ascii (String.trim name))

  let supported_accept_encoding (reg : t) : string =
    let names =
      Hashtbl.fold
        (fun k _ acc -> if k = "identity" then acc else k :: acc)
        reg []
      |> List.sort String.compare
    in
    String.concat ", " (names @ [ "identity" ])

  let negotiate (reg : t) ~(preferred : string) ~(client_accept : string option)
      : codec =
    let pref = String.lowercase_ascii (String.trim preferred) in
    if pref = "" || pref = "identity" then identity
    else
      match find reg pref with
      | None -> identity
      | Some codec -> (
        match client_accept with
        | None -> identity
        | Some hdr ->
          let accepted =
            String.split_on_char ',' hdr
            |> List.map (fun s -> String.lowercase_ascii (String.trim s))
          in
          if List.mem pref accepted then codec else identity)
end
