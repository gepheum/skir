(** 5-byte length-prefixed [application/skir] message and End-Of-Stream (0x02)
    envelope framing. *)

let flag_compressed = 0x01
let flag_end_stream = 0x02

type frame = {
  flags : int;
  payload : string;
}

type end_stream_status = {
  code : int;
  message : string;
  raw_details : Skir.Rpc_error.raw_detail list;
  trailers : Skir.Headers.t;
}

let encode_raw_frame ~(flags : int) ~(payload : string) : string =
  let len = String.length payload in
  let out = Bytes.create (5 + len) in
  Bytes.set out 0 (Char.chr (flags land 0xFF));
  Bytes.set out 1 (Char.chr ((len lsr 24) land 0xFF));
  Bytes.set out 2 (Char.chr ((len lsr 16) land 0xFF));
  Bytes.set out 3 (Char.chr ((len lsr 8) land 0xFF));
  Bytes.set out 4 (Char.chr (len land 0xFF));
  Bytes.blit_string payload 0 out 5 len;
  Bytes.unsafe_to_string out

let encode_message_frame ~(codec : Compression.codec)
    ~(min_compression_bytes : int) ~(max_send_message_bytes : int)
    (uncompressed : string) : (string, Skir.Rpc_error.t) result =
  let ulen = String.length uncompressed in
  if ulen > max_send_message_bytes then
    Error
      (Skir.Rpc_error.create Skir.Resource_exhausted
         (Printf.sprintf
            "Outbound message size %d exceeds max_send_message_bytes (%d)" ulen
            max_send_message_bytes))
  else
    let use_comp =
      codec.name <> "identity" && ulen >= min_compression_bytes
    in
    let flags, payload =
      if use_comp then (flag_compressed, codec.compress uncompressed)
      else (0x00, uncompressed)
    in
    Ok (encode_raw_frame ~flags ~payload)

let encode_end_stream_frame ~(codec : Compression.codec)
    ~(min_compression_bytes : int) (status : end_stream_status) : string =
  let fields = [ ("code", Skir.Json.Number (Int.to_string status.code)) ] in
  let fields =
    if status.message = "" then fields
    else fields @ [ ("message", Skir.Json.String status.message) ]
  in
  let fields =
    if status.raw_details = [] then fields
    else
      fields
      @ [
          ( "details",
            Skir.Json.String
              (Skir.Rpc_error.encode_details_base64 status.raw_details) );
        ]
  in
  let fields =
    if Skir.Headers.is_empty status.trailers then fields
    else
      let mm = Skir.Headers.to_multi_map status.trailers in
      let trailers_obj =
        Skir.Json.Object
          (List.map
             (fun (k, vs) ->
               (k, Skir.Json.Array (List.map (fun v -> Skir.Json.String v) vs)))
             mm)
      in
      fields @ [ ("trailers", trailers_obj) ]
  in
  let json_str = Skir.Json.to_string ~pretty:false (Skir.Json.Object fields) in
  let use_comp =
    codec.name <> "identity" && String.length json_str >= min_compression_bytes
  in
  let flags, payload =
    if use_comp then
      (flag_end_stream lor flag_compressed, codec.compress json_str)
    else (flag_end_stream, json_str)
  in
  encode_raw_frame ~flags ~payload

let decode_end_stream_json (json_str : string) :
    (end_stream_status, Skir.Rpc_error.t) result =
  match Skir.Json.parse json_str with
  | Error msg ->
    Error
      (Skir.Rpc_error.create Skir.Data_loss
         ("Invalid End-Of-Stream JSON envelope: " ^ msg))
  | Ok (Skir.Json.Object fields) ->
    let code =
      match List.assoc_opt "code" fields with
      | Some (Skir.Json.Number s) -> (
        match int_of_string_opt s with Some n -> n | None -> 2)
      | _ -> 0
    in
    let message =
      match List.assoc_opt "message" fields with
      | Some (Skir.Json.String s) -> s
      | _ -> ""
    in
    let raw_details =
      match List.assoc_opt "details" fields with
      | Some (Skir.Json.String b64) -> Skir.Rpc_error.decode_details_base64 b64
      | _ -> []
    in
    let trailers =
      match List.assoc_opt "trailers" fields with
      | Some (Skir.Json.Object tfields) ->
        let mm =
          List.filter_map
            (fun (k, v) ->
              match v with
              | Skir.Json.Array items ->
                let strs =
                  List.filter_map
                    (function Skir.Json.String s -> Some s | _ -> None)
                    items
                in
                Some (k, strs)
              | Skir.Json.String s -> Some (k, [ s ])
              | _ -> None)
            tfields
        in
        Skir.Headers.from_multi_map mm
      | _ -> Skir.Headers.empty
    in
    Ok { code; message; raw_details; trailers }
  | Ok _ ->
    Error
      (Skir.Rpc_error.create Skir.Data_loss
         "End-Of-Stream envelope must be a JSON object")

let decode_frame_payload ~(codec : Compression.codec)
    ~(max_receive_message_bytes : int) (f : frame) :
    (string, Skir.Rpc_error.t) result =
  if f.flags land lnot 0x03 <> 0 then
    Error
      (Skir.Rpc_error.create Skir.Internal
         (Printf.sprintf "Unsupported SkirRPC frame flags: 0x%02x" f.flags))
  else if f.flags land flag_compressed <> 0 then
    codec.decompress ~max_output_bytes:max_receive_message_bytes f.payload
  else if String.length f.payload > max_receive_message_bytes then
    Error
      (Skir.Rpc_error.create Skir.Resource_exhausted
         (Printf.sprintf
            "Frame size %d exceeds max_receive_message_bytes (%d)"
            (String.length f.payload) max_receive_message_bytes))
  else Ok f.payload

module Decoder = struct
  type t = {
    max_receive_message_bytes : int;
    buf : Buffer.t;
    mutable pos : int;
  }

  let create ?(max_receive_message_bytes = Compression.default_max_message_bytes)
      () : t =
    { max_receive_message_bytes; buf = Buffer.create 1024; pos = 0 }

  let compact (d : t) =
    if d.pos > 0 then (
      let rem = Buffer.length d.buf - d.pos in
      if rem = 0 then (
        Buffer.clear d.buf;
        d.pos <- 0)
      else if d.pos >= 4096 then (
        let tail = Buffer.sub d.buf d.pos rem in
        Buffer.clear d.buf;
        Buffer.add_string d.buf tail;
        d.pos <- 0))

  let push (d : t) (chunk : string) : (frame list, Skir.Rpc_error.t) result =
    if chunk <> "" then Buffer.add_string d.buf chunk;
    let rec loop acc =
      let avail = Buffer.length d.buf - d.pos in
      if avail < 5 then (
        compact d;
        Ok (List.rev acc))
      else
        let flags = Char.code (Buffer.nth d.buf d.pos) in
        if flags land lnot 0x03 <> 0 then
          Error
            (Skir.Rpc_error.create Skir.Internal
               (Printf.sprintf "Unsupported SkirRPC frame flags: 0x%02x" flags))
        else
          let b1 = Char.code (Buffer.nth d.buf (d.pos + 1)) in
          let b2 = Char.code (Buffer.nth d.buf (d.pos + 2)) in
          let b3 = Char.code (Buffer.nth d.buf (d.pos + 3)) in
          let b4 = Char.code (Buffer.nth d.buf (d.pos + 4)) in
          let len = (b1 lsl 24) lor (b2 lsl 16) lor (b3 lsl 8) lor b4 in
          if len < 0 || len > d.max_receive_message_bytes then
            Error
              (Skir.Rpc_error.create Skir.Resource_exhausted
                 (Printf.sprintf
                    "Inbound frame size %d exceeds max_receive_message_bytes (%d)"
                    len d.max_receive_message_bytes))
          else if avail < 5 + len then (
            compact d;
            Ok (List.rev acc))
          else
            let payload = Buffer.sub d.buf (d.pos + 5) len in
            d.pos <- d.pos + 5 + len;
            loop ({ flags; payload } :: acc)
    in
    loop []

  let has_leftover (d : t) : bool = Buffer.length d.buf - d.pos > 0

  let finish (d : t) : (unit, Skir.Rpc_error.t) result =
    if has_leftover d then
      Error
        (Skir.Rpc_error.create Skir.Data_loss
           (Printf.sprintf "Truncated SkirRPC frame at EOF (%d trailing bytes)"
              (Buffer.length d.buf - d.pos)))
    else Ok ()
end
