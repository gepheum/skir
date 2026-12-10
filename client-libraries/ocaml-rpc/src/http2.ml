(** Pure OCaml RFC 9113 HTTP/2 framing layer (DATA, HEADERS, PRIORITY,
    RST_STREAM, SETTINGS, PING, GOAWAY, WINDOW_UPDATE, CONTINUATION). *)

let client_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

(* Frame types *)
let ft_data = 0x0
let ft_headers = 0x1
let ft_priority = 0x2
let ft_rst_stream = 0x3
let ft_settings = 0x4
let ft_push_promise = 0x5
let ft_ping = 0x6
let ft_goaway = 0x7
let ft_window_update = 0x8
let ft_continuation = 0x9

(* Frame flags *)
let flag_end_stream = 0x01
let flag_ack = 0x01
let flag_end_headers = 0x04
let flag_padded = 0x08
let flag_priority = 0x20

(* Settings IDs *)
let setting_header_table_size = 0x1
let setting_enable_push = 0x2
let setting_max_concurrent_streams = 0x3
let setting_initial_window_size = 0x4
let setting_max_frame_size = 0x5

(* Error codes *)
let err_no_error = 0x0
let err_protocol_error = 0x1
let err_internal_error = 0x2
let err_flow_control_error = 0x3
let err_stream_closed = 0x5
let err_frame_size_error = 0x6
let err_refused_stream = 0x7
let err_cancel = 0x8
let err_enhance_your_calm = 0xb

let default_max_frame_size = 16384
let initial_conn_window = 65535
let target_window_size = 4 * 1024 * 1024

type raw_frame = {
  ftype : int;
  flags : int;
  stream_id : int;
  payload : string;
}

let encode_frame ~(ftype : int) ~(flags : int) ~(stream_id : int)
    ~(payload : string) : string =
  let len = String.length payload in
  let out = Bytes.create (9 + len) in
  Bytes.set out 0 (Char.chr ((len lsr 16) land 0xFF));
  Bytes.set out 1 (Char.chr ((len lsr 8) land 0xFF));
  Bytes.set out 2 (Char.chr (len land 0xFF));
  Bytes.set out 3 (Char.chr (ftype land 0xFF));
  Bytes.set out 4 (Char.chr (flags land 0xFF));
  let sid = stream_id land 0x7FFFFFFF in
  Bytes.set out 5 (Char.chr ((sid lsr 24) land 0xFF));
  Bytes.set out 6 (Char.chr ((sid lsr 16) land 0xFF));
  Bytes.set out 7 (Char.chr ((sid lsr 8) land 0xFF));
  Bytes.set out 8 (Char.chr (sid land 0xFF));
  if len > 0 then Bytes.blit_string payload 0 out 9 len;
  Bytes.unsafe_to_string out

let read_frame_with_deadline (tr : Tls_transport.t) ~(deadline : float option) :
    raw_frame option =
  match Tls_transport.read_exact_with_deadline tr 9 ~deadline with
  | None -> None
  | Some hdr ->
    let b0 = Char.code (String.unsafe_get hdr 0) in
    let b1 = Char.code (String.unsafe_get hdr 1) in
    let b2 = Char.code (String.unsafe_get hdr 2) in
    let len = (b0 lsl 16) lor (b1 lsl 8) lor b2 in
    let ftype = Char.code (String.unsafe_get hdr 3) in
    let flags = Char.code (String.unsafe_get hdr 4) in
    let s0 = Char.code (String.unsafe_get hdr 5) land 0x7F in
    let s1 = Char.code (String.unsafe_get hdr 6) in
    let s2 = Char.code (String.unsafe_get hdr 7) in
    let s3 = Char.code (String.unsafe_get hdr 8) in
    let stream_id = (s0 lsl 24) lor (s1 lsl 16) lor (s2 lsl 8) lor s3 in
    if len = 0 then Some { ftype; flags; stream_id; payload = "" }
    else
      match Tls_transport.read_exact_with_deadline tr len ~deadline with
      | None -> None
      | Some payload -> Some { ftype; flags; stream_id; payload }

let read_frame (tr : Tls_transport.t) : raw_frame option =
  read_frame_with_deadline tr ~deadline:None

let encode_u32_be n =
  let b = Bytes.create 4 in
  Bytes.set b 0 (Char.chr ((n lsr 24) land 0xFF));
  Bytes.set b 1 (Char.chr ((n lsr 16) land 0xFF));
  Bytes.set b 2 (Char.chr ((n lsr 8) land 0xFF));
  Bytes.set b 3 (Char.chr (n land 0xFF));
  Bytes.unsafe_to_string b

let decode_u32_be s off =
  ((Char.code (String.unsafe_get s off)) lsl 24)
  lor ((Char.code (String.unsafe_get s (off + 1))) lsl 16)
  lor ((Char.code (String.unsafe_get s (off + 2))) lsl 8)
  lor (Char.code (String.unsafe_get s (off + 3)))

let encode_settings (pairs : (int * int) list) : string =
  let buf = Buffer.create (List.length pairs * 6) in
  List.iter
    (fun (id, v) ->
      Buffer.add_char buf (Char.chr ((id lsr 8) land 0xFF));
      Buffer.add_char buf (Char.chr (id land 0xFF));
      Buffer.add_string buf (encode_u32_be v))
    pairs;
  encode_frame ~ftype:ft_settings ~flags:0 ~stream_id:0
    ~payload:(Buffer.contents buf)

let encode_settings_ack () : string =
  encode_frame ~ftype:ft_settings ~flags:flag_ack ~stream_id:0 ~payload:""

let encode_window_update ~(stream_id : int) ~(increment : int) : string =
  let inc = increment land 0x7FFFFFFF in
  encode_frame ~ftype:ft_window_update ~flags:0 ~stream_id
    ~payload:(encode_u32_be inc)

let encode_ping ~(ack : bool) (opaque8 : string) : string =
  let payload =
    if String.length opaque8 = 8 then opaque8
    else
      let b = Bytes.make 8 '\x00' in
      let n = min 8 (String.length opaque8) in
      Bytes.blit_string opaque8 0 b 0 n;
      Bytes.unsafe_to_string b
  in
  encode_frame ~ftype:ft_ping
    ~flags:(if ack then flag_ack else 0)
    ~stream_id:0 ~payload

let encode_rst_stream ~(stream_id : int) ~(error_code : int) : string =
  encode_frame ~ftype:ft_rst_stream ~flags:0 ~stream_id
    ~payload:(encode_u32_be error_code)

let encode_goaway ~(last_stream_id : int) ~(error_code : int)
    ?(debug = "") () : string =
  let buf = Buffer.create (8 + String.length debug) in
  Buffer.add_string buf (encode_u32_be (last_stream_id land 0x7FFFFFFF));
  Buffer.add_string buf (encode_u32_be error_code);
  Buffer.add_string buf debug;
  encode_frame ~ftype:ft_goaway ~flags:0 ~stream_id:0
    ~payload:(Buffer.contents buf)

let parse_settings (payload : string) : (int * int) list =
  let len = String.length payload in
  let rec loop off acc =
    if off + 6 > len then List.rev acc
    else
      let id =
        ((Char.code (String.unsafe_get payload off)) lsl 8)
        lor (Char.code (String.unsafe_get payload (off + 1)))
      in
      let v = decode_u32_be payload (off + 2) in
      loop (off + 6) ((id, v) :: acc)
  in
  loop 0 []

let strip_data_padding (f : raw_frame) : (string, string) result =
  if f.flags land flag_padded = 0 then Ok f.payload
  else
    let len = String.length f.payload in
    if len < 1 then Error "Padded DATA frame too short"
    else
      let pad_len = Char.code (String.unsafe_get f.payload 0) in
      if 1 + pad_len > len then Error "Invalid DATA padding length"
      else Ok (String.sub f.payload 1 (len - 1 - pad_len))

let strip_headers_framing (f : raw_frame) : (string, string) result =
  let len = String.length f.payload in
  let off = ref 0 in
  let pad_len = ref 0 in
  let err = ref None in
  if f.flags land flag_padded <> 0 then (
    if len < 1 then err := Some "Padded HEADERS frame too short"
    else (
      pad_len := Char.code (String.unsafe_get f.payload 0);
      incr off));
  if !err = None && f.flags land flag_priority <> 0 then (
    if !off + 5 > len then err := Some "HEADERS PRIORITY too short"
    else off := !off + 5);
  match !err with
  | Some e -> Error e
  | None ->
    let data_len = len - !off - !pad_len in
    if data_len < 0 then Error "HEADERS padding exceeds payload"
    else Ok (String.sub f.payload !off data_len)

(** Thread-safe HTTP/2 frame writer wrapping a {!Tls_transport.t} and an
    {!Hpack.encoder}. *)
type writer = {
  tr : Tls_transport.t;
  enc : Hpack.encoder;
  mu : Mutex.t;
  mutable peer_max_frame_size : int;
}

let create_writer (tr : Tls_transport.t) : writer =
  {
    tr;
    enc = Hpack.create_encoder ();
    mu = Mutex.create ();
    peer_max_frame_size = default_max_frame_size;
  }

let send_raw (w : writer) (bytes : string) : unit =
  Mutex.lock w.mu;
  Fun.protect ~finally:(fun () -> Mutex.unlock w.mu) (fun () ->
      Tls_transport.write_all w.tr bytes)

let send_headers (w : writer) ~(stream_id : int) ~(end_stream : bool)
    (headers : (string * string) list) : unit =
  Mutex.lock w.mu;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock w.mu)
    (fun () ->
      let block = Hpack.encode w.enc headers in
      let max_fs = max 1024 w.peer_max_frame_size in
      let total = String.length block in
      if total <= max_fs then
        let flags =
          flag_end_headers lor (if end_stream then flag_end_stream else 0)
        in
        Tls_transport.write_all w.tr
          (encode_frame ~ftype:ft_headers ~flags ~stream_id ~payload:block)
      else
        let rec loop off first =
          let rem = total - off in
          let chunk_len = min max_fs rem in
          let is_last = off + chunk_len >= total in
          let chunk = String.sub block off chunk_len in
          let ftype = if first then ft_headers else ft_continuation in
          let flags =
            (if first && end_stream then flag_end_stream else 0)
            lor (if is_last then flag_end_headers else 0)
          in
          Tls_transport.write_all w.tr
            (encode_frame ~ftype ~flags ~stream_id ~payload:chunk);
          if not is_last then loop (off + chunk_len) false
        in
        loop 0 true)

let send_data (w : writer) ~(stream_id : int) ~(end_stream : bool)
    (data : string) : unit =
  Mutex.lock w.mu;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock w.mu)
    (fun () ->
      let max_fs = max 1024 w.peer_max_frame_size in
      let total = String.length data in
      if total = 0 then (
        if end_stream then
          Tls_transport.write_all w.tr
            (encode_frame ~ftype:ft_data ~flags:flag_end_stream ~stream_id
               ~payload:""))
      else
        let rec loop off =
          let rem = total - off in
          let chunk_len = min max_fs rem in
          let is_last = off + chunk_len >= total in
          let chunk = String.sub data off chunk_len in
          let flags = if is_last && end_stream then flag_end_stream else 0 in
          Tls_transport.write_all w.tr
            (encode_frame ~ftype:ft_data ~flags ~stream_id ~payload:chunk);
          if not is_last then loop (off + chunk_len)
        in
        loop 0)

let send_initial_settings (w : writer) ?(max_concurrent_streams = 256) () : unit =
  let sframe =
    encode_settings
      [
        (setting_enable_push, 0);
        (setting_max_concurrent_streams, max_concurrent_streams);
        (setting_initial_window_size, target_window_size);
        (setting_max_frame_size, default_max_frame_size);
      ]
  in
  let wframe =
    encode_window_update ~stream_id:0
      ~increment:(target_window_size - initial_conn_window)
  in
  send_raw w (sframe ^ wframe)

let read_header_block_with_deadline (tr : Tls_transport.t) (first : raw_frame)
    ~(deadline : float option) : (string, string) result =
  match strip_headers_framing first with
  | Error e -> Error e
  | Ok chunk ->
    if first.flags land flag_end_headers <> 0 then Ok chunk
    else
      let buf = Buffer.create (String.length chunk * 2) in
      Buffer.add_string buf chunk;
      let rec loop () =
        match read_frame_with_deadline tr ~deadline with
        | None -> Error "EOF while reading CONTINUATION frame"
        | Some f ->
          if f.ftype <> ft_continuation || f.stream_id <> first.stream_id then
            Error "Expected CONTINUATION frame"
          else (
            Buffer.add_string buf f.payload;
            if f.flags land flag_end_headers <> 0 then Ok (Buffer.contents buf)
            else loop ())
      in
      loop ()

let read_header_block (tr : Tls_transport.t) (first : raw_frame) :
    (string, string) result =
  read_header_block_with_deadline tr first ~deadline:None
