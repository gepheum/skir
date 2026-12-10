(** Standalone single-port HTTP/2 ([h2] TLS/mTLS ALPN and cleartext [h2c]
    prior-knowledge) + HTTP/1.1 SkirRPC server.

    [Rpc_server] is an unconditional wire superset of {!Skir.Service}: it serves
    all 4 framed SkirRPC streaming modes ([application/skir]), HTTP/1.1 chunked
    streaming for browser [WebStreamingRpcClient], simple HTTP/1.1 unary RPCs
    ([POST] and [GET] query-string), [?list] reflection, interactive [?studio],
    CORS preflight, and built-in health checking ([skir.health.Check],
    [skir.health.Watch], and [GET /healthz]). *)

type server_address = {
  host : string;
  port : int;
  url : string;
}

type server_error_info = {
  error : exn;
  method_name : string;
  method_number : int64;
  request_headers : Skir.Headers.t;
}

type 'auth server_call_context = {
  auth : 'auth;
  request_headers : Skir.Headers.t;
  response_headers : Skir.Headers.Builder.builder;
  response_trailers : Skir.Headers.Builder.builder;
  deadline_epoch_ms : int64 option;
  client_cert_subject : string option;
  cancel_mu : Mutex.t;
  mutable cancelled : bool;
  mutable cancel_reason : Skir.rpc_error_code option;
  mutable cancel_callbacks : (unit -> unit) list;
  flush_fn : unit -> unit;
}

let is_cancelled (ctx : 'auth server_call_context) : bool =
  Mutex.lock ctx.cancel_mu;
  let c = ctx.cancelled in
  Mutex.unlock ctx.cancel_mu;
  c

let cancel_reason (ctx : 'auth server_call_context) : Skir.rpc_error_code option =
  Mutex.lock ctx.cancel_mu;
  let r = ctx.cancel_reason in
  Mutex.unlock ctx.cancel_mu;
  r

let on_cancel (ctx : 'auth server_call_context) (cb : unit -> unit) : unit =
  Mutex.lock ctx.cancel_mu;
  if ctx.cancelled then (
    Mutex.unlock ctx.cancel_mu;
    try cb () with _ -> ())
  else (
    ctx.cancel_callbacks <- cb :: ctx.cancel_callbacks;
    Mutex.unlock ctx.cancel_mu)

let trigger_cancel (ctx : 'auth server_call_context)
    (reason : Skir.rpc_error_code) : unit =
  Mutex.lock ctx.cancel_mu;
  if ctx.cancelled then Mutex.unlock ctx.cancel_mu
  else (
    ctx.cancelled <- true;
    ctx.cancel_reason <- Some reason;
    let cbs = ctx.cancel_callbacks in
    ctx.cancel_callbacks <- [];
    Mutex.unlock ctx.cancel_mu;
    List.iter (fun cb -> try cb () with _ -> ()) cbs)

let flush_response_headers (ctx : 'auth server_call_context) : unit =
  ctx.flush_fn ()

type 'auth server_intercept_call = {
  method_ : Skir.Any_method.t;
  ctx : 'auth server_call_context;
}

type 'auth server_interceptor =
  'auth server_intercept_call -> (unit -> unit) -> unit

(** Pull-based inbound request stream reader for request-streaming and
    bidirectional-streaming handlers. *)
type 'a stream_reader = {
  next : unit -> 'a option;
}

let stream_reader_to_seq (r : 'a stream_reader) : 'a Seq.t =
  let rec aux () =
    match r.next () with
    | None -> Seq.Nil
    | Some x -> Seq.Cons (x, aux)
  in
  aux

let stream_reader_iter (f : 'a -> unit) (r : 'a stream_reader) : unit =
  let rec loop () =
    match r.next () with
    | None -> ()
    | Some x ->
      f x;
      loop ()
  in
  loop ()

(** Push-based outbound stream writer used with {!using_stream_writer}. *)
type 'a stream_writer = {
  write : 'a -> unit;
}

(** Adapter turning an imperative push-writer handler
    [(req_or_reqs, writer, ctx) -> unit] into a ['resp Seq.t] streaming handler.

    Example:
    {[
      Rpc_server.add_response_streaming_method server watch_method
        (Rpc_server.using_stream_writer (fun req writer ctx ->
           writer.write (make_event req);
           ...))
    ]} *)
let using_stream_writer
    (fn : 'a -> 'resp stream_writer -> 'auth server_call_context -> unit) :
    'a -> 'auth server_call_context -> 'resp Seq.t =
 fun input ctx ->
  let mu = Mutex.create () in
  let cond = Condition.create () in
  let q : [ `Item of 'resp | `End | `Exn of exn ] Queue.t = Queue.create () in
  let writer =
    {
      write =
        (fun item ->
          Mutex.lock mu;
          Queue.push (`Item item) q;
          Condition.signal cond;
          Mutex.unlock mu);
    }
  in
  ignore
    (Thread.create
       (fun () ->
         try
           fn input writer ctx;
           Mutex.lock mu;
           Queue.push `End q;
           Condition.signal cond;
           Mutex.unlock mu
         with exn ->
           Mutex.lock mu;
           Queue.push (`Exn exn) q;
           Condition.signal cond;
           Mutex.unlock mu)
       ());
  let rec seq () =
    Mutex.lock mu;
    while Queue.is_empty q do
      Condition.wait cond mu
    done;
    let ev = Queue.pop q in
    Mutex.unlock mu;
    match ev with
    | `Item x -> Seq.Cons (x, seq)
    | `End -> Seq.Nil
    | `Exn exn -> raise exn
  in
  seq

(* Thread-safe inbound raw-bytes queue for an HTTP/2 or HTTP/1.1 stream *)
type inbound_channel = {
  in_mu : Mutex.t;
  in_cond : Condition.t;
  in_chunks : string Queue.t;
  mutable in_eof : bool;
  mutable in_error : Skir.Rpc_error.t option;
}

let create_inbound_channel () =
  {
    in_mu = Mutex.create ();
    in_cond = Condition.create ();
    in_chunks = Queue.create ();
    in_eof = false;
    in_error = None;
  }

let inbound_push (ch : inbound_channel) (chunk : string) =
  Mutex.lock ch.in_mu;
  if (not ch.in_eof) && chunk <> "" then Queue.push chunk ch.in_chunks;
  Condition.broadcast ch.in_cond;
  Mutex.unlock ch.in_mu

let inbound_eof (ch : inbound_channel) =
  Mutex.lock ch.in_mu;
  ch.in_eof <- true;
  Condition.broadcast ch.in_cond;
  Mutex.unlock ch.in_mu

let inbound_fail (ch : inbound_channel) (err : Skir.Rpc_error.t) =
  Mutex.lock ch.in_mu;
  if ch.in_error = None then ch.in_error <- Some err;
  ch.in_eof <- true;
  Condition.broadcast ch.in_cond;
  Mutex.unlock ch.in_mu

let make_framed_reader ~(ch : inbound_channel) ~(codec : Compression.codec)
    ~(max_receive_message_bytes : int) ~(policy : Skir.unrecognized_values)
    ~(max_nesting_depth : int) ~(ser : 'req Skir.serializer) :
    'req stream_reader =
  let decoder = Framing.Decoder.create ~max_receive_message_bytes () in
  let pending : Framing.frame Queue.t = Queue.create () in
  let rec next () =
    if not (Queue.is_empty pending) then
      let f = Queue.pop pending in
      match
        Framing.decode_frame_payload ~codec ~max_receive_message_bytes f
      with
      | Error err -> raise (Skir.Rpc_error.Rpc_exn err)
      | Ok payload -> (
        match
          Skir.from_bytes ~unrecognized_values:policy ~max_nesting_depth ser
            payload
        with
        | Ok v -> Some v
        | Error msg ->
          Skir.Rpc_error.raise_error Skir.Invalid_argument
            ("Failed to decode request message: " ^ msg))
    else (
      Mutex.lock ch.in_mu;
      while Queue.is_empty ch.in_chunks && (not ch.in_eof) do
        Condition.wait ch.in_cond ch.in_mu
      done;
      let err_opt = ch.in_error in
      let chunk_opt =
        if Queue.is_empty ch.in_chunks then None
        else Some (Queue.pop ch.in_chunks)
      in
      let eof = ch.in_eof in
      Mutex.unlock ch.in_mu;
      match err_opt with
      | Some err -> raise (Skir.Rpc_error.Rpc_exn err)
      | None -> (
        match chunk_opt with
        | Some chunk -> (
          match Framing.Decoder.push decoder chunk with
          | Error err -> raise (Skir.Rpc_error.Rpc_exn err)
          | Ok frames ->
            List.iter (fun f -> Queue.push f pending) frames;
            next ())
        | None when eof -> (
          match Framing.Decoder.finish decoder with
          | Ok () -> None
          | Error err -> raise (Skir.Rpc_error.Rpc_exn err))
        | None -> next ()))
  in
  { next }

type simple_request_input =
  | Simple_json_val of Skir.Json.t
  | Simple_json_code of string

type 'auth registered_method = {
  meta : Skir.Any_method.t;
  is_health : bool;
  (* Framed invocation: reads from inbound_channel, writes raw SkirRPC frames via send_frame *)
  invoke_framed :
    'auth server_call_context ->
    inbound_channel ->
    req_codec:Compression.codec ->
    resp_codec:Compression.codec ->
    send_frame:(string -> unit) ->
    unit;
  (* Simple HTTP/1.1 unary invocation, if unary *)
  invoke_simple :
    (simple_request_input ->
    bool ->
    Skir.unrecognized_values ->
    int ->
    'auth server_call_context ->
    string)
    option;
}

type active_h2_session = {
  h2_id : int;
  send_goaway : unit -> unit;
  force_close : unit -> unit;
}

type 'auth t = {
  base_path : string;
  auth_extractor : Skir.Headers.t -> 'auth;
  keep_unrecognized_values : bool;
      (** Whether to preserve unrecognized fields when deserializing requests.
          Defaults to [false].

          **WARNING:** Only enable this for data from trusted sources. Malicious
          actors could inject fields with IDs not yet defined in your schema. If
          you preserve this data and later define those IDs in a future schema
          version, the injected data could be deserialized as valid fields,
          leading to security vulnerabilities or data corruption. *)
  max_nesting_depth : int;
      (** Maximum allowed container nesting depth when deserializing incoming
          request payloads (both Skir binary and JSON).

          Setting a non-negative limit protects the server from
          denial-of-service attacks (such as stack overflow) caused by
          maliciously crafted, deeply nested payloads. Requests exceeding this
          limit are rejected with [Invalid_argument] (framed) or HTTP 400
          (HTTP/1.1 unary) before recursive parsing occurs.

          Negative values disable the check. Defaults to [-1]. *)
  response_compression : string;
  min_compression_bytes : int;
  max_receive_message_bytes : int;
  max_send_message_bytes : int;
  max_concurrent_streams : int;
  max_rapid_resets : int;
  header_read_timeout_ms : int;
  idle_timeout_ms : int;
  codecs : Compression.Registry.t;
  enable_cors : bool;
  enable_health_service : bool;
  can_send_unknown_error_message : bool;
  can_send_unknown_error_message_fn : (server_error_info -> bool) option;
  error_logger : (server_error_info -> unit) option;
  interceptors : 'auth server_interceptor list;
  studio_app_js_url : string;
  expose_schema : bool;
  tls_ctx : Tls_transport.ssl_ctx option;
  by_number : (int64, 'auth registered_method) Hashtbl.t;
  by_name : (string, 'auth registered_method list) Hashtbl.t;
  mutable method_list : 'auth registered_method list;
  (* Health service state *)
  health_mu : Mutex.t;
  health_cond : Condition.t;
  health_statuses : (string, Health.serving_status) Hashtbl.t;
  (* Server lifecycle *)
  state_mu : Mutex.t;
  state_cond : Condition.t;
  mutable listen_sock : Unix.file_descr option;
  mutable accept_thread : Thread.t option;
  mutable stopping : bool;
  mutable in_flight : int;
  mutable next_session_id : int;
  sessions : (int, active_h2_session) Hashtbl.t;
  active_fds : (int, Tls_transport.t) Hashtbl.t;
}

let normalize_base_path bp =
  let s = String.trim bp in
  if s = "" || s = "/" then ""
  else
    let s = if s.[0] = '/' then s else "/" ^ s in
    if s.[String.length s - 1] = '/' then String.sub s 0 (String.length s - 1)
    else s

let default_studio_url = Skir.Service.default_studio_url
let default_max_concurrent_streams = 256
let default_header_read_timeout_ms = 30_000
let default_idle_timeout_ms = 60_000
let max_http1_header_bytes = 65_536

let register_method (s : 'auth t) (rm : 'auth registered_method) =
  Hashtbl.replace s.by_number rm.meta.number rm;
  let existing =
    match Hashtbl.find_opt s.by_name rm.meta.name with
    | Some l -> l
    | None -> []
  in
  Hashtbl.replace s.by_name rm.meta.name (existing @ [ rm ]);
  s.method_list <- s.method_list @ [ rm ]

let set_health_status (s : 'auth t) ~(service : string)
    (status : Health.serving_status) : unit =
  Mutex.lock s.health_mu;
  Hashtbl.replace s.health_statuses service status;
  Condition.broadcast s.health_cond;
  Mutex.unlock s.health_mu

let get_health_status (s : 'auth t) ~(service : string) :
    Health.serving_status option =
  Mutex.lock s.health_mu;
  let res = Hashtbl.find_opt s.health_statuses service in
  Mutex.unlock s.health_mu;
  res

let make_server ~auth_extractor ?(base_path = "")
    ?(keep_unrecognized_values = false) ?(max_nesting_depth = 128)
    ?(response_compression = "identity")
    ?(min_compression_bytes = Compression.default_min_compression_bytes)
    ?(max_receive_message_bytes = Compression.default_max_message_bytes)
    ?(max_send_message_bytes = Compression.default_max_message_bytes)
    ?(max_concurrent_streams = default_max_concurrent_streams)
    ?max_rapid_resets
    ?(header_read_timeout_ms = default_header_read_timeout_ms)
    ?(idle_timeout_ms = default_idle_timeout_ms)
    ?(custom_codecs = []) ?(enable_cors = true) ?(enable_health_service = true)
    ?(can_send_unknown_error_message = false)
    ?can_send_unknown_error_message_fn ?error_logger ?(interceptors = [])
    ?(studio_app_js_url = default_studio_url) ?(expose_schema = true) ?tls () :
    'auth t =
  let max_concurrent_streams = max 1 max_concurrent_streams in
  let max_rapid_resets =
    match max_rapid_resets with
    | Some n -> max 1 n
    | None -> max (max_concurrent_streams * 2) 100
  in
  let tls_ctx = Option.map Tls_transport.create_server_ctx tls in
  let health_statuses = Hashtbl.create 8 in
  Hashtbl.replace health_statuses "" Health.Serving;
  let s =
    {
      base_path = normalize_base_path base_path;
      auth_extractor;
      keep_unrecognized_values;
      max_nesting_depth;
      response_compression;
      min_compression_bytes;
      max_receive_message_bytes;
      max_send_message_bytes;
      max_concurrent_streams;
      max_rapid_resets;
      header_read_timeout_ms;
      idle_timeout_ms;
      codecs = Compression.Registry.create ~custom_codecs ();
      enable_cors;
      enable_health_service;
      can_send_unknown_error_message;
      can_send_unknown_error_message_fn;
      error_logger;
      interceptors;
      studio_app_js_url;
      expose_schema;
      tls_ctx;
      by_number = Hashtbl.create 16;
      by_name = Hashtbl.create 16;
      method_list = [];
      health_mu = Mutex.create ();
      health_cond = Condition.create ();
      health_statuses;
      state_mu = Mutex.create ();
      state_cond = Condition.create ();
      listen_sock = None;
      accept_thread = None;
      stopping = false;
      in_flight = 0;
      next_session_id = 1;
      sessions = Hashtbl.create 16;
      active_fds = Hashtbl.create 16;
    }
  in
  if enable_health_service then (
    (* Register built-in skir.health.Check (-1) *)
    let check_m = Health.health_check_method in
    let check_meta = Skir.Any_method.of_method check_m in
    let invoke_check_framed ctx ch ~req_codec ~resp_codec ~send_frame =
      let reader =
        make_framed_reader ~ch ~codec:req_codec
          ~max_receive_message_bytes:s.max_receive_message_bytes
          ~policy:Skir.Drop ~max_nesting_depth:s.max_nesting_depth
          ~ser:check_m.request_serializer
      in
      let service_name =
        match reader.next () with Some n -> n | None -> ""
      in
      let status_str =
        match get_health_status s ~service:service_name with
        | Some st -> Health.serving_status_to_string st
        | None ->
          Skir.Rpc_error.raise_error Skir.Not_found
            (Printf.sprintf "Unknown health service: %S" service_name)
      in
      ignore ctx;
      let resp_bytes =
        Skir.to_bytes check_m.response_serializer status_str
      in
      match
        Framing.encode_message_frame ~codec:resp_codec
          ~min_compression_bytes:s.min_compression_bytes
          ~max_send_message_bytes:s.max_send_message_bytes resp_bytes
      with
      | Ok frame -> send_frame frame
      | Error err -> raise (Skir.Rpc_error.Rpc_exn err)
    in
    register_method s
      {
        meta = check_meta;
        is_health = true;
        invoke_framed = invoke_check_framed;
        invoke_simple = None;
      };
    (* Register built-in skir.health.Watch (-2) *)
    let watch_m = Health.health_watch_method in
    let watch_meta = Skir.Any_method.of_response_streaming_method watch_m in
    let invoke_watch_framed ctx ch ~req_codec ~resp_codec ~send_frame =
      let reader =
        make_framed_reader ~ch ~codec:req_codec
          ~max_receive_message_bytes:s.max_receive_message_bytes
          ~policy:Skir.Drop ~max_nesting_depth:s.max_nesting_depth
          ~ser:watch_m.request_serializer
      in
      let service_name =
        match reader.next () with Some n -> n | None -> ""
      in
      on_cancel ctx (fun () ->
          Mutex.lock s.health_mu;
          Condition.broadcast s.health_cond;
          Mutex.unlock s.health_mu);
      let current_status () =
        match Hashtbl.find_opt s.health_statuses service_name with
        | Some st -> st
        | None -> Health.Service_unknown
      in
      let emit st =
        let resp_bytes =
          Skir.to_bytes watch_m.response_serializer
            (Health.serving_status_to_string st)
        in
        match
          Framing.encode_message_frame ~codec:resp_codec
            ~min_compression_bytes:s.min_compression_bytes
            ~max_send_message_bytes:s.max_send_message_bytes resp_bytes
        with
        | Ok frame -> send_frame frame
        | Error err -> raise (Skir.Rpc_error.Rpc_exn err)
      in
      Mutex.lock s.health_mu;
      let last = ref (current_status ()) in
      Mutex.unlock s.health_mu;
      emit !last;
      let rec watch_loop () =
        if not (is_cancelled ctx) then (
          Mutex.lock s.health_mu;
          while (not (is_cancelled ctx)) && current_status () = !last do
            Condition.wait s.health_cond s.health_mu
          done;
          let next_st = current_status () in
          Mutex.unlock s.health_mu;
          if not (is_cancelled ctx) then (
            last := next_st;
            emit next_st;
            watch_loop ()))
      in
      watch_loop ()
    in
    register_method s
      {
        meta = watch_meta;
        is_health = true;
        invoke_framed = invoke_watch_framed;
        invoke_simple = None;
      });
  s

(** Create a standalone {!Rpc_server.t} with no custom auth metadata ([unit]).

    @param keep_unrecognized_values Whether to preserve unrecognized fields
      when deserializing requests. Defaults to [false].
      **WARNING:** Only enable this for data from trusted sources. Malicious
      actors could inject fields with IDs not yet defined in your schema. If
      you preserve this data and later define those IDs in a future schema
      version, the injected data could be deserialized as valid fields,
    @param max_nesting_depth Maximum allowed container nesting depth when
      deserializing incoming request payloads (both Skir binary and JSON).
      Setting a non-negative limit protects against denial-of-service attacks
      caused by deeply nested payloads. Negative values disable the check.
      Defaults to [128].
    @param studio_app_js_url URL to the JavaScript file for the Skir Studio
      app. Only used when [expose_schema] is [true] (the default).
    @param expose_schema Whether to expose the service's method signatures and
      schema via the [?list] reflection endpoint and the [?studio] (or empty
      query) Skir Studio web UI. When [false], requests to [?list], [?studio],
      or an empty query return HTTP 404 (["not found"]), while normal RPC calls
      continue to work. Defaults to [true]. *)
let create ?base_path ?keep_unrecognized_values ?max_nesting_depth
    ?response_compression ?min_compression_bytes ?max_receive_message_bytes
    ?max_send_message_bytes ?max_concurrent_streams ?max_rapid_resets
    ?header_read_timeout_ms ?idle_timeout_ms ?custom_codecs ?enable_cors
    ?enable_health_service ?can_send_unknown_error_message
    ?can_send_unknown_error_message_fn ?error_logger ?interceptors
    ?studio_app_js_url ?expose_schema ?tls () : unit t =
  make_server ~auth_extractor:(fun _ -> ()) ?base_path ?keep_unrecognized_values
    ?max_nesting_depth ?response_compression ?min_compression_bytes
    ?max_receive_message_bytes ?max_send_message_bytes ?max_concurrent_streams
    ?max_rapid_resets ?header_read_timeout_ms ?idle_timeout_ms ?custom_codecs
    ?enable_cors ?enable_health_service ?can_send_unknown_error_message
    ?can_send_unknown_error_message_fn ?error_logger ?interceptors
    ?studio_app_js_url ?expose_schema ?tls ()

(** Create a standalone {!Rpc_server.t} with a custom [~auth_extractor].

    @param keep_unrecognized_values Whether to preserve unrecognized fields
      when deserializing requests. Defaults to [false].
      **WARNING:** Only enable this for data from trusted sources. Malicious
      actors could inject fields with IDs not yet defined in your schema. If
      you preserve this data and later define those IDs in a future schema
      version, the injected data could be deserialized as valid fields,
      leading to security vulnerabilities or data corruption.
    @param max_nesting_depth Maximum allowed container nesting depth when
      deserializing incoming request payloads (both Skir binary and JSON).
      Setting a non-negative limit protects against denial-of-service attacks
      caused by deeply nested payloads. Negative values disable the check.
      Defaults to [128].
    @param studio_app_js_url URL to the JavaScript file for the Skir Studio
      app. Only used when [expose_schema] is [true] (the default).
    @param expose_schema Whether to expose the service's method signatures and
      schema via the [?list] reflection endpoint and the [?studio] (or empty
      query) Skir Studio web UI. When [false], requests to [?list], [?studio],
      or an empty query return HTTP 404 (["not found"]), while normal RPC calls
      continue to work. Defaults to [true]. *)
let create_with_auth ~auth_extractor ?base_path ?keep_unrecognized_values
    ?max_nesting_depth ?response_compression ?min_compression_bytes
    ?max_receive_message_bytes ?max_send_message_bytes ?max_concurrent_streams
    ?max_rapid_resets ?header_read_timeout_ms ?idle_timeout_ms ?custom_codecs
    ?enable_cors ?enable_health_service ?can_send_unknown_error_message
    ?can_send_unknown_error_message_fn ?error_logger ?interceptors
    ?studio_app_js_url ?expose_schema ?tls () : 'auth t =
  make_server ~auth_extractor ?base_path ?keep_unrecognized_values
    ?max_nesting_depth ?response_compression ?min_compression_bytes
    ?max_receive_message_bytes ?max_send_message_bytes ?max_concurrent_streams
    ?max_rapid_resets ?header_read_timeout_ms ?idle_timeout_ms ?custom_codecs
    ?enable_cors ?enable_health_service ?can_send_unknown_error_message
    ?can_send_unknown_error_message_fn ?error_logger ?interceptors
    ?studio_app_js_url ?expose_schema ?tls ()

let run_with_interceptors (s : 'auth t) (meta : Skir.Any_method.t)
    (ctx : 'auth server_call_context) (core : unit -> unit) : unit =
  let call = { method_ = meta; ctx } in
  let rec chain = function
    | [] -> core ()
    | ic :: rest -> ic call (fun () -> chain rest)
  in
  chain s.interceptors

let policy_of (s : 'auth t) =
  if s.keep_unrecognized_values then Skir.Keep else Skir.Drop

let add_method (s : 'auth t) (m : ('req, 'resp) Skir.Method.t)
    (handler : 'req -> 'auth server_call_context -> 'resp) : unit =
  let meta = Skir.Any_method.of_method m in
  let invoke_framed ctx ch ~req_codec ~resp_codec ~send_frame =
    let reader =
      make_framed_reader ~ch ~codec:req_codec
        ~max_receive_message_bytes:s.max_receive_message_bytes
        ~policy:(policy_of s) ~max_nesting_depth:s.max_nesting_depth
        ~ser:m.request_serializer
    in
    let req =
      match reader.next () with
      | Some r -> r
      | None ->
        Skir.Rpc_error.raise_error Skir.Invalid_argument
          "Missing request message for unary RPC"
    in
    run_with_interceptors s meta ctx (fun () ->
        let resp = handler req ctx in
        let resp_bytes = Skir.to_bytes m.response_serializer resp in
        match
          Framing.encode_message_frame ~codec:resp_codec
            ~min_compression_bytes:s.min_compression_bytes
            ~max_send_message_bytes:s.max_send_message_bytes resp_bytes
        with
        | Ok frame -> send_frame frame
        | Error err -> raise (Skir.Rpc_error.Rpc_exn err))
  in
  let invoke_simple req_input readable policy max_nesting_depth ctx =
    let decoded =
      match req_input with
      | Simple_json_val req_json ->
        Skir.from_json ~unrecognized_values:policy m.request_serializer req_json
      | Simple_json_code code ->
        Skir.from_json_code ~unrecognized_values:policy ~max_nesting_depth
          m.request_serializer code
    in
    match decoded with
    | Error msg ->
      Skir.Rpc_error.raise_error Skir.Invalid_argument
        ("bad request: can't parse request JSON: " ^ msg)
    | Ok req ->
      let resp_ref = ref None in
      run_with_interceptors s meta ctx (fun () ->
          resp_ref := Some (handler req ctx));
      let resp = Option.get !resp_ref in
      Skir.to_json_code ~readable m.response_serializer resp
  in
  register_method s
    { meta; is_health = false; invoke_framed; invoke_simple = Some invoke_simple }

let add_response_streaming_method (s : 'auth t)
    (m : ('req, 'resp) Skir.Response_streaming_method.t)
    (handler : 'req -> 'auth server_call_context -> 'resp Seq.t) : unit =
  let meta = Skir.Any_method.of_response_streaming_method m in
  let invoke_framed ctx ch ~req_codec ~resp_codec ~send_frame =
    let reader =
      make_framed_reader ~ch ~codec:req_codec
        ~max_receive_message_bytes:s.max_receive_message_bytes
        ~policy:(policy_of s) ~max_nesting_depth:s.max_nesting_depth
        ~ser:m.request_serializer
    in
    let req =
      match reader.next () with
      | Some r -> r
      | None ->
        Skir.Rpc_error.raise_error Skir.Invalid_argument
          "Missing request message for response-streaming RPC"
    in
    run_with_interceptors s meta ctx (fun () ->
        let seq = handler req ctx in
        Seq.iter
          (fun item ->
            if is_cancelled ctx then
              let code =
                Option.value ~default:Skir.Cancelled (cancel_reason ctx)
              in
              Skir.Rpc_error.raise_error code "Stream cancelled"
            else
              let resp_bytes = Skir.to_bytes m.response_serializer item in
              match
                Framing.encode_message_frame ~codec:resp_codec
                  ~min_compression_bytes:s.min_compression_bytes
                  ~max_send_message_bytes:s.max_send_message_bytes resp_bytes
              with
              | Ok frame -> send_frame frame
              | Error err -> raise (Skir.Rpc_error.Rpc_exn err))
          seq)
  in
  register_method s
    { meta; is_health = false; invoke_framed; invoke_simple = None }

let add_request_streaming_method (s : 'auth t)
    (m : ('req, 'resp) Skir.Request_streaming_method.t)
    (handler : 'req stream_reader -> 'auth server_call_context -> 'resp) : unit
    =
  let meta = Skir.Any_method.of_request_streaming_method m in
  let invoke_framed ctx ch ~req_codec ~resp_codec ~send_frame =
    let reader =
      make_framed_reader ~ch ~codec:req_codec
        ~max_receive_message_bytes:s.max_receive_message_bytes
        ~policy:(policy_of s) ~max_nesting_depth:s.max_nesting_depth
        ~ser:m.request_serializer
    in
    run_with_interceptors s meta ctx (fun () ->
        let resp = handler reader ctx in
        let resp_bytes = Skir.to_bytes m.response_serializer resp in
        match
          Framing.encode_message_frame ~codec:resp_codec
            ~min_compression_bytes:s.min_compression_bytes
            ~max_send_message_bytes:s.max_send_message_bytes resp_bytes
        with
        | Ok frame -> send_frame frame
        | Error err -> raise (Skir.Rpc_error.Rpc_exn err))
  in
  register_method s
    { meta; is_health = false; invoke_framed; invoke_simple = None }

let add_bidi_streaming_method (s : 'auth t)
    (m : ('req, 'resp) Skir.Bidi_streaming_method.t)
    (handler : 'req stream_reader -> 'auth server_call_context -> 'resp Seq.t) :
    unit =
  let meta = Skir.Any_method.of_bidi_streaming_method m in
  let invoke_framed ctx ch ~req_codec ~resp_codec ~send_frame =
    let reader =
      make_framed_reader ~ch ~codec:req_codec
        ~max_receive_message_bytes:s.max_receive_message_bytes
        ~policy:(policy_of s) ~max_nesting_depth:s.max_nesting_depth
        ~ser:m.request_serializer
    in
    run_with_interceptors s meta ctx (fun () ->
        let seq = handler reader ctx in
        Seq.iter
          (fun item ->
            if is_cancelled ctx then
              let code =
                Option.value ~default:Skir.Cancelled (cancel_reason ctx)
              in
              Skir.Rpc_error.raise_error code "Stream cancelled"
            else
              let resp_bytes = Skir.to_bytes m.response_serializer item in
              match
                Framing.encode_message_frame ~codec:resp_codec
                  ~min_compression_bytes:s.min_compression_bytes
                  ~max_send_message_bytes:s.max_send_message_bytes resp_bytes
              with
              | Ok frame -> send_frame frame
              | Error err -> raise (Skir.Rpc_error.Rpc_exn err))
          seq)
  in
  register_method s
    { meta; is_health = false; invoke_framed; invoke_simple = None }

(* URL helpers *)
let percent_decode s =
  let len = String.length s in
  let buf = Buffer.create len in
  let hex_val c =
    match c with
    | '0' .. '9' -> Some (Char.code c - Char.code '0')
    | 'a' .. 'f' -> Some (Char.code c - Char.code 'a' + 10)
    | 'A' .. 'F' -> Some (Char.code c - Char.code 'A' + 10)
    | _ -> None
  in
  let i = ref 0 in
  while !i < len do
    if s.[!i] = '%' && !i + 2 < len then
      match (hex_val s.[!i + 1], hex_val s.[!i + 2]) with
      | Some h1, Some h2 ->
        Buffer.add_char buf (Char.chr ((h1 lsl 4) lor h2));
        i := !i + 3
      | _ ->
        Buffer.add_char buf s.[!i];
        incr i
    else if s.[!i] = '+' then (
      Buffer.add_char buf ' ';
      incr i)
    else (
      Buffer.add_char buf s.[!i];
      incr i)
  done;
  Buffer.contents buf

let percent_encode s =
  let buf = Buffer.create (String.length s) in
  String.iter
    (fun c ->
      let code = Char.code c in
      if
        (c >= 'a' && c <= 'z')
        || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9')
        || c = '-' || c = '_' || c = '.' || c = '~'
      then Buffer.add_char buf c
      else Buffer.add_string buf (Printf.sprintf "%%%02X" code))
    s;
  Buffer.contents buf

let split_path_query (target : string) : string * string option =
  match String.index_opt target '?' with
  | None -> (target, None)
  | Some idx ->
    ( String.sub target 0 idx,
      Some (String.sub target (idx + 1) (String.length target - idx - 1)) )

let strip_base_path (s : 'auth t) (path : string) : string option =
  if s.base_path = "" then Some path
  else
    let bp = s.base_path in
    let bplen = String.length bp in
    let plen = String.length path in
    if plen = bplen && path = bp then Some ""
    else if plen > bplen && String.sub path 0 bplen = bp && path.[bplen] = '/'
    then Some (String.sub path bplen (plen - bplen))
    else None

let resolve_framed_method (s : 'auth t) (rel_path : string) :
    'auth registered_method option =
  let seg =
    if String.length rel_path > 0 && rel_path.[0] = '/' then
      String.sub rel_path 1 (String.length rel_path - 1)
    else rel_path
  in
  if seg = "" then None
  else
    match String.rindex_opt seg ':' with
    | Some idx -> (
      let num_str = String.sub seg (idx + 1) (String.length seg - idx - 1) in
      match Int64.of_string_opt num_str with
      | Some num -> Hashtbl.find_opt s.by_number num
      | None -> None)
    | None -> (
      let name = percent_decode seg in
      match Hashtbl.find_opt s.by_name name with
      | Some [ single ] -> Some single
      | _ -> None)

let serve_studio_html (s : 'auth t) : string =
  Printf.sprintf
    "<!DOCTYPE html><html><head><meta charset=\"utf-8\" /><title>RPC \
     Studio</title><link rel=\"icon\" href=\"data:image/svg+xml,<svg \
     xmlns=%%22http://www.w3.org/2000/svg%%22 viewBox=%%220 0 100 \
     100%%22><text y=%%22.9em%%22 \
     font-size=%%2290%%22>🐙</text></svg>\"><script \
     src=\"%s\"></script></head><body style=\"margin: 0; padding: \
     0;\"><skir-studio-app></skir-studio-app></body></html>"
    s.studio_app_js_url

let serve_list_json (s : 'auth t) : string =
  let methods_json =
    List.filter_map
      (fun (rm : 'auth registered_method) ->
        if rm.is_health then None
        else
          let base =
            [
              ("method", Skir.Json.String rm.meta.name);
              ("number", Skir.Json.Number (Int64.to_string rm.meta.number));
              ( "request",
                Skir.Type_descriptor.to_json
                  (rm.meta.request_type_descriptor ()) );
              ( "response",
                Skir.Type_descriptor.to_json
                  (rm.meta.response_type_descriptor ()) );
              ("requestStream", Skir.Json.Bool rm.meta.request_stream);
              ("responseStream", Skir.Json.Bool rm.meta.response_stream);
            ]
          in
          let fields =
            if rm.meta.doc = "" then base
            else base @ [ ("doc", Skir.Json.String rm.meta.doc) ]
          in
          Some (Skir.Json.Object fields))
      s.method_list
  in
  Skir.Json.to_string ~pretty:true
    (Skir.Json.Object [ ("methods", Skir.Json.Array methods_json) ])

let cors_headers_list =
  [
    ("access-control-allow-origin", "*");
    ("access-control-allow-methods", "GET, POST, OPTIONS");
    ( "access-control-allow-headers",
      "content-type, skir-encoding, skir-accept-encoding, skir-timeout, \
       skir-status, skir-message, skir-status-details-bin, *" );
    ( "access-control-expose-headers",
      "content-type, skir-encoding, skir-accept-encoding, skir-timeout, \
       skir-status, skir-message, skir-status-details-bin, *" );
  ]

let classify_error (s : 'auth t) ~(method_name : string)
    ~(method_number : int64) ~(request_headers : Skir.Headers.t) (exn : exn) :
    Skir.Rpc_error.t =
  let info = { error = exn; method_name; method_number; request_headers } in
  (match s.error_logger with Some f -> (try f info with _ -> ()) | None -> ());
  match exn with
  | Skir.Rpc_error.Rpc_exn err -> err
  | _ ->
    let can_send =
      match s.can_send_unknown_error_message_fn with
      | Some f -> f info
      | None -> s.can_send_unknown_error_message
    in
    let msg =
      if can_send then "server error: " ^ Printexc.to_string exn
      else "server error"
    in
    Skir.Rpc_error.create Skir.Internal msg

let track_in_flight_inc (s : 'auth t) =
  Mutex.lock s.state_mu;
  s.in_flight <- s.in_flight + 1;
  Mutex.unlock s.state_mu

let track_in_flight_dec (s : 'auth t) =
  Mutex.lock s.state_mu;
  s.in_flight <- max 0 (s.in_flight - 1);
  if s.in_flight = 0 then Condition.broadcast s.state_cond;
  Mutex.unlock s.state_mu

let start_deadline_watcher (ctx : 'auth server_call_context)
    (ch : inbound_channel) =
  match ctx.deadline_epoch_ms with
  | None -> ()
  | Some dl ->
    ignore
      (Thread.create
         (fun () ->
           let done_mu = Mutex.create () in
           let done_flag = ref false in
           on_cancel ctx (fun () ->
               Mutex.lock done_mu;
               done_flag := true;
               Mutex.unlock done_mu);
           let rec loop () =
             Mutex.lock done_mu;
             let stop = !done_flag in
             Mutex.unlock done_mu;
             if not stop then
               let now_ms = Int64.of_float (Unix.gettimeofday () *. 1000.0) in
               let rem_ms = Int64.sub dl now_ms in
               if rem_ms <= 0L then (
                 trigger_cancel ctx Skir.Deadline_exceeded;
                 inbound_fail ch
                   (Skir.Rpc_error.create Skir.Deadline_exceeded
                      "Deadline exceeded"))
               else (
                 let sleep_s = min 0.05 (Int64.to_float rem_ms /. 1000.0) in
                 Thread.delay sleep_s;
                 loop ())
           in
           loop ())
         ())

let make_call_context (s : 'auth t) ~(req_headers : Skir.Headers.t)
    ~(client_cert_subject : string option) ~(flush_fn : unit -> unit) :
    ('auth server_call_context, Skir.Rpc_error.t) result =
  let deadline_epoch_ms =
    match Skir.Headers.get_first "skir-timeout" req_headers with
    | None -> None
    | Some raw -> (
      match Timeout.parse_timeout_ms raw with
      | None -> None
      | Some ms ->
        let now_ms = Int64.of_float (Unix.gettimeofday () *. 1000.0) in
        Some (Int64.add now_ms ms))
  in
  try
    let auth = s.auth_extractor req_headers in
    Ok
      {
        auth;
        request_headers = req_headers;
        response_headers = Skir.Headers.Builder.create ();
        response_trailers = Skir.Headers.Builder.create ();
        deadline_epoch_ms;
        client_cert_subject;
        cancel_mu = Mutex.create ();
        cancelled = false;
        cancel_reason = None;
        cancel_callbacks = [];
        flush_fn;
      }
  with
  | Skir.Rpc_error.Rpc_exn err -> Error err
  | exn ->
    Error
      (classify_error s ~method_name:"" ~method_number:0L
         ~request_headers:req_headers exn)

(* Execute a framed SkirRPC call over any transport (HTTP/2 or HTTP/1.1 chunked) *)
let execute_framed_call (s : 'auth t) ~(rel_path : string)
    ~(req_headers : Skir.Headers.t) ~(ch : inbound_channel)
    ~(client_cert_subject : string option)
    ~(send_headers : int -> (string * string) list -> unit)
    ~(send_data : string -> bool -> unit) : unit =
  track_in_flight_inc s;
  Fun.protect
    ~finally:(fun () -> track_in_flight_dec s)
    (fun () ->
      let resp_codec =
        Compression.Registry.negotiate s.codecs
          ~preferred:s.response_compression
          ~client_accept:
            (Skir.Headers.get_first "skir-accept-encoding" req_headers)
      in
      let req_codec_res =
        match Skir.Headers.get_first "skir-encoding" req_headers with
        | None -> Ok Compression.identity
        | Some enc -> (
          match Compression.Registry.find s.codecs enc with
          | Some c -> Ok c
          | None ->
            Error
              (Skir.Rpc_error.create Skir.Unimplemented
                 (Printf.sprintf "Unsupported skir-encoding: %s" enc)))
      in
      let headers_sent = ref false in
      let headers_mu = Mutex.create () in
      let flush_headers_with (ctx_opt : 'auth server_call_context option) =
        Mutex.lock headers_mu;
        if not !headers_sent then (
          headers_sent := true;
          let base =
            [
              ("content-type", "application/skir");
              ("skir-encoding", resp_codec.name);
              ( "skir-accept-encoding",
                Compression.Registry.supported_accept_encoding s.codecs );
            ]
            @ (if s.enable_cors then cors_headers_list else [])
          in
          let extra =
            match ctx_opt with
            | None -> []
            | Some ctx ->
              Skir.Headers.entries (Skir.Headers.Builder.build ctx.response_headers)
          in
          Mutex.unlock headers_mu;
          send_headers 200 (base @ extra))
        else Mutex.unlock headers_mu
      in
      let send_eos_error (ctx_opt : 'auth server_call_context option)
          (err : Skir.Rpc_error.t) =
        flush_headers_with ctx_opt;
        let trailers =
          match ctx_opt with
          | None -> err.trailers
          | Some ctx ->
            Skir.Headers.merged_with
              (Skir.Headers.Builder.build ctx.response_trailers)
              err.trailers
        in
        let eos =
          Framing.encode_end_stream_frame ~codec:resp_codec
            ~min_compression_bytes:s.min_compression_bytes
            {
              code = Skir.Rpc_error.wire_number err.code;
              message = err.message;
              raw_details = err.raw_details;
              trailers;
            }
        in
        (try send_data eos true with _ -> ())
      in
      match resolve_framed_method s rel_path with
      | None ->
        send_eos_error None
          (Skir.Rpc_error.create Skir.Unimplemented
             ("Method not found: " ^ rel_path))
      | Some rm -> (
        match req_codec_res with
        | Error err -> send_eos_error None err
        | Ok req_codec -> (
          let ctx_ref : 'auth server_call_context option ref = ref None in
          let flush_fn () = flush_headers_with !ctx_ref in
          match
            make_call_context s ~req_headers ~client_cert_subject ~flush_fn
          with
          | Error err -> send_eos_error None err
          | Ok ctx ->
            ctx_ref := Some ctx;
            start_deadline_watcher ctx ch;
            let send_frame frame_bytes =
              flush_headers_with (Some ctx);
              send_data frame_bytes false
            in
            (try
               rm.invoke_framed ctx ch ~req_codec ~resp_codec ~send_frame;
               if is_cancelled ctx then (
                 match cancel_reason ctx with
                 | Some Skir.Deadline_exceeded ->
                   send_eos_error (Some ctx)
                     (Skir.Rpc_error.create Skir.Deadline_exceeded
                        "Deadline exceeded")
                 | _ -> ())
               else (
                 flush_headers_with (Some ctx);
                 let trailers =
                   Skir.Headers.Builder.build ctx.response_trailers
                 in
                 let eos =
                   Framing.encode_end_stream_frame ~codec:resp_codec
                     ~min_compression_bytes:s.min_compression_bytes
                     { code = 0; message = ""; raw_details = []; trailers }
                 in
                 send_data eos true)
             with exn ->
               let err =
                 if is_cancelled ctx && cancel_reason ctx = Some Skir.Deadline_exceeded
                 then
                   Skir.Rpc_error.create Skir.Deadline_exceeded
                     "Deadline exceeded"
                 else
                   classify_error s ~method_name:rm.meta.name
                     ~method_number:rm.meta.number ~request_headers:req_headers
                     exn
               in
               send_eos_error (Some ctx) err);
            trigger_cancel ctx Skir.Cancelled)))

(* Simple HTTP/1.1 unary dispatcher (used for both HTTP/1.1 and HTTP/2 non-framed calls) *)
let handle_simple_unary (s : 'auth t) ~(req_body : string)
    ~(req_headers : Skir.Headers.t) ~(client_cert_subject : string option) :
    int * string * (string * string) list * string =
  let trimmed = String.trim req_body in
  if trimmed = "" || trimmed = "studio" then
    if s.expose_schema then
      (200, "text/html; charset=utf-8", [], serve_studio_html s)
    else (404, "text/plain; charset=utf-8", [], "not found")
  else if trimmed = "list" then
    if s.expose_schema then (200, "application/json", [], serve_list_json s)
    else (404, "text/plain; charset=utf-8", [], "not found")
  else
    let split_colon4 str =
      match String.index_opt str ':' with
      | None -> None
      | Some i1 -> (
        let a = String.sub str 0 i1 in
        match String.index_from_opt str (i1 + 1) ':' with
        | None -> None
        | Some i2 -> (
          let b = String.sub str (i1 + 1) (i2 - i1 - 1) in
          match String.index_from_opt str (i2 + 1) ':' with
          | None -> None
          | Some i3 ->
            let c = String.sub str (i2 + 1) (i3 - i2 - 1) in
            let d = String.sub str (i3 + 1) (String.length str - i3 - 1) in
            Some (a, b, c, d)))
    in
    let parsed =
      if String.unsafe_get trimmed 0 = '{' then
        let depth_ok =
          if s.max_nesting_depth >= 0 then
            Skir.Depth_utils.expect_json_depth_within_limit req_body
              (s.max_nesting_depth + 1)
          else Ok ()
        in
        match depth_ok with
        | Error msg -> Error ("bad request: " ^ msg)
        | Ok () -> (
          match Skir.Json.parse req_body with
          | Error _ -> Error "bad request: invalid JSON"
          | Ok (Skir.Json.Object fields) -> (
            let req_val = List.assoc_opt "request" fields in
            let method_val = List.assoc_opt "method" fields in
            match (method_val, req_val) with
            | _, None ->
              Error "bad request: missing 'request' field in JSON object"
            | Some (Skir.Json.String name), Some rj ->
              Ok (name, None, true, Simple_json_val rj)
            | Some (Skir.Json.Number num_s), Some rj -> (
              match Int64.of_string_opt num_s with
              | Some n -> Ok ("?" ^ num_s, Some n, true, Simple_json_val rj)
              | None ->
                Error
                  "bad request: 'method' field must be a string or an integer")
            | _ ->
              Error
                "bad request: 'method' field must be a string or an integer")
          | Ok _ -> Error "bad request: expected JSON object")
      else
        match split_colon4 req_body with
        | None -> Error "bad request: invalid request format"
        | Some (name, num_str, format_str, req_json_code) -> (
          let num_opt =
            if num_str = "" then Int64.of_string_opt name
            else Int64.of_string_opt num_str
          in
          if num_str <> "" && num_opt = None then
            Error "bad request: method number is not an integer"
          else
            let readable = format_str = "readable" in
            Ok (name, num_opt, readable, Simple_json_code req_json_code))
    in
    match parsed with
    | Error msg -> (400, "text/plain; charset=utf-8", [], msg)
    | Ok (name, num_opt, readable, req_input) -> (
      let rm_res =
        match num_opt with
        | Some n -> (
          match Hashtbl.find_opt s.by_number n with
          | Some rm -> Ok rm
          | None -> Error (404, Printf.sprintf "method not found: %s" name))
        | None -> (
          match Hashtbl.find_opt s.by_name name with
          | Some [ rm ] -> Ok rm
          | Some (_ :: _ :: _) ->
            Error (400, Printf.sprintf "ambiguous method name: %s" name)
          | _ -> Error (404, Printf.sprintf "method not found: %s" name))
      in
      match rm_res with
      | Error (code, msg) -> (code, "text/plain; charset=utf-8", [], msg)
      | Ok rm -> (
        match rm.invoke_simple with
        | None ->
          ( 400,
            "text/plain; charset=utf-8",
            [],
            "Streaming methods require application/skir framed transport" )
        | Some invoke -> (
          match
            make_call_context s ~req_headers ~client_cert_subject
              ~flush_fn:(fun () -> ())
          with
          | Error err ->
            let hdrs =
              [
                ("skir-status", Int.to_string (Skir.Rpc_error.wire_number err.code));
                ("skir-message", percent_encode err.message);
              ]
              @
              if err.raw_details = [] then []
              else
                [
                  ( "skir-status-details-bin",
                    Skir.Rpc_error.encode_details_base64 err.raw_details );
                ]
            in
            ( Skir.Rpc_error.to_http_status err.code,
              "text/plain; charset=utf-8",
              hdrs,
              err.message )
          | Ok ctx -> (
            try
              let out =
                invoke req_input readable (policy_of s) s.max_nesting_depth ctx
              in
              let resp_hdrs =
                Skir.Headers.entries
                  (Skir.Headers.Builder.build ctx.response_headers)
              in
              (200, "application/json", resp_hdrs, out)
            with exn ->
              let err =
                classify_error s ~method_name:rm.meta.name
                  ~method_number:rm.meta.number ~request_headers:req_headers exn
              in
              let hdrs =
                [
                  ( "skir-status",
                    Int.to_string (Skir.Rpc_error.wire_number err.code) );
                  ("skir-message", percent_encode err.message);
                ]
                @
                if err.raw_details = [] then []
                else
                  [
                    ( "skir-status-details-bin",
                      Skir.Rpc_error.encode_details_base64 err.raw_details );
                  ]
              in
              ( Skir.Rpc_error.to_http_status err.code,
                "text/plain; charset=utf-8",
                hdrs,
                err.message )))))

let handle_healthz (s : 'auth t) (query_opt : string option) :
    int * string * string =
  let svc_name =
    match query_opt with
    | None -> ""
    | Some q ->
      let pairs = String.split_on_char '&' q in
      let found = ref "" in
      List.iter
        (fun p ->
          match String.index_opt p '=' with
          | Some idx when String.sub p 0 idx = "service" ->
            found :=
              percent_decode (String.sub p (idx + 1) (String.length p - idx - 1))
          | _ -> ())
        pairs;
      !found
  in
  match get_health_status s ~service:svc_name with
  | None -> (404, "text/plain; charset=utf-8", "SERVICE_UNKNOWN")
  | Some Health.Serving -> (200, "text/plain; charset=utf-8", "SERVING")
  | Some st ->
    (503, "text/plain; charset=utf-8", Health.serving_status_to_string st)

(* ============================================================================
   Bounded Integer & Hex Parsers (overflow-safe)
   ============================================================================ *)

let parse_nonneg_int_capped (s : string) ~(cap : int) :
    [ `Ok of int | `Too_large | `Invalid ] =
  let s = String.trim s in
  let len = String.length s in
  if len = 0 then `Invalid
  else
    let rec all_digits j =
      if j >= len then true
      else
        let cj = String.unsafe_get s j in
        cj >= '0' && cj <= '9' && all_digits (j + 1)
    in
    let rec loop i acc =
      if i >= len then `Ok acc
      else
        let c = String.unsafe_get s i in
        if c < '0' || c > '9' then `Invalid
        else
          let d = Char.code c - Char.code '0' in
          if acc > (cap - d) / 10 then
            if all_digits (i + 1) then `Too_large else `Invalid
          else loop (i + 1) ((acc * 10) + d)
    in
    loop 0 0

let parse_hex_capped (s : string) ~(cap : int) :
    [ `Ok of int | `Too_large | `Invalid ] =
  let s = String.trim s in
  let len = String.length s in
  if len = 0 then `Invalid
  else
    let hex_val c =
      if c >= '0' && c <= '9' then Some (Char.code c - Char.code '0')
      else if c >= 'a' && c <= 'f' then Some (Char.code c - Char.code 'a' + 10)
      else if c >= 'A' && c <= 'F' then Some (Char.code c - Char.code 'A' + 10)
      else None
    in
    let rec all_hex j =
      if j >= len then true
      else hex_val (String.unsafe_get s j) <> None && all_hex (j + 1)
    in
    let rec loop i acc =
      if i >= len then `Ok acc
      else
        match hex_val (String.unsafe_get s i) with
        | None -> `Invalid
        | Some d ->
          if acc > (cap - d) / 16 then
            if all_hex (i + 1) then `Too_large else `Invalid
          else loop (i + 1) ((acc * 16) + d)
    in
    loop 0 0

(* ============================================================================
   HTTP/2 Server Connection Handler
   ============================================================================ *)

let serve_h2_connection (s : 'auth t) (tr : Tls_transport.t) (sess_id : int)
    ~(header_deadline : float option) : unit =
  match
    Tls_transport.read_exact_with_deadline tr
      (String.length Http2.client_preface)
      ~deadline:header_deadline
  with
  | None -> ()
  | Some pref when pref <> Http2.client_preface -> ()
  | Some _ ->
    let writer = Http2.create_writer tr in
    let hpack_dec = Hpack.create_decoder () in
    Http2.send_initial_settings writer
      ~max_concurrent_streams:s.max_concurrent_streams ();
    let streams_mu = Mutex.create () in
    let streams : (int, inbound_channel) Hashtbl.t = Hashtbl.create 16 in
    let last_stream_id = ref 0 in
    let last_activity = ref (Unix.gettimeofday ()) in
    let rst_window_s = 10.0 in
    let rst_timestamps : float Queue.t = Queue.create () in
    let sess =
      {
        h2_id = sess_id;
        send_goaway =
          (fun () ->
            try
              Http2.send_raw writer
                (Http2.encode_goaway ~last_stream_id:!last_stream_id
                   ~error_code:Http2.err_no_error ())
            with _ -> ());
        force_close = (fun () -> Tls_transport.close tr);
      }
    in
    Mutex.lock s.state_mu;
    Hashtbl.replace s.sessions sess_id sess;
    Mutex.unlock s.state_mu;
    let cleanup () =
      Mutex.lock streams_mu;
      Hashtbl.iter
        (fun _ ch ->
          inbound_fail ch
            (Skir.Rpc_error.create Skir.Cancelled "Connection closed"))
        streams;
      Hashtbl.clear streams;
      Mutex.unlock streams_mu;
      Mutex.lock s.state_mu;
      Hashtbl.remove s.sessions sess_id;
      Mutex.unlock s.state_mu
    in
    let rec wait_for_next_frame () : bool =
      if Tls_transport.has_buffered_data tr then true
      else if Tls_transport.is_closed tr then false
      else if s.idle_timeout_ms <= 0 then true
      else (
        Mutex.lock streams_mu;
        let active = Hashtbl.length streams in
        let last_act = !last_activity in
        Mutex.unlock streams_mu;
        if active = 0 then (
          let idle_s = float_of_int s.idle_timeout_ms /. 1000.0 in
          let rem = idle_s -. (Unix.gettimeofday () -. last_act) in
          if rem <= 0.0 then (
            (try
               Http2.send_raw writer
                 (Http2.encode_goaway ~last_stream_id:!last_stream_id
                    ~error_code:Http2.err_no_error ~debug:"Idle timeout" ())
             with _ -> ());
            false)
          else if Tls_transport.wait_readable tr ~timeout_s:(min 0.25 rem) then
            true
          else wait_for_next_frame ())
        else if Tls_transport.wait_readable tr ~timeout_s:0.25 then true
        else (
          Mutex.lock streams_mu;
          last_activity := Unix.gettimeofday ();
          Mutex.unlock streams_mu;
          wait_for_next_frame ()))
    in
    Fun.protect ~finally:cleanup (fun () ->
        let rec read_loop () =
          if not (wait_for_next_frame ()) then ()
          else
            let frame_deadline =
              if s.header_read_timeout_ms > 0 then
                Some
                  (Unix.gettimeofday ()
                  +. (float_of_int s.header_read_timeout_ms /. 1000.0))
              else None
            in
            match Http2.read_frame_with_deadline tr ~deadline:frame_deadline with
            | None -> ()
            | Some f ->
              Mutex.lock streams_mu;
              last_activity := Unix.gettimeofday ();
              Mutex.unlock streams_mu;
              if f.ftype = Http2.ft_settings then (
                if f.flags land Http2.flag_ack = 0 then (
                  let pairs = Http2.parse_settings f.payload in
                  List.iter
                    (fun (id, v) ->
                      if id = Http2.setting_max_frame_size && v >= 16384 then
                        writer.peer_max_frame_size <- v
                      else if id = Http2.setting_header_table_size then
                        Hpack.set_decoder_max_table_size hpack_dec v)
                    pairs;
                  (try Http2.send_raw writer (Http2.encode_settings_ack ())
                   with _ -> ()));
                read_loop ())
              else if f.ftype = Http2.ft_ping then (
                if f.flags land Http2.flag_ack = 0 then
                  (try
                     Http2.send_raw writer
                       (Http2.encode_ping ~ack:true f.payload)
                   with _ -> ());
                read_loop ())
              else if f.ftype = Http2.ft_window_update then read_loop ()
              else if f.ftype = Http2.ft_priority then read_loop ()
              else if f.ftype = Http2.ft_goaway then ()
              else if f.ftype = Http2.ft_rst_stream then (
                let now = Unix.gettimeofday () in
                while
                  (not (Queue.is_empty rst_timestamps))
                  && now -. Queue.peek rst_timestamps > rst_window_s
                do
                  ignore (Queue.pop rst_timestamps)
                done;
                Queue.push now rst_timestamps;
                if Queue.length rst_timestamps > s.max_rapid_resets then (
                  (try
                     Http2.send_raw writer
                       (Http2.encode_goaway ~last_stream_id:!last_stream_id
                          ~error_code:Http2.err_enhance_your_calm
                          ~debug:"Too many RST_STREAM frames" ())
                   with _ -> ());
                  Tls_transport.close tr)
                else (
                  Mutex.lock streams_mu;
                  let ch_opt = Hashtbl.find_opt streams f.stream_id in
                  Hashtbl.remove streams f.stream_id;
                  last_activity := Unix.gettimeofday ();
                  Mutex.unlock streams_mu;
                  (match ch_opt with
                  | Some ch ->
                    inbound_fail ch
                      (Skir.Rpc_error.create Skir.Cancelled
                         "Client cancelled stream")
                  | None -> ());
                  read_loop ()))
              else if f.ftype = Http2.ft_headers then (
                let sid = f.stream_id in
                let end_stream = f.flags land Http2.flag_end_stream <> 0 in
                (match
                   Http2.read_header_block_with_deadline tr f
                     ~deadline:frame_deadline
                 with
                | Error _ -> ()
                | Ok hblock -> (
                  match Hpack.decode hpack_dec hblock with
                  | Error _ -> ()
                  | Ok raw_hdrs ->
                    let refused =
                      Mutex.lock streams_mu;
                      let over_limit =
                        Hashtbl.length streams >= s.max_concurrent_streams
                        && not (Hashtbl.mem streams sid)
                      in
                      if over_limit then (
                        Mutex.unlock streams_mu;
                        true)
                      else (
                        if sid > !last_stream_id then last_stream_id := sid;
                        let ch = create_inbound_channel () in
                        if end_stream then inbound_eof ch;
                        Hashtbl.replace streams sid ch;
                        Mutex.unlock streams_mu;
                        ignore
                          (Thread.create
                             (fun () ->
                               Fun.protect
                                 ~finally:(fun () ->
                                   Mutex.lock streams_mu;
                                   Hashtbl.remove streams sid;
                                   last_activity := Unix.gettimeofday ();
                                   Mutex.unlock streams_mu)
                                 (fun () ->
                                   let http_method = ref "POST" in
                                   let raw_path = ref "/" in
                                   let hdr_builder =
                                     Skir.Headers.Builder.create ()
                                   in
                                   List.iter
                                     (fun (k, v) ->
                                       if k = ":method" then http_method := v
                                       else if k = ":path" then raw_path := v
                                       else if
                                         String.length k > 0 && k.[0] <> ':'
                                       then
                                         Skir.Headers.Builder.append hdr_builder
                                           k v)
                                     raw_hdrs;
                                   let req_headers =
                                     Skir.Headers.Builder.build hdr_builder
                                   in
                                   let path_only, query_opt =
                                     split_path_query !raw_path
                                   in
                                   let send_h2_headers status extra =
                                     let all =
                                       (":status", Int.to_string status)
                                       :: extra
                                     in
                                     try
                                       Http2.send_headers writer ~stream_id:sid
                                         ~end_stream:false all
                                     with _ -> ()
                                   in
                                   let send_h2_data bytes es =
                                     try
                                       Http2.send_data writer ~stream_id:sid
                                         ~end_stream:es bytes
                                     with _ -> ()
                                   in
                                   let send_simple_h2 status ctype extra body =
                                     let hdrs =
                                       (":status", Int.to_string status)
                                       :: ("content-type", ctype)
                                       :: (if s.enable_cors then
                                             cors_headers_list
                                           else [])
                                       @ extra
                                     in
                                     try
                                       Http2.send_headers writer ~stream_id:sid
                                         ~end_stream:(body = "") hdrs;
                                       if body <> "" then
                                         Http2.send_data writer ~stream_id:sid
                                           ~end_stream:true body
                                     with _ -> ()
                                   in
                                   match strip_base_path s path_only with
                                   | None ->
                                     send_simple_h2 404
                                       "text/plain; charset=utf-8" []
                                       "Not Found"
                                   | Some rel_path ->
                                     if !http_method = "OPTIONS" && s.enable_cors
                                     then
                                       send_simple_h2 204
                                         "text/plain; charset=utf-8" [] ""
                                     else if
                                       !http_method = "GET"
                                       && s.enable_health_service
                                       && rel_path = "/healthz"
                                     then
                                       let st, ct, body =
                                         handle_healthz s query_opt
                                       in
                                       send_simple_h2 st ct [] body
                                     else
                                       let ctype =
                                         Option.value ~default:""
                                           (Skir.Headers.get_first
                                              "content-type" req_headers)
                                         |> String.lowercase_ascii
                                       in
                                       let is_framed =
                                         String.length ctype >= 16
                                         && String.sub ctype 0 16
                                            = "application/skir"
                                       in
                                       if !http_method = "POST" && is_framed
                                       then
                                         execute_framed_call s ~rel_path
                                           ~req_headers ~ch
                                           ~client_cert_subject:
                                             (Tls_transport.peer_cert_subject tr)
                                           ~send_headers:send_h2_headers
                                           ~send_data:send_h2_data
                                       else
                                         (* Simple HTTP/1.1 unary over HTTP/2 *)
                                         let cl_check =
                                           if !http_method = "GET" then `Ok
                                           else
                                             match
                                               Skir.Headers.get_first
                                                 "content-length" req_headers
                                             with
                                             | None -> `Ok
                                             | Some raw_cl -> (
                                               match
                                                 parse_nonneg_int_capped raw_cl
                                                   ~cap:
                                                     s.max_receive_message_bytes
                                               with
                                               | `Ok _ -> `Ok
                                               | `Too_large -> `Too_large
                                               | `Invalid -> `Invalid)
                                         in
                                         match cl_check with
                                         | `Too_large ->
                                           send_simple_h2 413
                                             "text/plain; charset=utf-8" []
                                             "Payload Too Large"
                                         | `Invalid ->
                                           send_simple_h2 400
                                             "text/plain; charset=utf-8" []
                                             "Bad Request"
                                         | `Ok -> (
                                           let body_res =
                                             if !http_method = "GET" then
                                               Ok
                                                 (match query_opt with
                                                 | Some q -> percent_decode q
                                                 | None -> "")
                                             else
                                               let buf = Buffer.create 256 in
                                               let max_bytes =
                                                 s.max_receive_message_bytes
                                               in
                                               let rec drain () =
                                                 Mutex.lock ch.in_mu;
                                                 while
                                                   Queue.is_empty ch.in_chunks
                                                   && not ch.in_eof
                                                 do
                                                   Condition.wait ch.in_cond
                                                     ch.in_mu
                                                 done;
                                                 let c_opt =
                                                   if Queue.is_empty ch.in_chunks
                                                   then None
                                                   else
                                                     Some
                                                       (Queue.pop ch.in_chunks)
                                                 in
                                                 let eof = ch.in_eof in
                                                 Mutex.unlock ch.in_mu;
                                                 match c_opt with
                                                 | Some c ->
                                                   if
                                                     String.length c
                                                     > max_bytes
                                                       - Buffer.length buf
                                                   then Error `Too_large
                                                   else (
                                                     Buffer.add_string buf c;
                                                     drain ())
                                                 | None when eof ->
                                                   Ok (Buffer.contents buf)
                                                 | None -> drain ()
                                               in
                                               drain ()
                                           in
                                           match body_res with
                                           | Error `Too_large ->
                                             send_simple_h2 413
                                               "text/plain; charset=utf-8" []
                                               "Payload Too Large"
                                           | Ok body ->
                                             let st, ct, extra, resp_body =
                                               handle_simple_unary s
                                                 ~req_body:body ~req_headers
                                                 ~client_cert_subject:
                                                   (Tls_transport.peer_cert_subject
                                                      tr)
                                             in
                                             send_simple_h2 st ct extra
                                               resp_body)))
                             ());
                        false)
                    in
                    if refused then
                      (try
                         Http2.send_raw writer
                           (Http2.encode_rst_stream ~stream_id:sid
                              ~error_code:Http2.err_refused_stream)
                       with _ -> ())));
                read_loop ())
              else if f.ftype = Http2.ft_data then (
                let sid = f.stream_id in
                let end_stream = f.flags land Http2.flag_end_stream <> 0 in
                let raw_len = String.length f.payload in
                if raw_len > 0 then (
                  try
                    Http2.send_raw writer
                      (Http2.encode_window_update ~stream_id:0 ~increment:raw_len
                      ^ Http2.encode_window_update ~stream_id:sid
                          ~increment:raw_len)
                  with _ -> ());
                (match Http2.strip_data_padding f with
                | Error _ -> ()
                | Ok data ->
                  Mutex.lock streams_mu;
                  let ch_opt = Hashtbl.find_opt streams sid in
                  Mutex.unlock streams_mu;
                  (match ch_opt with
                  | None -> ()
                  | Some ch ->
                    if data <> "" then inbound_push ch data;
                    if end_stream then inbound_eof ch));
                read_loop ())
              else read_loop ()
        in
        read_loop ())

(* ============================================================================
   HTTP/1.1 Server Connection Handler (Simple Unary + Chunked Framed Streaming)
   ============================================================================ *)

let http_reason = function
  | 200 -> "OK"
  | 204 -> "No Content"
  | 400 -> "Bad Request"
  | 401 -> "Unauthorized"
  | 403 -> "Forbidden"
  | 404 -> "Not Found"
  | 409 -> "Conflict"
  | 413 -> "Payload Too Large"
  | 429 -> "Too Many Requests"
  | 431 -> "Request Header Fields Too Large"
  | 499 -> "Client Closed Request"
  | 500 -> "Internal Server Error"
  | 501 -> "Not Implemented"
  | 503 -> "Service Unavailable"
  | 504 -> "Gateway Timeout"
  | _ -> "Status"

let write_http1_response (tr : Tls_transport.t) ~(status : int)
    ~(content_type : string) ~(extra_headers : (string * string) list)
    ~(enable_cors : bool) ~(body : string) =
  let buf = Buffer.create 256 in
  Buffer.add_string buf
    (Printf.sprintf "HTTP/1.1 %d %s\r\n" status (http_reason status));
  Buffer.add_string buf (Printf.sprintf "Content-Type: %s\r\n" content_type);
  Buffer.add_string buf
    (Printf.sprintf "Content-Length: %d\r\n" (String.length body));
  Buffer.add_string buf "Connection: close\r\n";
  if enable_cors then
    List.iter
      (fun (k, v) -> Buffer.add_string buf (Printf.sprintf "%s: %s\r\n" k v))
      cors_headers_list;
  List.iter
    (fun (k, v) -> Buffer.add_string buf (Printf.sprintf "%s: %s\r\n" k v))
    extra_headers;
  Buffer.add_string buf "\r\n";
  Buffer.add_string buf body;
  Tls_transport.write_all tr (Buffer.contents buf)

type body_read_result =
  | Body_ok of string
  | Body_too_large
  | Body_bad_request

let read_http1_exact_bounded (tr : Tls_transport.t) (n : int) : string =
  if n <= 0 then ""
  else
    let buf = Buffer.create (min n 16384) in
    let rec loop rem =
      if rem <= 0 then Buffer.contents buf
      else
        let step = min rem 16384 in
        match Tls_transport.read_exact tr step with
        | None -> Buffer.contents buf
        | Some chunk ->
          Buffer.add_string buf chunk;
          loop (rem - step)
    in
    loop n

let read_http1_chunked_bounded (tr : Tls_transport.t) ~(max_bytes : int option)
    : body_read_result =
  let buf = Buffer.create 1024 in
  let rec loop () =
    match Tls_transport.read_line_limited tr ~max_bytes:4096 ~deadline:None with
    | Tls_transport.Eof | Tls_transport.Timeout -> Body_ok (Buffer.contents buf)
    | Tls_transport.Too_large -> Body_bad_request
    | Tls_transport.Line line ->
      let size_str =
        match String.index_opt line ';' with
        | Some idx -> String.trim (String.sub line 0 idx)
        | None -> String.trim line
      in
      let cap =
        match max_bytes with
        | Some mb -> max 0 (mb - Buffer.length buf)
        | None -> max_int
      in
      match parse_hex_capped size_str ~cap with
      | `Invalid -> Body_bad_request
      | `Too_large -> Body_too_large
      | `Ok 0 ->
        let rec drain_trailers n =
          if n <= 0 then ()
          else
            match
              Tls_transport.read_line_limited tr ~max_bytes:4096 ~deadline:None
            with
            | Tls_transport.Eof | Tls_transport.Timeout
            | Tls_transport.Too_large
            | Tls_transport.Line "" ->
              ()
            | Tls_transport.Line _ -> drain_trailers (n - 1)
        in
        drain_trailers 64;
        Body_ok (Buffer.contents buf)
      | `Ok n ->
        let rec read_chunk rem =
          if rem <= 0 then true
          else
            let step = min rem 16384 in
            match Tls_transport.read_exact tr step with
            | None -> false
            | Some chunk ->
              Buffer.add_string buf chunk;
              read_chunk (rem - step)
        in
        let ok = read_chunk n in
        if not ok then Body_ok (Buffer.contents buf)
        else (
          ignore
            (Tls_transport.read_line_limited tr ~max_bytes:16 ~deadline:None);
          loop ())
  in
  loop ()

let serve_http1_connection (s : 'auth t) (tr : Tls_transport.t)
    ~(header_deadline : float option) : unit =
  match
    Tls_transport.read_line_limited tr ~max_bytes:max_http1_header_bytes
      ~deadline:header_deadline
  with
  | Tls_transport.Eof | Tls_transport.Timeout -> ()
  | Tls_transport.Too_large ->
    (try
       write_http1_response tr ~status:431
         ~content_type:"text/plain; charset=utf-8" ~extra_headers:[]
         ~enable_cors:s.enable_cors ~body:"Request Header Fields Too Large"
     with _ -> ())
  | Tls_transport.Line req_line -> (
    match String.split_on_char ' ' (String.trim req_line) with
    | http_method :: target :: _ ->
      let hdr_b = Skir.Headers.Builder.create () in
      let raw_content_length = ref None in
      let is_chunked = ref false in
      let rem_hdr = ref (max_http1_header_bytes - String.length req_line - 2) in
      let rec read_hdrs () =
        if !rem_hdr <= 0 then `Too_large
        else
          match
            Tls_transport.read_line_limited tr ~max_bytes:!rem_hdr
              ~deadline:header_deadline
          with
          | Tls_transport.Timeout -> `Timeout
          | Tls_transport.Too_large -> `Too_large
          | Tls_transport.Eof | Tls_transport.Line "" -> `Ok
          | Tls_transport.Line line ->
            rem_hdr := !rem_hdr - String.length line - 2;
            (match String.index_opt line ':' with
            | None -> ()
            | Some idx ->
              let k =
                String.lowercase_ascii (String.trim (String.sub line 0 idx))
              in
              let v =
                String.trim
                  (String.sub line (idx + 1) (String.length line - idx - 1))
              in
              Skir.Headers.Builder.append hdr_b k v;
              if k = "content-length" then raw_content_length := Some v
              else if k = "transfer-encoding" then
                if String.length (String.lowercase_ascii v) >= 7 then
                  is_chunked := true);
            read_hdrs ()
      in
      (match read_hdrs () with
      | `Timeout -> ()
      | `Too_large ->
        (try
           write_http1_response tr ~status:431
             ~content_type:"text/plain; charset=utf-8" ~extra_headers:[]
             ~enable_cors:s.enable_cors ~body:"Request Header Fields Too Large"
         with _ -> ())
      | `Ok ->
        let req_headers = Skir.Headers.Builder.build hdr_b in
        let path_only, query_opt = split_path_query target in
        let ctype =
          Option.value ~default:""
            (Skir.Headers.get_first "content-type" req_headers)
          |> String.lowercase_ascii
        in
        let is_framed =
          String.length ctype >= 16
          && String.sub ctype 0 16 = "application/skir"
        in
        let read_body_for_request () : body_read_result =
          if !is_chunked then
            read_http1_chunked_bounded tr
              ~max_bytes:
                (if is_framed then None else Some s.max_receive_message_bytes)
          else
            match !raw_content_length with
            | None -> Body_ok ""
            | Some raw_cl ->
              let cap =
                if is_framed then max_int else s.max_receive_message_bytes
              in
              (match parse_nonneg_int_capped raw_cl ~cap with
              | `Too_large -> Body_too_large
              | `Invalid -> Body_bad_request
              | `Ok n -> Body_ok (read_http1_exact_bounded tr n))
        in
        (match strip_base_path s path_only with
        | None ->
          write_http1_response tr ~status:404
            ~content_type:"text/plain; charset=utf-8" ~extra_headers:[]
            ~enable_cors:s.enable_cors ~body:"Not Found"
        | Some rel_path ->
          if http_method = "OPTIONS" && s.enable_cors then
            write_http1_response tr ~status:204
              ~content_type:"text/plain; charset=utf-8" ~extra_headers:[]
              ~enable_cors:true ~body:""
          else if
            http_method = "GET" && s.enable_health_service
            && rel_path = "/healthz"
          then
            let st, ct, b = handle_healthz s query_opt in
            write_http1_response tr ~status:st ~content_type:ct
              ~extra_headers:[] ~enable_cors:s.enable_cors ~body:b
          else
            match read_body_for_request () with
            | Body_too_large ->
              write_http1_response tr ~status:413
                ~content_type:"text/plain; charset=utf-8" ~extra_headers:[]
                ~enable_cors:s.enable_cors ~body:"Payload Too Large"
            | Body_bad_request ->
              write_http1_response tr ~status:400
                ~content_type:"text/plain; charset=utf-8" ~extra_headers:[]
                ~enable_cors:s.enable_cors ~body:"Bad Request"
            | Body_ok body ->
              if http_method = "POST" && is_framed then (
                let ch = create_inbound_channel () in
                if body <> "" then inbound_push ch body;
                inbound_eof ch;
                let send_headers status hdrs =
                  let buf = Buffer.create 256 in
                  Buffer.add_string buf
                    (Printf.sprintf "HTTP/1.1 %d %s\r\n" status
                       (http_reason status));
                  Buffer.add_string buf "Transfer-Encoding: chunked\r\n";
                  Buffer.add_string buf "Connection: close\r\n";
                  List.iter
                    (fun (k, v) ->
                      Buffer.add_string buf (Printf.sprintf "%s: %s\r\n" k v))
                    hdrs;
                  Buffer.add_string buf "\r\n";
                  Tls_transport.write_all tr (Buffer.contents buf)
                in
                let send_data bytes es =
                  if bytes <> "" then
                    Tls_transport.write_all tr
                      (Printf.sprintf "%x\r\n%s\r\n" (String.length bytes) bytes);
                  if es then Tls_transport.write_all tr "0\r\n\r\n"
                in
                execute_framed_call s ~rel_path ~req_headers ~ch
                  ~client_cert_subject:(Tls_transport.peer_cert_subject tr)
                  ~send_headers ~send_data)
              else
                let effective_body =
                  if http_method = "GET" then
                    match query_opt with Some q -> percent_decode q | None -> ""
                  else body
                in
                let st, ct, extra, resp_body =
                  handle_simple_unary s ~req_body:effective_body ~req_headers
                    ~client_cert_subject:(Tls_transport.peer_cert_subject tr)
                in
                write_http1_response tr ~status:st ~content_type:ct
                  ~extra_headers:extra ~enable_cors:s.enable_cors
                  ~body:resp_body))
    | _ -> ())

(* ============================================================================
   Server Listen & Graceful Shutdown
   ============================================================================ *)

let handle_client_socket (s : 'auth t) (fd : Unix.file_descr) : unit =
  Mutex.lock s.state_mu;
  let id = s.next_session_id in
  s.next_session_id <- id + 1;
  Mutex.unlock s.state_mu;
  let header_deadline =
    if s.header_read_timeout_ms > 0 then
      Some
        (Unix.gettimeofday ()
        +. (float_of_int s.header_read_timeout_ms /. 1000.0))
    else None
  in
  try
    let conn_opt =
      match s.tls_ctx with
      | Some ctx ->
        if s.header_read_timeout_ms > 0 then
          Tls_transport.set_recv_timeout fd
            (float_of_int s.header_read_timeout_ms /. 1000.0);
        let tr = Tls_transport.accept_tls ctx fd in
        Tls_transport.set_recv_timeout fd 0.0;
        Some (tr, Tls_transport.alpn tr = "h2")
      | None ->
        let readable =
          match header_deadline with
          | None -> true
          | Some dl ->
            let rem = dl -. Unix.gettimeofday () in
            rem > 0.0 && Tls_transport.wait_readable_fd fd rem
        in
        if not readable then None
        else
          let peeked = Tls_transport.tcp_peek4 fd in
          if peeked = "" then None
          else
            let tr = Tls_transport.create_plain fd in
            Some (tr, peeked = "PRI ")
    in
    match conn_opt with
    | None -> (try Unix.close fd with _ -> ())
    | Some (tr, is_h2) ->
      Mutex.lock s.state_mu;
      Hashtbl.replace s.active_fds id tr;
      Mutex.unlock s.state_mu;
      Fun.protect
        ~finally:(fun () ->
          Mutex.lock s.state_mu;
          Hashtbl.remove s.active_fds id;
          Mutex.unlock s.state_mu;
          Tls_transport.close tr)
        (fun () ->
          if is_h2 then serve_h2_connection s tr id ~header_deadline
          else serve_http1_connection s tr ~header_deadline)
  with _ -> (try Unix.close fd with _ -> ())

(** Bind and start listening on [host:port] (defaults to [127.0.0.1:0]). *)
let listen ?(port = 0) ?(host = "127.0.0.1") (s : 'auth t) : server_address =
  let addr =
    try Unix.inet_addr_of_string host
    with Failure _ -> (
      match
        Unix.getaddrinfo host (Int.to_string port)
          [ Unix.AI_SOCKTYPE Unix.SOCK_STREAM ]
      with
      | ai :: _ -> (
        match ai.Unix.ai_addr with
        | Unix.ADDR_INET (ia, _) -> ia
        | _ -> Unix.inet_addr_loopback)
      | [] -> Unix.inet_addr_loopback)
  in
  let domain =
    if String.contains (Unix.string_of_inet_addr addr) ':' then Unix.PF_INET6
    else Unix.PF_INET
  in
  let sock = Unix.socket domain Unix.SOCK_STREAM 0 in
  Unix.setsockopt sock Unix.SO_REUSEADDR true;
  Unix.bind sock (Unix.ADDR_INET (addr, port));
  Unix.listen sock 128;
  let bound_port =
    match Unix.getsockname sock with
    | Unix.ADDR_INET (_, p) -> p
    | _ -> port
  in
  Mutex.lock s.state_mu;
  s.listen_sock <- Some sock;
  s.stopping <- false;
  Mutex.unlock s.state_mu;
  let accept_thread =
    Thread.create
      (fun () ->
        let rec loop () =
          let stop =
            Mutex.lock s.state_mu;
            let st = s.stopping in
            Mutex.unlock s.state_mu;
            st
          in
          if not stop then
            try
              let client_fd, _ = Unix.accept sock in
              ignore (Thread.create (fun () -> handle_client_socket s client_fd) ());
              loop ()
            with
            | Unix.Unix_error (Unix.EINTR, _, _) -> loop ()
            | _ -> ()
        in
        loop ())
      ()
  in
  Mutex.lock s.state_mu;
  s.accept_thread <- Some accept_thread;
  Mutex.unlock s.state_mu;
  let scheme = if s.tls_ctx <> None then "https" else "http" in
  let url = Printf.sprintf "%s://%s:%d%s" scheme host bound_port s.base_path in
  { host; port = bound_port; url }

(** Gracefully shut down the server: stop accepting new connections, mark [""]
    health as [Not_serving], send HTTP/2 [GOAWAY(NO_ERROR)] to all active
    sessions, wait up to [grace_period_ms] for in-flight calls to finish, then
    close remaining sockets. *)
let shutdown ?(grace_period_ms = 5000) (s : 'auth t) : unit =
  if s.enable_health_service then
    set_health_status s ~service:"" Health.Not_serving;
  Mutex.lock s.state_mu;
  s.stopping <- true;
  let sock_opt = s.listen_sock in
  s.listen_sock <- None;
  let sess_list =
    Hashtbl.fold (fun _ sess acc -> sess :: acc) s.sessions []
  in
  Mutex.unlock s.state_mu;
  (match sock_opt with
  | Some sock -> (try Unix.close sock with _ -> ())
  | None -> ());
  List.iter (fun sess -> sess.send_goaway ()) sess_list;
  let deadline =
    Unix.gettimeofday () +. (float_of_int grace_period_ms /. 1000.0)
  in
  let rec wait_drain () =
    Mutex.lock s.state_mu;
    let inflight = s.in_flight in
    Mutex.unlock s.state_mu;
    if inflight > 0 && Unix.gettimeofday () < deadline then (
      Thread.delay 0.01;
      wait_drain ())
  in
  wait_drain ();
  Mutex.lock s.state_mu;
  let trs = Hashtbl.fold (fun _ tr acc -> tr :: acc) s.active_fds [] in
  Hashtbl.clear s.active_fds;
  Hashtbl.clear s.sessions;
  Mutex.unlock s.state_mu;
  List.iter (fun tr -> Tls_transport.close tr) trs
