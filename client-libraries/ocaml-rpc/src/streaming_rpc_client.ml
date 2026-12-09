(** Multiplexed HTTP/2 ([h2] TLS/mTLS & cleartext [h2c]) SkirRPC client
    supporting all 4 RPC modes, connection pooling, [dns:///] load balancing,
    [wait_for_ready], [PING] keepalives, unary retries, per-message compression,
    interceptors, deadlines, and cascading [parent_context] cancellation. *)

type load_balancing_policy =
  | Round_robin
  | Pick_first

type retry_policy = {
  max_attempts : int;
  initial_backoff_ms : int;
  max_backoff_ms : int;
  backoff_multiplier : float;
  jitter : float;
  retryable_codes : Skir.rpc_error_code list;
}

let default_retry_policy : retry_policy =
  {
    max_attempts = 3;
    initial_backoff_ms = 100;
    max_backoff_ms = 5000;
    backoff_multiplier = 2.0;
    jitter = 0.2;
    retryable_codes = [ Skir.Unavailable ];
  }

(** Type-erased parent server call context for cascading deadlines and
    cooperative cancellation into downstream client calls. *)
type parent_context = {
  parent_deadline_epoch_ms : int64 option;
  parent_is_cancelled : unit -> bool;
  parent_on_cancel : (unit -> unit) -> unit;
}

let parent_context_of (ctx : 'auth Rpc_server.server_call_context) :
    parent_context =
  {
    parent_deadline_epoch_ms = ctx.deadline_epoch_ms;
    parent_is_cancelled = (fun () -> Rpc_server.is_cancelled ctx);
    parent_on_cancel = (fun cb -> Rpc_server.on_cancel ctx cb);
  }

type call_options = {
  headers : Skir.Headers.t;
  timeout_ms : int option;
  deadline_epoch_ms : int64 option;
  request_compression : string option;
  wait_for_ready : bool;
  retry_policy : retry_policy option;
  parent_context : parent_context option;
  on_headers : (Skir.Headers.t -> unit) option;
  on_trailers : (Skir.Headers.t -> unit) option;
}

let default_call_options : call_options =
  {
    headers = Skir.Headers.empty;
    timeout_ms = None;
    deadline_epoch_ms = None;
    request_compression = None;
    wait_for_ready = false;
    retry_policy = None;
    parent_context = None;
    on_headers = None;
    on_trailers = None;
  }

type client_intercept_call = {
  method_ : Skir.Any_method.t;
  mutable headers : Skir.Headers.t;
  deadline_epoch_ms : int64 option;
}

let with_header (call : client_intercept_call) (k : string) (v : string) : unit =
  call.headers <- Skir.Headers.set k v call.headers

let with_headers (call : client_intercept_call) (h : Skir.Headers.t) : unit =
  call.headers <- Skir.Headers.overridden_with call.headers h

type client_interceptor = client_intercept_call -> (unit -> unit) -> unit

type 'resp response_stream = {
  next : unit -> ('resp option, Skir.Rpc_error.t) result;
  cancel : unit -> unit;
  headers : unit -> Skir.Headers.t;
  trailers : unit -> Skir.Headers.t;
}

let response_stream_to_list (st : 'resp response_stream) :
    ('resp list, Skir.Rpc_error.t) result =
  let rec loop acc =
    match st.next () with
    | Error err -> Error err
    | Ok None -> Ok (List.rev acc)
    | Ok (Some x) -> loop (x :: acc)
  in
  loop []

type ('req, 'resp) client_writable_call = {
  write : 'req -> (unit, Skir.Rpc_error.t) result;
  end_write : unit -> unit;
  response : unit -> ('resp, Skir.Rpc_error.t) result;
  headers : unit -> Skir.Headers.t;
  trailers : unit -> Skir.Headers.t;
  cancel : unit -> unit;
}

type ('req, 'resp) bidi_duplex_call = {
  write : 'req -> (unit, Skir.Rpc_error.t) result;
  end_write : unit -> unit;
  next : unit -> ('resp option, Skir.Rpc_error.t) result;
  headers : unit -> Skir.Headers.t;
  trailers : unit -> Skir.Headers.t;
  cancel : unit -> unit;
}

(* ============================================================================
   Endpoint Parsing & DNS Target Representation
   ============================================================================ *)

type endpoint = {
  scheme : string; (* "http" or "https" *)
  host : string; (* IP or hostname to connect to *)
  sni_host : string; (* Original hostname for :authority and TLS SNI *)
  port : int;
  base_path : string;
}

type dns_target = {
  dns_scheme : string;
  dns_host : string;
  dns_port : int;
  dns_base_path : string;
}

let normalize_base_path p =
  let p = String.trim p in
  if p = "" || p = "/" then ""
  else
    let p = if p.[0] = '/' then p else "/" ^ p in
    if p.[String.length p - 1] = '/' then String.sub p 0 (String.length p - 1)
    else p

let parse_host_port (hp : string) ~(default_port : int) : string * int =
  if String.length hp > 0 && hp.[0] = '[' then
    match String.index_opt hp ']' with
    | None -> invalid_arg ("Invalid IPv6 host: " ^ hp)
    | Some idx ->
      let h = String.sub hp 1 (idx - 1) in
      let after = String.sub hp (idx + 1) (String.length hp - idx - 1) in
      if after = "" then (h, default_port)
      else if after.[0] = ':' then
        (h, int_of_string (String.sub after 1 (String.length after - 1)))
      else invalid_arg ("Invalid port: " ^ hp)
  else
    match String.rindex_opt hp ':' with
    | None -> (hp, default_port)
    | Some idx ->
      let h = String.sub hp 0 idx in
      let p = int_of_string (String.sub hp (idx + 1) (String.length hp - idx - 1)) in
      (h, p)

let parse_target (raw : string) : [ `Static of endpoint | `Dns of dns_target ] =
  let starts_with pfx s =
    String.length s >= String.length pfx
    && String.sub s 0 (String.length pfx) = pfx
  in
  let strip pfx s =
    String.sub s (String.length pfx) (String.length s - String.length pfx)
  in
  let split_hp_path rest =
    match String.index_opt rest '/' with
    | None -> (rest, "")
    | Some idx ->
      ( String.sub rest 0 idx,
        normalize_base_path
          (String.sub rest idx (String.length rest - idx)) )
  in
  if starts_with "dns:///" raw then
    let hp, bp = split_hp_path (strip "dns:///" raw) in
    let h, p = parse_host_port hp ~default_port:80 in
    `Dns { dns_scheme = "http"; dns_host = h; dns_port = p; dns_base_path = bp }
  else if starts_with "dns+https:///" raw then
    let hp, bp = split_hp_path (strip "dns+https:///" raw) in
    let h, p = parse_host_port hp ~default_port:443 in
    `Dns
      { dns_scheme = "https"; dns_host = h; dns_port = p; dns_base_path = bp }
  else if starts_with "dnss:///" raw then
    let hp, bp = split_hp_path (strip "dnss:///" raw) in
    let h, p = parse_host_port hp ~default_port:443 in
    `Dns
      { dns_scheme = "https"; dns_host = h; dns_port = p; dns_base_path = bp }
  else if starts_with "http://" raw then
    let hp, bp = split_hp_path (strip "http://" raw) in
    let h, p = parse_host_port hp ~default_port:80 in
    `Static { scheme = "http"; host = h; sni_host = h; port = p; base_path = bp }
  else if starts_with "https://" raw then
    let hp, bp = split_hp_path (strip "https://" raw) in
    let h, p = parse_host_port hp ~default_port:443 in
    `Static
      { scheme = "https"; host = h; sni_host = h; port = p; base_path = bp }
  else
    invalid_arg
      ("Streaming_rpc_client: unsupported target URL scheme: " ^ raw)

let endpoint_key (ep : endpoint) : string =
  Printf.sprintf "%s://%s:%d%s" ep.scheme ep.host ep.port ep.base_path

(* ============================================================================
   HTTP/2 Multiplexed Client Session
   ============================================================================ *)

type stream_state = {
  stream_id : int;
  st_mu : Mutex.t;
  st_cond : Condition.t;
  mutable resp_headers : Skir.Headers.t;
  mutable resp_status : int option;
  mutable headers_received : bool;
  chunks : string Queue.t;
  mutable eof : bool;
  mutable err : Skir.Rpc_error.t option;
  mutable on_headers_cb : (Skir.Headers.t -> unit) option;
}

type h2_session = {
  ep : endpoint;
  tr : Tls_transport.t;
  writer : Http2.writer;
  sess_mu : Mutex.t;
  mutable next_stream_id : int;
  mutable max_concurrent_streams : int;
  mutable draining : bool;
  mutable closed : bool;
  streams : (int, stream_state) Hashtbl.t;
  ping_mu : Mutex.t;
  ping_cond : Condition.t;
  mutable last_ping_ack : string option;
}

let session_active_streams (s : h2_session) : int =
  Mutex.lock s.sess_mu;
  let n = Hashtbl.length s.streams in
  Mutex.unlock s.sess_mu;
  n

let session_can_accept (s : h2_session) : bool =
  Mutex.lock s.sess_mu;
  let ok =
    (not s.closed) && (not s.draining)
    && Hashtbl.length s.streams < s.max_concurrent_streams
  in
  Mutex.unlock s.sess_mu;
  ok

let fail_all_streams (s : h2_session) (err : Skir.Rpc_error.t) =
  Mutex.lock s.sess_mu;
  s.closed <- true;
  let sts = Hashtbl.fold (fun _ st acc -> st :: acc) s.streams [] in
  Hashtbl.clear s.streams;
  Mutex.unlock s.sess_mu;
  List.iter
    (fun st ->
      Mutex.lock st.st_mu;
      if st.err = None then st.err <- Some err;
      st.eof <- true;
      Condition.broadcast st.st_cond;
      Mutex.unlock st.st_mu)
    sts

let close_session (s : h2_session) =
  fail_all_streams s
    (Skir.Rpc_error.create Skir.Cancelled "Client session closed");
  Tls_transport.close s.tr

let open_h2_session ~(ep : endpoint)
    ~(tls_ctx_opt : Tls_transport.ssl_ctx option)
    ~(tls_opts_opt : Tls_transport.tls_client_options option)
    ~(keepalive_interval_ms : int option) ~(keepalive_timeout_ms : int) :
    (h2_session, Skir.Rpc_error.t) result =
  try
    let addr_infos =
      Unix.getaddrinfo ep.host (Int.to_string ep.port)
        [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
    in
    match addr_infos with
    | [] ->
      Error
        (Skir.Rpc_error.create Skir.Unavailable
           ("DNS lookup failed for " ^ ep.host))
    | _ ->
      let rec connect_any = function
        | [] ->
          Error
            (Skir.Rpc_error.create Skir.Unavailable
               ("Could not connect to " ^ ep.host))
        | ai :: rest -> (
          let sock =
            Unix.socket ai.Unix.ai_family ai.Unix.ai_socktype
              ai.Unix.ai_protocol
          in
          try
            Unix.connect sock ai.Unix.ai_addr;
            Ok sock
          with exn ->
            (try Unix.close sock with _ -> ());
            if rest = [] then
              Error
                (Skir.Rpc_error.create Skir.Unavailable
                   (Printexc.to_string exn))
            else connect_any rest)
      in
      match connect_any addr_infos with
      | Error e -> Error e
      | Ok sock ->
        let tr =
          if ep.scheme = "https" then
            let ctx =
              match tls_ctx_opt with
              | Some c -> c
              | None ->
                Tls_transport.create_client_ctx
                  {
                    ca_pem = None;
                    cert_pem = None;
                    key_pem = None;
                    insecure_skip_verify = false;
                    server_name_override = None;
                  }
            in
            let sni =
              match tls_opts_opt with
              | Some { server_name_override = Some ov; _ } -> ov
              | _ -> ep.sni_host
            in
            let verify_host =
              match tls_opts_opt with
              | Some { insecure_skip_verify = true; _ } -> false
              | _ -> true
            in
            Tls_transport.connect_tls ctx sock ~sni ~verify_host
          else Tls_transport.create_plain sock
        in
        let writer = Http2.create_writer tr in
        Http2.send_raw writer Http2.client_preface;
        Http2.send_initial_settings writer ();
        let sess =
          {
            ep;
            tr;
            writer;
            sess_mu = Mutex.create ();
            next_stream_id = 1;
            max_concurrent_streams = 100;
            draining = false;
            closed = false;
            streams = Hashtbl.create 16;
            ping_mu = Mutex.create ();
            ping_cond = Condition.create ();
            last_ping_ack = None;
          }
        in
        (* Background HTTP/2 reader thread *)
        ignore
          (Thread.create
             (fun () ->
               let hpack_dec = Hpack.create_decoder () in
               (try
                  let rec loop () =
                    match Http2.read_frame tr with
                    | None ->
                      fail_all_streams sess
                        (Skir.Rpc_error.create Skir.Unavailable
                           "HTTP/2 connection closed by peer")
                    | Some f ->
                      if f.ftype = Http2.ft_settings then (
                        if f.flags land Http2.flag_ack = 0 then (
                          let pairs = Http2.parse_settings f.payload in
                          List.iter
                            (fun (id, v) ->
                              if id = Http2.setting_max_concurrent_streams then (
                                Mutex.lock sess.sess_mu;
                                sess.max_concurrent_streams <- max 1 v;
                                Mutex.unlock sess.sess_mu)
                              else if
                                id = Http2.setting_max_frame_size && v >= 16384
                              then writer.peer_max_frame_size <- v
                              else if id = Http2.setting_header_table_size then
                                Hpack.set_decoder_max_table_size hpack_dec v)
                            pairs;
                          (try
                             Http2.send_raw writer (Http2.encode_settings_ack ())
                           with _ -> ()));
                        loop ())
                      else if f.ftype = Http2.ft_ping then (
                        if f.flags land Http2.flag_ack <> 0 then (
                          Mutex.lock sess.ping_mu;
                          sess.last_ping_ack <- Some f.payload;
                          Condition.broadcast sess.ping_cond;
                          Mutex.unlock sess.ping_mu)
                        else
                          (try
                             Http2.send_raw writer
                               (Http2.encode_ping ~ack:true f.payload)
                           with _ -> ());
                        loop ())
                      else if f.ftype = Http2.ft_window_update then loop ()
                      else if f.ftype = Http2.ft_goaway then (
                        Mutex.lock sess.sess_mu;
                        sess.draining <- true;
                        Mutex.unlock sess.sess_mu;
                        loop ())
                      else if f.ftype = Http2.ft_rst_stream then (
                        Mutex.lock sess.sess_mu;
                        let st_opt = Hashtbl.find_opt sess.streams f.stream_id in
                        Hashtbl.remove sess.streams f.stream_id;
                        Mutex.unlock sess.sess_mu;
                        (match st_opt with
                        | Some st ->
                          let err_code =
                            if String.length f.payload >= 4 then
                              Http2.decode_u32_be f.payload 0
                            else Http2.err_internal_error
                          in
                          let rpc_code =
                            if err_code = Http2.err_cancel then Skir.Cancelled
                            else if err_code = Http2.err_refused_stream then
                              Skir.Unavailable
                            else Skir.Internal
                          in
                          Mutex.lock st.st_mu;
                          if st.err = None then
                            st.err <-
                              Some
                                (Skir.Rpc_error.create rpc_code
                                   (Printf.sprintf "HTTP/2 RST_STREAM (%d)"
                                      err_code));
                          st.eof <- true;
                          Condition.broadcast st.st_cond;
                          Mutex.unlock st.st_mu
                        | None -> ());
                        loop ())
                      else if f.ftype = Http2.ft_headers then (
                        let sid = f.stream_id in
                        let end_stream = f.flags land Http2.flag_end_stream <> 0 in
                        (match Http2.read_header_block tr f with
                        | Error _ -> ()
                        | Ok hblock -> (
                          match Hpack.decode hpack_dec hblock with
                          | Error _ -> ()
                          | Ok raw_hdrs ->
                            Mutex.lock sess.sess_mu;
                            let st_opt = Hashtbl.find_opt sess.streams sid in
                            if end_stream then Hashtbl.remove sess.streams sid;
                            Mutex.unlock sess.sess_mu;
                            (match st_opt with
                            | None -> ()
                            | Some st ->
                              let hb = Skir.Headers.Builder.create () in
                              let status_opt = ref None in
                              List.iter
                                (fun (k, v) ->
                                  if k = ":status" then
                                    status_opt := int_of_string_opt v
                                  else if String.length k > 0 && k.[0] <> ':'
                                  then Skir.Headers.Builder.append hb k v)
                                raw_hdrs;
                              let hdrs = Skir.Headers.Builder.build hb in
                              Mutex.lock st.st_mu;
                              let cb_opt =
                                if not st.headers_received then (
                                  st.headers_received <- true;
                                  st.resp_headers <- hdrs;
                                  st.resp_status <- !status_opt;
                                  st.on_headers_cb)
                                else None
                              in
                              if end_stream then st.eof <- true;
                              Condition.broadcast st.st_cond;
                              Mutex.unlock st.st_mu;
                              (match cb_opt with
                              | Some cb -> (try cb hdrs with _ -> ())
                              | None -> ()))));
                        loop ())
                      else if f.ftype = Http2.ft_data then (
                        let sid = f.stream_id in
                        let end_stream = f.flags land Http2.flag_end_stream <> 0 in
                        let raw_len = String.length f.payload in
                        if raw_len > 0 then (
                          try
                            Http2.send_raw writer
                              (Http2.encode_window_update ~stream_id:0
                                 ~increment:raw_len
                              ^ Http2.encode_window_update ~stream_id:sid
                                  ~increment:raw_len)
                          with _ -> ());
                        (match Http2.strip_data_padding f with
                        | Error _ -> ()
                        | Ok data ->
                          Mutex.lock sess.sess_mu;
                          let st_opt = Hashtbl.find_opt sess.streams sid in
                          if end_stream then Hashtbl.remove sess.streams sid;
                          Mutex.unlock sess.sess_mu;
                          (match st_opt with
                          | None -> ()
                          | Some st ->
                            Mutex.lock st.st_mu;
                            if data <> "" then Queue.push data st.chunks;
                            if end_stream then st.eof <- true;
                            Condition.broadcast st.st_cond;
                            Mutex.unlock st.st_mu));
                        loop ())
                      else loop ()
                  in
                  loop ()
                with exn ->
                  fail_all_streams sess
                    (Skir.Rpc_error.create Skir.Unavailable
                       (Printexc.to_string exn)));
               Tls_transport.close tr)
             ());
        (* Optional PING keepalive thread *)
        (match keepalive_interval_ms with
        | Some interval_ms when interval_ms > 0 ->
          ignore
            (Thread.create
               (fun () ->
                 let counter = ref 0 in
                 let rec ka_loop () =
                   Thread.delay (float_of_int interval_ms /. 1000.0);
                   Mutex.lock sess.sess_mu;
                   let dead = sess.closed || sess.draining in
                   Mutex.unlock sess.sess_mu;
                   if not dead then (
                     incr counter;
                     let payload = Printf.sprintf "%08d" (!counter mod 100000000) in
                     Mutex.lock sess.ping_mu;
                     sess.last_ping_ack <- None;
                     Mutex.unlock sess.ping_mu;
                     let sent_ok =
                       try
                         Http2.send_raw writer
                           (Http2.encode_ping ~ack:false payload);
                         true
                       with _ -> false
                     in
                     if not sent_ok then close_session sess
                     else
                       let dl =
                         Unix.gettimeofday ()
                         +. (float_of_int keepalive_timeout_ms /. 1000.0)
                       in
                       let rec wait_ack () =
                         Mutex.lock sess.ping_mu;
                         let got = sess.last_ping_ack = Some payload in
                         Mutex.unlock sess.ping_mu;
                         if got then ka_loop ()
                         else if Unix.gettimeofday () >= dl then
                           close_session sess
                         else (
                           Thread.delay 0.02;
                           wait_ack ())
                       in
                       wait_ack ())
                 in
                 ka_loop ())
               ())
        | _ -> ());
        Ok sess
  with exn ->
    Error (Skir.Rpc_error.create Skir.Unavailable (Printexc.to_string exn))

(* ============================================================================
   Streaming_rpc_client State & Connection Pool
   ============================================================================ *)

type t = {
  static_endpoints : endpoint list;
  dns_targets : dns_target list;
  default_headers : Skir.Headers.t;
  keep_unrecognized_values : bool;
  request_compression : string;
  min_compression_bytes : int;
  max_receive_message_bytes : int;
  max_send_message_bytes : int;
  codecs : Compression.Registry.t;
  lb_policy : load_balancing_policy;
  dns_resolver : string -> string list;
  dns_refresh_interval_ms : int;
  max_sessions_per_endpoint : int;
  keepalive_interval_ms : int option;
  keepalive_timeout_ms : int;
  retry_policy : retry_policy option;
  interceptors : client_interceptor list;
  tls_opts : Tls_transport.tls_client_options option;
  tls_ctx : Tls_transport.ssl_ctx option;
  pool_mu : Mutex.t;
  mutable endpoints : endpoint array;
  mutable rr_index : int;
  sessions : (string, h2_session list) Hashtbl.t;
  mutable closed : bool;
}

let default_dns_resolver (host : string) : string list =
  try
    let ais =
      Unix.getaddrinfo host "0" [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
    in
    let seen = Hashtbl.create 8 in
    List.filter_map
      (fun ai ->
        match ai.Unix.ai_addr with
        | Unix.ADDR_INET (ia, _) ->
          let ip = Unix.string_of_inet_addr ia in
          if Hashtbl.mem seen ip then None
          else (
            Hashtbl.replace seen ip ();
            Some ip)
        | _ -> None)
      ais
  with _ -> []

let refresh_dns_endpoints (c : t) : unit =
  if c.dns_targets <> [] then
    let resolved =
      List.concat_map
        (fun dt ->
          let ips =
            try c.dns_resolver dt.dns_host with _ -> []
          in
          List.map
            (fun ip ->
              {
                scheme = dt.dns_scheme;
                host = ip;
                sni_host = dt.dns_host;
                port = dt.dns_port;
                base_path = dt.dns_base_path;
              })
            ips)
        c.dns_targets
    in
    let all = c.static_endpoints @ resolved in
    let keep_keys = Hashtbl.create 16 in
    List.iter (fun ep -> Hashtbl.replace keep_keys (endpoint_key ep) ()) all;
    Mutex.lock c.pool_mu;
    if not c.closed then (
      c.endpoints <- Array.of_list all;
      (* Drain sessions for endpoints that disappeared without touching kept ones *)
      let removed = ref [] in
      Hashtbl.iter
        (fun k sl ->
          if not (Hashtbl.mem keep_keys k) then removed := (k, sl) :: !removed)
        c.sessions;
      List.iter
        (fun (k, sl) ->
          Hashtbl.remove c.sessions k;
          List.iter
            (fun s ->
              Mutex.lock s.sess_mu;
              s.draining <- true;
              Mutex.unlock s.sess_mu)
            sl)
        !removed);
    Mutex.unlock c.pool_mu

(** Create a multiplexed HTTP/2 {!Streaming_rpc_client.t}.

    @param default_headers Default headers attached to every RPC (can be
      overridden per call via [call_options.headers]).
    @param keep_unrecognized_values Whether to keep unrecognized values when
      deserializing responses. Defaults to [true].
    @param request_compression Default outbound compression codec name
      (["identity"], ["gzip"], ["deflate"], or custom codec). Defaults to
      ["identity"].
    @param min_compression_bytes Minimum payload size in bytes before
      compressing. Defaults to [256].
    @param keepalive_timeout_ms HTTP/2 [PING] keepalive acknowledgement timeout
      in milliseconds. Defaults to [5000]. *)
let create ?(default_headers = Skir.Headers.empty)
    ?(keep_unrecognized_values = true) ?(request_compression = "identity")
    ?(min_compression_bytes = Compression.default_min_compression_bytes)
    ?(max_receive_message_bytes = Compression.default_max_message_bytes)
    ?(max_send_message_bytes = Compression.default_max_message_bytes)
    ?(custom_codecs = []) ?(load_balancing_policy = Round_robin) ?dns_resolver
    ?(dns_refresh_interval_ms = 30_000) ?(max_sessions_per_endpoint = 4)
    ?keepalive_interval_ms ?(keepalive_timeout_ms = 5000) ?retry_policy
    ?(interceptors = []) ?tls (targets : string list) : t =
  if targets = [] then
    invalid_arg "Streaming_rpc_client.create: targets must not be empty";
  let parsed = List.map parse_target targets in
  let static_endpoints =
    List.filter_map (function `Static ep -> Some ep | `Dns _ -> None) parsed
  in
  let dns_targets =
    List.filter_map (function `Dns dt -> Some dt | `Static _ -> None) parsed
  in
  let tls_ctx = Option.map Tls_transport.create_client_ctx tls in
  let c =
    {
      static_endpoints;
      dns_targets;
      default_headers;
      keep_unrecognized_values;
      request_compression;
      min_compression_bytes;
      max_receive_message_bytes;
      max_send_message_bytes;
      codecs = Compression.Registry.create ~custom_codecs ();
      lb_policy = load_balancing_policy;
      dns_resolver = Option.value ~default:default_dns_resolver dns_resolver;
      dns_refresh_interval_ms;
      max_sessions_per_endpoint = max 1 max_sessions_per_endpoint;
      keepalive_interval_ms;
      keepalive_timeout_ms;
      retry_policy;
      interceptors;
      tls_opts = tls;
      tls_ctx;
      pool_mu = Mutex.create ();
      endpoints = Array.of_list static_endpoints;
      rr_index = 0;
      sessions = Hashtbl.create 16;
      closed = false;
    }
  in
  if dns_targets <> [] then (
    refresh_dns_endpoints c;
    if dns_refresh_interval_ms > 0 then
      ignore
        (Thread.create
           (fun () ->
             let rec loop () =
               Thread.delay (float_of_int dns_refresh_interval_ms /. 1000.0);
               Mutex.lock c.pool_mu;
               let stop = c.closed in
               Mutex.unlock c.pool_mu;
               if not stop then (
                 refresh_dns_endpoints c;
                 loop ())
             in
             loop ())
           ()));
  c

let pick_endpoint (c : t) : (endpoint, Skir.Rpc_error.t) result =
  Mutex.lock c.pool_mu;
  let eps = c.endpoints in
  let len = Array.length eps in
  let res =
    if len = 0 then
      Error
        (Skir.Rpc_error.create Skir.Unavailable
           "No resolved endpoints available")
    else
      match c.lb_policy with
      | Pick_first -> Ok eps.(0)
      | Round_robin ->
        let idx = c.rr_index mod len in
        c.rr_index <- (c.rr_index + 1) mod len;
        Ok eps.(idx)
  in
  Mutex.unlock c.pool_mu;
  res

let acquire_session_once (c : t) : (h2_session, Skir.Rpc_error.t) result =
  match pick_endpoint c with
  | Error e -> Error e
  | Ok ep -> (
    let key = endpoint_key ep in
    Mutex.lock c.pool_mu;
    if c.closed then (
      Mutex.unlock c.pool_mu;
      Error (Skir.Rpc_error.create Skir.Cancelled "Client is closed"))
    else
      let existing =
        match Hashtbl.find_opt c.sessions key with Some l -> l | None -> []
      in
      let alive =
        List.filter
          (fun s ->
            Mutex.lock s.sess_mu;
            let keep = not s.closed in
            Mutex.unlock s.sess_mu;
            keep)
          existing
      in
      Hashtbl.replace c.sessions key alive;
      let usable = List.filter session_can_accept alive in
      match usable with
      | s :: _ ->
        (* Pick the session with fewest active streams *)
        let best =
          List.fold_left
            (fun acc cur ->
              if session_active_streams cur < session_active_streams acc then
                cur
              else acc)
            s usable
        in
        Mutex.unlock c.pool_mu;
        Ok best
      | [] ->
        let can_spawn = List.length alive < c.max_sessions_per_endpoint in
        Mutex.unlock c.pool_mu;
        if not can_spawn then
          Error
            (Skir.Rpc_error.create Skir.Resource_exhausted
               "Max concurrent HTTP/2 sessions reached")
        else
          match
            open_h2_session ~ep ~tls_ctx_opt:c.tls_ctx ~tls_opts_opt:c.tls_opts
              ~keepalive_interval_ms:c.keepalive_interval_ms
              ~keepalive_timeout_ms:c.keepalive_timeout_ms
          with
          | Error e -> Error e
          | Ok sess ->
            Mutex.lock c.pool_mu;
            let cur =
              match Hashtbl.find_opt c.sessions key with
              | Some l -> l
              | None -> []
            in
            Hashtbl.replace c.sessions key (sess :: cur);
            Mutex.unlock c.pool_mu;
            Ok sess)

let acquire_session (c : t) ~(wait_for_ready : bool)
    ~(deadline_epoch_ms : int64 option) ~(parent : parent_context option) :
    (h2_session, Skir.Rpc_error.t) result =
  let rec attempt backoff_ms =
    let is_parent_cancelled =
      match parent with Some p -> p.parent_is_cancelled () | None -> false
    in
    if is_parent_cancelled then
      Error (Skir.Rpc_error.create Skir.Cancelled "Parent context cancelled")
    else
      let now_ms = Int64.of_float (Unix.gettimeofday () *. 1000.0) in
      let expired =
        match deadline_epoch_ms with
        | Some dl -> now_ms >= dl
        | None -> false
      in
      if expired then
        Error (Skir.Rpc_error.create Skir.Deadline_exceeded "Deadline exceeded")
      else
        match acquire_session_once c with
        | Ok sess -> Ok sess
        | Error err ->
          if (not wait_for_ready) || err.code <> Skir.Unavailable then Error err
          else (
            if c.dns_targets <> [] then refresh_dns_endpoints c;
            let sleep_ms =
              match deadline_epoch_ms with
              | Some dl ->
                let rem = Int64.to_int (Int64.sub dl now_ms) in
                min backoff_ms (max 1 rem)
              | None -> backoff_ms
            in
            Thread.delay (float_of_int sleep_ms /. 1000.0);
            attempt (min 1000 (backoff_ms * 2)))
  in
  attempt 25

(** Pre-warm the HTTP/2 connection pool to the first endpoint. *)
let connect (c : t) : (unit, Skir.Rpc_error.t) result =
  match acquire_session_once c with
  | Ok _ -> Ok ()
  | Error e -> Error e

(** Close all pooled HTTP/2 sessions and stop background DNS refresh. *)
let close (c : t) : unit =
  Mutex.lock c.pool_mu;
  c.closed <- true;
  let all_sessions =
    Hashtbl.fold (fun _ sl acc -> sl @ acc) c.sessions []
  in
  Hashtbl.clear c.sessions;
  Mutex.unlock c.pool_mu;
  List.iter close_session all_sessions

(* ============================================================================
   Stream Opening & Framed Message Helpers
   ============================================================================ *)

let compute_deadline (opts : call_options) : int64 option =
  let now_ms = Int64.of_float (Unix.gettimeofday () *. 1000.0) in
  let from_timeout =
    match opts.timeout_ms with
    | Some ms -> Some (Int64.add now_ms (Int64.of_int ms))
    | None -> None
  in
  let from_parent =
    match opts.parent_context with
    | Some p -> p.parent_deadline_epoch_ms
    | None -> None
  in
  let min_opt a b =
    match (a, b) with
    | Some x, Some y -> Some (min x y)
    | Some x, None -> Some x
    | None, Some y -> Some y
    | None, None -> None
  in
  min_opt (min_opt from_timeout opts.deadline_epoch_ms) from_parent

let percent_encode_seg s =
  let buf = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      if
        (c >= 'a' && c <= 'z')
        || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9')
        || c = '-' || c = '_' || c = '.' || c = '~'
      then Buffer.add_char buf c
      else Buffer.add_string buf (Printf.sprintf "%%%02X" (Char.code c)))
    s;
  Buffer.contents buf

let open_framed_stream (c : t) ~(meta : Skir.Any_method.t)
    ~(opts : call_options) :
    ( h2_session * stream_state * Compression.codec * int64 option,
      Skir.Rpc_error.t )
    result =
  let deadline_epoch_ms = compute_deadline opts in
  let merged_hdrs = Skir.Headers.overridden_with c.default_headers opts.headers in
  let icall = { method_ = meta; headers = merged_hdrs; deadline_epoch_ms } in
  let rec run_interceptors = function
    | [] -> ()
    | ic :: rest -> ic icall (fun () -> run_interceptors rest)
  in
  try
    run_interceptors c.interceptors;
    let comp_name =
      Option.value ~default:c.request_compression opts.request_compression
    in
    match Compression.Registry.find c.codecs comp_name with
    | None ->
      Error
        (Skir.Rpc_error.create Skir.Invalid_argument
           ("Unknown request compression codec: " ^ comp_name))
    | Some req_codec -> (
      match
        acquire_session c ~wait_for_ready:opts.wait_for_ready
          ~deadline_epoch_ms ~parent:opts.parent_context
      with
      | Error err -> Error err
      | Ok sess ->
        Mutex.lock sess.sess_mu;
        let sid = sess.next_stream_id in
        sess.next_stream_id <- sid + 2;
        let st =
          {
            stream_id = sid;
            st_mu = Mutex.create ();
            st_cond = Condition.create ();
            resp_headers = Skir.Headers.empty;
            resp_status = None;
            headers_received = false;
            chunks = Queue.create ();
            eof = false;
            err = None;
            on_headers_cb = opts.on_headers;
          }
        in
        Hashtbl.replace sess.streams sid st;
        Mutex.unlock sess.sess_mu;
        let path =
          Printf.sprintf "%s/%s:%Ld" sess.ep.base_path
            (percent_encode_seg meta.name)
            meta.number
        in
        let authority = Printf.sprintf "%s:%d" sess.ep.sni_host sess.ep.port in
        let base_hdrs =
          [
            (":method", "POST");
            (":scheme", sess.ep.scheme);
            (":authority", authority);
            (":path", path);
            ("content-type", "application/skir");
            ("skir-encoding", req_codec.name);
            ( "skir-accept-encoding",
              Compression.Registry.supported_accept_encoding c.codecs );
          ]
        in
        let timeout_hdr =
          match deadline_epoch_ms with
          | None -> []
          | Some dl ->
            let now_ms = Int64.of_float (Unix.gettimeofday () *. 1000.0) in
            let rem = Int64.sub dl now_ms in
            if rem <= 0L then [ ("skir-timeout", "1m") ]
            else [ ("skir-timeout", Timeout.format_timeout_ms rem) ]
        in
        let user_hdrs =
          List.filter
            (fun (k, _) ->
              k <> "content-type" && k <> "skir-encoding"
              && k <> "skir-accept-encoding" && k <> "skir-timeout")
            (Skir.Headers.entries icall.headers)
        in
        (* Link parent_context cancellation to RST_STREAM(CANCEL) *)
        (match opts.parent_context with
        | Some p ->
          p.parent_on_cancel (fun () ->
              (try
                 Http2.send_raw sess.writer
                   (Http2.encode_rst_stream ~stream_id:sid
                      ~error_code:Http2.err_cancel)
               with _ -> ());
              Mutex.lock st.st_mu;
              if st.err = None then
                st.err <-
                  Some
                    (Skir.Rpc_error.create Skir.Cancelled
                       "Parent context cancelled");
              st.eof <- true;
              Condition.broadcast st.st_cond;
              Mutex.unlock st.st_mu)
        | None -> ());
        (* Link deadline watcher to client-side RST_STREAM(CANCEL) + Deadline_exceeded *)
        (match deadline_epoch_ms with
        | None -> ()
        | Some dl ->
          ignore
            (Thread.create
               (fun () ->
                 let rec dloop () =
                   Mutex.lock st.st_mu;
                   let done_ = st.eof in
                   Mutex.unlock st.st_mu;
                   if not done_ then
                     let now_ms =
                       Int64.of_float (Unix.gettimeofday () *. 1000.0)
                     in
                     let rem = Int64.sub dl now_ms in
                     if rem <= 0L then (
                       (try
                          Http2.send_raw sess.writer
                            (Http2.encode_rst_stream ~stream_id:sid
                               ~error_code:Http2.err_cancel)
                        with _ -> ());
                       Mutex.lock st.st_mu;
                       if not st.eof then (
                         st.err <-
                           Some
                             (Skir.Rpc_error.create Skir.Deadline_exceeded
                                "Deadline exceeded");
                         st.eof <- true;
                         Condition.broadcast st.st_cond);
                       Mutex.unlock st.st_mu)
                     else (
                       Thread.delay
                         (min 0.05 (Int64.to_float rem /. 1000.0));
                       dloop ())
                 in
                 dloop ())
               ()));
        try
          Http2.send_headers sess.writer ~stream_id:sid ~end_stream:false
            (base_hdrs @ timeout_hdr @ user_hdrs);
          Ok (sess, st, req_codec, deadline_epoch_ms)
        with exn ->
          Mutex.lock sess.sess_mu;
          Hashtbl.remove sess.streams sid;
          Mutex.unlock sess.sess_mu;
          Error (Skir.Rpc_error.create Skir.Unavailable (Printexc.to_string exn)))
  with Skir.Rpc_error.Rpc_exn err -> Error err

let make_response_stream (c : t) ~(sess : h2_session) ~(st : stream_state)
    ~(ser : 'resp Skir.serializer) ~(opts : call_options) :
    'resp response_stream =
  let decoder =
    Framing.Decoder.create
      ~max_receive_message_bytes:c.max_receive_message_bytes ()
  in
  let pending : Framing.frame Queue.t = Queue.create () in
  let trailers_ref = ref Skir.Headers.empty in
  let finished = ref false in
  let eos_error : Skir.Rpc_error.t option ref = ref None in
  let resp_codec_ref : Compression.codec option ref = ref None in
  let policy = if c.keep_unrecognized_values then Skir.Keep else Skir.Drop in
  let get_resp_codec () =
    match !resp_codec_ref with
    | Some rc -> Ok rc
    | None -> (
      Mutex.lock st.st_mu;
      let hdrs = st.resp_headers in
      Mutex.unlock st.st_mu;
      match Skir.Headers.get_first "skir-encoding" hdrs with
      | None ->
        resp_codec_ref := Some Compression.identity;
        Ok Compression.identity
      | Some enc -> (
        match Compression.Registry.find c.codecs enc with
        | Some rc ->
          resp_codec_ref := Some rc;
          Ok rc
        | None ->
          Error
            (Skir.Rpc_error.create Skir.Unimplemented
               ("Unsupported response skir-encoding: " ^ enc))))
  in
  let cancel () =
    Mutex.lock st.st_mu;
    let already_done = st.eof in
    if not already_done then (
      st.err <- Some (Skir.Rpc_error.create Skir.Cancelled "Stream cancelled");
      st.eof <- true;
      Condition.broadcast st.st_cond);
    Mutex.unlock st.st_mu;
    if not already_done then
      (try
         Http2.send_raw sess.writer
           (Http2.encode_rst_stream ~stream_id:st.stream_id
              ~error_code:Http2.err_cancel)
       with _ -> ());
    Mutex.lock sess.sess_mu;
    Hashtbl.remove sess.streams st.stream_id;
    Mutex.unlock sess.sess_mu
  in
  let get_headers () =
    Mutex.lock st.st_mu;
    let h = st.resp_headers in
    Mutex.unlock st.st_mu;
    h
  in
  let get_trailers () = !trailers_ref in
  let rec next () =
    if !finished then
      match !eos_error with Some e -> Error e | None -> Ok None
    else if not (Queue.is_empty pending) then
      let f = Queue.pop pending in
      match get_resp_codec () with
      | Error err ->
        finished := true;
        eos_error := Some err;
        Error err
      | Ok resp_codec -> (
        match
          Framing.decode_frame_payload ~codec:resp_codec
            ~max_receive_message_bytes:c.max_receive_message_bytes f
        with
        | Error err ->
          finished := true;
          eos_error := Some err;
          Error err
        | Ok payload ->
          if f.flags land Framing.flag_end_stream <> 0 then (
            finished := true;
            match Framing.decode_end_stream_json payload with
            | Error err ->
              eos_error := Some err;
              Error err
            | Ok eos ->
              trailers_ref := eos.trailers;
              (match opts.on_trailers with
              | Some cb -> (try cb eos.trailers with _ -> ())
              | None -> ());
              if eos.code = 0 then Ok None
              else
                let code =
                  Option.value ~default:Skir.Unknown
                    (Skir.Rpc_error.of_wire_number eos.code)
                in
                let err =
                  Skir.Rpc_error.create ~headers:(get_headers ())
                    ~trailers:eos.trailers ~raw_details:eos.raw_details code
                    eos.message
                in
                eos_error := Some err;
                Error err)
          else
            match Skir.from_bytes ~unrecognized_values:policy ser payload with
            | Ok v -> Ok (Some v)
            | Error msg ->
              let err =
                Skir.Rpc_error.create ~headers:(get_headers ()) Skir.Data_loss
                  ("Failed to decode response message: " ^ msg)
              in
              finished := true;
              eos_error := Some err;
              Error err)
    else (
      Mutex.lock st.st_mu;
      while Queue.is_empty st.chunks && not st.eof do
        Condition.wait st.st_cond st.st_mu
      done;
      let err_opt = st.err in
      let chunk_opt =
        if Queue.is_empty st.chunks then None else Some (Queue.pop st.chunks)
      in
      let eof = st.eof in
      let status_opt = st.resp_status in
      let hdrs = st.resp_headers in
      Mutex.unlock st.st_mu;
      match chunk_opt with
      | Some chunk -> (
        match Framing.Decoder.push decoder chunk with
        | Error err ->
          finished := true;
          eos_error := Some err;
          Error err
        | Ok frames ->
          List.iter (fun f -> Queue.push f pending) frames;
          next ())
      | None -> (
        match err_opt with
        | Some err ->
          finished := true;
          eos_error := Some err;
          Error err
        | None when eof -> (
          finished := true;
          match Framing.Decoder.finish decoder with
          | Error err ->
            eos_error := Some err;
            Error err
          | Ok () -> (
            (* No 0x02 EOS frame received — fall back to HTTP status / skir-status header *)
            match Skir.Headers.get_first "skir-status" hdrs with
            | Some s -> (
              let code =
                match int_of_string_opt s with
                | Some n ->
                  Option.value ~default:Skir.Unknown
                    (Skir.Rpc_error.of_wire_number n)
                | None ->
                  Option.value ~default:Skir.Unknown
                    (Skir.Rpc_error.code_of_string s)
              in
              let msg =
                Option.value ~default:""
                  (Skir.Headers.get_first "skir-message" hdrs)
              in
              let raw_details =
                match Skir.Headers.get_first "skir-status-details-bin" hdrs with
                | Some b64 -> Skir.Rpc_error.decode_details_base64 b64
                | None -> []
              in
              let err =
                Skir.Rpc_error.create ~headers:hdrs ~raw_details code msg
              in
              eos_error := Some err;
              Error err)
            | None -> (
              match status_opt with
              | Some code when code < 200 || code >= 300 ->
                let err =
                  Skir.Rpc_error.create ~headers:hdrs
                    (Skir.Rpc_error.of_http_status code)
                    (Printf.sprintf "HTTP %d" code)
                in
                eos_error := Some err;
                Error err
              | _ -> Ok None)))
        | None -> next ()))
  in
  { next; cancel; headers = get_headers; trailers = get_trailers }

(* ============================================================================
   Public RPC Invocation Methods (All 4 Modes + Health)
   ============================================================================ *)

let invoke_unary_once (c : t) ~(opts : call_options)
    (m : ('req, 'resp) Skir.Method.t) (req : 'req) :
    ('resp, Skir.Rpc_error.t) result =
  let meta = Skir.Any_method.of_method m in
  match open_framed_stream c ~meta ~opts with
  | Error e -> Error e
  | Ok (sess, st, req_codec, _) -> (
    let req_json = Skir.to_dense_json_code m.request_serializer req in
    match
      Framing.encode_message_frame ~codec:req_codec
        ~min_compression_bytes:c.min_compression_bytes
        ~max_send_message_bytes:c.max_send_message_bytes req_json
    with
    | Error err ->
      (try
         Http2.send_raw sess.writer
           (Http2.encode_rst_stream ~stream_id:st.stream_id
              ~error_code:Http2.err_cancel)
       with _ -> ());
      Error err
    | Ok frame -> (
      try
        Http2.send_data sess.writer ~stream_id:st.stream_id ~end_stream:true
          frame;
        let rs =
          make_response_stream c ~sess ~st ~ser:m.response_serializer ~opts
        in
        match rs.next () with
        | Error err -> Error err
        | Ok None ->
          Error
            (Skir.Rpc_error.create ~headers:(rs.headers ())
               ~trailers:(rs.trailers ()) Skir.Data_loss
               "Unary RPC ended without a response message")
        | Ok (Some resp) -> (
          (* Drain terminal 0x02 EOS frame so trailers & error status are processed *)
          match rs.next () with
          | Error err -> Error err
          | Ok None -> Ok resp
          | Ok (Some _) -> Ok resp)
      with exn ->
        Error (Skir.Rpc_error.create Skir.Unavailable (Printexc.to_string exn))))

(** Invoke a unary RPC with optional opt-in retry policy. *)
let invoke_remote ?(options = default_call_options) (c : t)
    (m : ('req, 'resp) Skir.Method.t) (req : 'req) :
    ('resp, Skir.Rpc_error.t) result =
  let rp_opt =
    match options.retry_policy with Some _ as r -> r | None -> c.retry_policy
  in
  match rp_opt with
  | None -> invoke_unary_once c ~opts:options m req
  | Some rp ->
    let max_attempts = max 1 rp.max_attempts in
    let rec loop attempt backoff_ms =
      match invoke_unary_once c ~opts:options m req with
      | Ok _ as ok -> ok
      | Error err ->
        if
          attempt >= max_attempts
          || not (List.mem err.code rp.retryable_codes)
        then Error err
        else
          let jitter_factor =
            1.0 +. ((Random.float 2.0 -. 1.0) *. rp.jitter)
          in
          let sleep_ms =
            max 1 (int_of_float (float_of_int backoff_ms *. jitter_factor))
          in
          Thread.delay (float_of_int sleep_ms /. 1000.0);
          let next_backoff =
            min rp.max_backoff_ms
              (int_of_float (float_of_int backoff_ms *. rp.backoff_multiplier))
          in
          loop (attempt + 1) next_backoff
    in
    loop 1 (max 1 rp.initial_backoff_ms)

(** Invoke a response-streaming RPC. Call [stream.cancel ()] to send
    [RST_STREAM(CANCEL)] when exiting early. *)
let invoke_response_stream ?(options = default_call_options) (c : t)
    (m : ('req, 'resp) Skir.Response_streaming_method.t) (req : 'req) :
    ('resp response_stream, Skir.Rpc_error.t) result =
  let meta = Skir.Any_method.of_response_streaming_method m in
  match open_framed_stream c ~meta ~opts:options with
  | Error e -> Error e
  | Ok (sess, st, req_codec, _) -> (
    let req_json = Skir.to_dense_json_code m.request_serializer req in
    match
      Framing.encode_message_frame ~codec:req_codec
        ~min_compression_bytes:c.min_compression_bytes
        ~max_send_message_bytes:c.max_send_message_bytes req_json
    with
    | Error err ->
      (try
         Http2.send_raw sess.writer
           (Http2.encode_rst_stream ~stream_id:st.stream_id
              ~error_code:Http2.err_cancel)
       with _ -> ());
      Error err
    | Ok frame -> (
      try
        Http2.send_data sess.writer ~stream_id:st.stream_id ~end_stream:true
          frame;
        Ok
          (make_response_stream c ~sess ~st ~ser:m.response_serializer
             ~opts:options)
      with exn ->
        Error (Skir.Rpc_error.create Skir.Unavailable (Printexc.to_string exn))))

(** Open a push-based request-streaming call ([write], [end_write], [response],
    [cancel]). *)
let open_client_stream ?(options = default_call_options) (c : t)
    (m : ('req, 'resp) Skir.Request_streaming_method.t) :
    (('req, 'resp) client_writable_call, Skir.Rpc_error.t) result =
  let meta = Skir.Any_method.of_request_streaming_method m in
  match open_framed_stream c ~meta ~opts:options with
  | Error e -> Error e
  | Ok (sess, st, req_codec, _) ->
    let rs =
      make_response_stream c ~sess ~st ~ser:m.response_serializer ~opts:options
    in
    let write_ended = ref false in
    let write (req : 'req) =
      if !write_ended then
        Error
          (Skir.Rpc_error.create Skir.Failed_precondition
             "Cannot write after end_write")
      else
        let req_json = Skir.to_dense_json_code m.request_serializer req in
        match
          Framing.encode_message_frame ~codec:req_codec
            ~min_compression_bytes:c.min_compression_bytes
            ~max_send_message_bytes:c.max_send_message_bytes req_json
        with
        | Error err -> Error err
        | Ok frame -> (
          try
            Http2.send_data sess.writer ~stream_id:st.stream_id
              ~end_stream:false frame;
            Ok ()
          with exn ->
            Error
              (Skir.Rpc_error.create Skir.Unavailable (Printexc.to_string exn)))
    in
    let end_write () =
      if not !write_ended then (
        write_ended := true;
        try
          Http2.send_data sess.writer ~stream_id:st.stream_id ~end_stream:true
            ""
        with _ -> ())
    in
    let response () =
      end_write ();
      match rs.next () with
      | Error err -> Error err
      | Ok None ->
        Error
          (Skir.Rpc_error.create ~headers:(rs.headers ())
             ~trailers:(rs.trailers ()) Skir.Data_loss
             "Request-streaming RPC ended without a response message")
      | Ok (Some resp) -> (
        match rs.next () with
        | Error err -> Error err
        | Ok _ -> Ok resp)
    in
    Ok
      {
        write;
        end_write;
        response;
        headers = rs.headers;
        trailers = rs.trailers;
        cancel = rs.cancel;
      }

(** Invoke a request-streaming RPC from a ['req Seq.t]. *)
let invoke_request_stream ?(options = default_call_options) (c : t)
    (m : ('req, 'resp) Skir.Request_streaming_method.t) (reqs : 'req Seq.t) :
    ('resp, Skir.Rpc_error.t) result =
  match open_client_stream ~options c m with
  | Error e -> Error e
  | Ok call ->
    let rec send_all seq =
      match seq () with
      | Seq.Nil ->
        call.end_write ();
        call.response ()
      | Seq.Cons (x, rest) -> (
        match call.write x with
        | Error err ->
          call.cancel ();
          Error err
        | Ok () -> send_all rest)
    in
    send_all reqs

(** Open a full-duplex bidirectional streaming call ([write], [end_write],
    [next], [cancel]). *)
let open_bidi_stream ?(options = default_call_options) (c : t)
    (m : ('req, 'resp) Skir.Bidi_streaming_method.t) :
    (('req, 'resp) bidi_duplex_call, Skir.Rpc_error.t) result =
  let meta = Skir.Any_method.of_bidi_streaming_method m in
  match open_framed_stream c ~meta ~opts:options with
  | Error e -> Error e
  | Ok (sess, st, req_codec, _) ->
    let rs =
      make_response_stream c ~sess ~st ~ser:m.response_serializer ~opts:options
    in
    let write_ended = ref false in
    let write (req : 'req) =
      if !write_ended then
        Error
          (Skir.Rpc_error.create Skir.Failed_precondition
             "Cannot write after end_write")
      else
        let req_json = Skir.to_dense_json_code m.request_serializer req in
        match
          Framing.encode_message_frame ~codec:req_codec
            ~min_compression_bytes:c.min_compression_bytes
            ~max_send_message_bytes:c.max_send_message_bytes req_json
        with
        | Error err -> Error err
        | Ok frame -> (
          try
            Http2.send_data sess.writer ~stream_id:st.stream_id
              ~end_stream:false frame;
            Ok ()
          with exn ->
            Error
              (Skir.Rpc_error.create Skir.Unavailable (Printexc.to_string exn)))
    in
    let end_write () =
      if not !write_ended then (
        write_ended := true;
        try
          Http2.send_data sess.writer ~stream_id:st.stream_id ~end_stream:true
            ""
        with _ -> ())
    in
    Ok
      {
        write;
        end_write;
        next = rs.next;
        headers = rs.headers;
        trailers = rs.trailers;
        cancel = rs.cancel;
      }

(** Check the server's health status using built-in [skir.health.Check] (-1). *)
let check_health ?(options = default_call_options) ?(service = "") (c : t) :
    (Health.serving_status, Skir.Rpc_error.t) result =
  match invoke_remote ~options c Health.health_check_method service with
  | Ok s -> Ok (Health.serving_status_of_string s)
  | Error e -> Error e

(** Watch the server's health status stream using built-in [skir.health.Watch]
    (-2). *)
let watch_health ?(options = default_call_options) ?(service = "") (c : t) :
    (Health.serving_status response_stream, Skir.Rpc_error.t) result =
  match invoke_response_stream ~options c Health.health_watch_method service with
  | Error e -> Error e
  | Ok raw_st ->
    Ok
      {
        next =
          (fun () ->
            match raw_st.next () with
            | Error e -> Error e
            | Ok None -> Ok None
            | Ok (Some s) -> Ok (Some (Health.serving_status_of_string s)));
        cancel = raw_st.cancel;
        headers = raw_st.headers;
        trailers = raw_st.trailers;
      }
