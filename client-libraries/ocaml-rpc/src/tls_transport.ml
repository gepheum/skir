(** Unified TCP + OpenSSL TLS/mTLS transport layer with thread-safe writes and
    cleartext [h2c] prior-knowledge ["PRI "] peeking. *)

let () = try Sys.set_signal Sys.sigpipe Sys.Signal_ignore with _ -> ()

type ssl_ctx
type ssl

external tls_server_ctx_create :
  string -> string -> string option -> bool -> ssl_ctx
  = "skir_tls_server_ctx_create"

external tls_client_ctx_create :
  string option -> string option -> string option -> bool -> ssl_ctx
  = "skir_tls_client_ctx_create"

external tls_accept : ssl_ctx -> Unix.file_descr -> ssl = "skir_tls_accept"

external tls_connect : ssl_ctx -> Unix.file_descr -> string -> bool -> ssl
  = "skir_tls_connect"

external tls_alpn : ssl -> string = "skir_tls_alpn"
external tls_peer_cert_subject : ssl -> string option = "skir_tls_peer_cert_subject"
external tls_read : ssl -> bytes -> int -> int -> int = "skir_tls_read"
external tls_write : ssl -> string -> int -> int -> int = "skir_tls_write"
external tls_pending : ssl -> int = "skir_tls_pending"
external tls_shutdown : ssl -> unit = "skir_tls_shutdown"
external tcp_peek4 : Unix.file_descr -> string = "skir_tcp_peek4"

type tls_server_options = {
  cert_pem : string;
  key_pem : string;
  ca_pem : string option;
  require_client_cert : bool;
}

type tls_client_options = {
  ca_pem : string option;
  cert_pem : string option;
  key_pem : string option;
  insecure_skip_verify : bool;
  server_name_override : string option;
}

type kind =
  | Plain of Unix.file_descr
  | Tls of {
      fd : Unix.file_descr;
      ssl : ssl;
      alpn : string;
      peer_cert_subject : string option;
    }

type t = {
  kind : kind;
  write_mu : Mutex.t;
  mutable closed : bool;
  rbuf : bytes;
  mutable rpos : int;
  mutable rlen : int;
}

let create_plain (fd : Unix.file_descr) : t =
  (try Unix.setsockopt fd Unix.TCP_NODELAY true with _ -> ());
  {
    kind = Plain fd;
    write_mu = Mutex.create ();
    closed = false;
    rbuf = Bytes.create 16384;
    rpos = 0;
    rlen = 0;
  }

let create_server_ctx (opts : tls_server_options) : ssl_ctx =
  tls_server_ctx_create opts.cert_pem opts.key_pem opts.ca_pem
    opts.require_client_cert

let create_client_ctx (opts : tls_client_options) : ssl_ctx =
  tls_client_ctx_create opts.ca_pem opts.cert_pem opts.key_pem
    opts.insecure_skip_verify

let accept_tls (ctx : ssl_ctx) (fd : Unix.file_descr) : t =
  (try Unix.setsockopt fd Unix.TCP_NODELAY true with _ -> ());
  let ssl = tls_accept ctx fd in
  let alpn = tls_alpn ssl in
  let peer_cert_subject = tls_peer_cert_subject ssl in
  {
    kind = Tls { fd; ssl; alpn; peer_cert_subject };
    write_mu = Mutex.create ();
    closed = false;
    rbuf = Bytes.create 16384;
    rpos = 0;
    rlen = 0;
  }

let connect_tls (ctx : ssl_ctx) (fd : Unix.file_descr) ~(sni : string)
    ~(verify_host : bool) : t =
  (try Unix.setsockopt fd Unix.TCP_NODELAY true with _ -> ());
  let ssl = tls_connect ctx fd sni verify_host in
  let alpn = tls_alpn ssl in
  let peer_cert_subject = tls_peer_cert_subject ssl in
  {
    kind = Tls { fd; ssl; alpn; peer_cert_subject };
    write_mu = Mutex.create ();
    closed = false;
    rbuf = Bytes.create 16384;
    rpos = 0;
    rlen = 0;
  }

let alpn (tr : t) : string =
  match tr.kind with Plain _ -> "" | Tls r -> r.alpn

let peer_cert_subject (tr : t) : string option =
  match tr.kind with Plain _ -> None | Tls r -> r.peer_cert_subject

let fd_of (tr : t) : Unix.file_descr =
  match tr.kind with Plain fd -> fd | Tls r -> r.fd

let is_closed (tr : t) : bool =
  Mutex.lock tr.write_mu;
  let c = tr.closed in
  Mutex.unlock tr.write_mu;
  c

let has_buffered_data (tr : t) : bool =
  tr.rpos < tr.rlen
  || match tr.kind with Plain _ -> false | Tls r -> tls_pending r.ssl > 0

let set_recv_timeout (fd : Unix.file_descr) (timeout_s : float) : unit =
  try Unix.setsockopt_float fd Unix.SO_RCVTIMEO (max 0.0 timeout_s) with _ -> ()

let wait_readable_fd (fd : Unix.file_descr) (timeout_s : float) : bool =
  if timeout_s <= 0.0 then false
  else
    let deadline = Unix.gettimeofday () +. timeout_s in
    let rec loop () =
      let rem = deadline -. Unix.gettimeofday () in
      if rem <= 0.0 then false
      else
        try
          let r, _, _ = Unix.select [ fd ] [] [] rem in
          r <> []
        with
        | Unix.Unix_error (Unix.EINTR, _, _) -> loop ()
        | _ -> false
    in
    loop ()

let wait_readable (tr : t) ~(timeout_s : float) : bool =
  if has_buffered_data tr then true
  else if is_closed tr then false
  else wait_readable_fd (fd_of tr) timeout_s

let raw_read (tr : t) (buf : bytes) (off : int) (len : int) : int =
  match tr.kind with
  | Plain fd ->
    let rec loop () =
      try Unix.read fd buf off len
      with Unix.Unix_error (Unix.EINTR, _, _) -> loop ()
    in
    loop ()
  | Tls r -> tls_read r.ssl buf off len

let refill (tr : t) : int =
  tr.rpos <- 0;
  let n = raw_read tr tr.rbuf 0 (Bytes.length tr.rbuf) in
  tr.rlen <- n;
  n

let refill_with_deadline (tr : t) ~(deadline : float option) :
    (int, [ `Timeout ]) result =
  match deadline with
  | None -> Ok (try refill tr with _ -> 0)
  | Some dl ->
    let rem = dl -. Unix.gettimeofday () in
    if rem <= 0.0 then Error `Timeout
    else if not (wait_readable tr ~timeout_s:rem) then Error `Timeout
    else
      let fd = fd_of tr in
      set_recv_timeout fd (max 0.05 rem);
      let res =
        try Ok (refill tr) with
        | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
          Error `Timeout
        | _ -> Ok 0
      in
      set_recv_timeout fd 0.0;
      res

let read_exact_with_deadline (tr : t) (n : int) ~(deadline : float option) :
    string option =
  if n = 0 then Some ""
  else
    let out = Bytes.create n in
    let rec loop filled =
      if filled = n then Some (Bytes.unsafe_to_string out)
      else if tr.rpos < tr.rlen then (
        let avail = tr.rlen - tr.rpos in
        let take = min avail (n - filled) in
        Bytes.blit tr.rbuf tr.rpos out filled take;
        tr.rpos <- tr.rpos + take;
        loop (filled + take))
      else
        match refill_with_deadline tr ~deadline with
        | Error `Timeout -> None
        | Ok got -> if got <= 0 then None else loop filled
    in
    loop 0

let read_exact (tr : t) (n : int) : string option =
  read_exact_with_deadline tr n ~deadline:None

type read_line_result =
  | Line of string
  | Eof
  | Timeout
  | Too_large

let read_line_limited (tr : t) ~(max_bytes : int) ~(deadline : float option) :
    read_line_result =
  if max_bytes <= 0 then Too_large
  else
    let buf = Buffer.create 128 in
    let finish_line () =
      let s = Buffer.contents buf in
      let len = String.length s in
      if len > 0 && String.unsafe_get s (len - 1) = '\r' then
        Line (String.sub s 0 (len - 1))
      else Line s
    in
    let rec loop () =
      if tr.rpos < tr.rlen then (
        let rec scan i =
          if i >= tr.rlen then (
            let seg_len = tr.rlen - tr.rpos in
            if Buffer.length buf + seg_len > max_bytes then Too_large
            else (
              Buffer.add_subbytes buf tr.rbuf tr.rpos seg_len;
              tr.rpos <- tr.rlen;
              loop ()))
          else if Bytes.unsafe_get tr.rbuf i = '\n' then (
            let seg_len = i - tr.rpos in
            if Buffer.length buf + seg_len > max_bytes then Too_large
            else (
              Buffer.add_subbytes buf tr.rbuf tr.rpos seg_len;
              tr.rpos <- i + 1;
              finish_line ()))
          else scan (i + 1)
        in
        scan tr.rpos)
      else
        match refill_with_deadline tr ~deadline with
        | Error `Timeout -> Timeout
        | Ok got ->
          if got <= 0 then
            if Buffer.length buf > 0 then finish_line () else Eof
          else loop ()
    in
    loop ()

let read_line (tr : t) : string option =
  let buf = Buffer.create 128 in
  let rec loop () =
    if tr.rpos < tr.rlen then (
      let rec scan i =
        if i >= tr.rlen then (
          Buffer.add_subbytes buf tr.rbuf tr.rpos (tr.rlen - tr.rpos);
          tr.rpos <- tr.rlen;
          loop ())
        else if Bytes.unsafe_get tr.rbuf i = '\n' then (
          let end_idx =
            if i > tr.rpos && Bytes.unsafe_get tr.rbuf (i - 1) = '\r' then
              i - 1
            else i
          in
          Buffer.add_subbytes buf tr.rbuf tr.rpos (end_idx - tr.rpos);
          tr.rpos <- i + 1;
          Some (Buffer.contents buf))
        else scan (i + 1)
      in
      scan tr.rpos)
    else
      let got = refill tr in
      if got <= 0 then
        if Buffer.length buf > 0 then Some (Buffer.contents buf) else None
      else loop ()
  in
  loop ()

let read_some (tr : t) (max_len : int) : string option =
  if tr.rpos < tr.rlen then (
    let avail = tr.rlen - tr.rpos in
    let take = min avail max_len in
    let s = Bytes.sub_string tr.rbuf tr.rpos take in
    tr.rpos <- tr.rpos + take;
    Some s)
  else
    let got = refill tr in
    if got <= 0 then None
    else
      let take = min got max_len in
      let s = Bytes.sub_string tr.rbuf tr.rpos take in
      tr.rpos <- tr.rpos + take;
      Some s

let write_all (tr : t) (s : string) : unit =
  Mutex.lock tr.write_mu;
  Fun.protect
    ~finally:(fun () -> Mutex.unlock tr.write_mu)
    (fun () ->
      if tr.closed then failwith "Transport closed";
      let len = String.length s in
      if len > 0 then
        match tr.kind with
        | Plain fd ->
          let rec loop off =
            if off < len then
              let n =
                try Unix.write_substring fd s off (len - off)
                with Unix.Unix_error (Unix.EINTR, _, _) -> 0
              in
              if n < 0 then failwith "Unix.write failed" else loop (off + n)
          in
          loop 0
        | Tls r -> ignore (tls_write r.ssl s 0 len))

let close (tr : t) : unit =
  Mutex.lock tr.write_mu;
  let already = tr.closed in
  tr.closed <- true;
  Mutex.unlock tr.write_mu;
  if not already then (
    match tr.kind with
    | Plain fd ->
      (try Unix.shutdown fd Unix.SHUTDOWN_ALL with _ -> ());
      (try Unix.close fd with _ -> ())
    | Tls r ->
      (try tls_shutdown r.ssl with _ -> ());
      (try Unix.shutdown r.fd Unix.SHUTDOWN_ALL with _ -> ());
      (try Unix.close r.fd with _ -> ()))
