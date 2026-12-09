import gleam/list
import gleam/option.{type Option, None, Some}
import skir_client/headers.{type Headers}
import skir_client/rpc_error.{type RpcError}

/// Pull-based reader for an inbound stream of Skir messages (used on server
/// handlers for request-streaming and bidi-streaming RPCs).
pub opaque type StreamReader(a) {
  StreamReader(
    next_fn: fn() -> Result(Option(a), RpcError),
    cancel_fn: fn() -> Nil,
  )
}

/// Constructs a `StreamReader` from `next` and `cancel` functions.
pub fn new_reader(
  next_fn: fn() -> Result(Option(a), RpcError),
  cancel_fn: fn() -> Nil,
) -> StreamReader(a) {
  StreamReader(next_fn: next_fn, cancel_fn: cancel_fn)
}

/// Reads the next message from the stream.
/// Returns `Ok(Some(msg))` for a message, `Ok(None)` at clean EOF, or
/// `Error(RpcError)` on failure or cancellation.
pub fn next(reader: StreamReader(a)) -> Result(Option(a), RpcError) {
  reader.next_fn()
}

/// Reads all remaining messages from the stream into a list.
pub fn to_list(reader: StreamReader(a)) -> Result(List(a), RpcError) {
  collect_loop(reader.next_fn, [])
}

/// Cancels the stream.
pub fn cancel_reader(reader: StreamReader(a)) -> Nil {
  reader.cancel_fn()
}

/// Push-based writer for an outbound stream of Skir messages (used on server
/// handlers for response-streaming and bidi-streaming RPCs, including
/// `using_stream_writer`).
pub opaque type StreamWriter(a) {
  StreamWriter(write_fn: fn(a) -> Result(Nil, RpcError), close_fn: fn() -> Nil)
}

/// Constructs a `StreamWriter`.
pub fn new_writer(
  write_fn: fn(a) -> Result(Nil, RpcError),
  close_fn: fn() -> Nil,
) -> StreamWriter(a) {
  StreamWriter(write_fn: write_fn, close_fn: close_fn)
}

/// Writes a single message to the outbound stream.
pub fn write(writer: StreamWriter(a), value: a) -> Result(Nil, RpcError) {
  writer.write_fn(value)
}

/// Signals that no more messages will be written.
pub fn close_writer(writer: StreamWriter(a)) -> Nil {
  writer.close_fn()
}

// =============================================================================
// Client-Side Call Handles
// =============================================================================

/// Handle for a client-side response-streaming RPC (`invoke_response_stream` /
/// `watch_health`).
///
/// Calling `cancel_server_stream` (for example after reading the first few
/// messages) immediately sends HTTP/2 `RST_STREAM(CANCEL)` to the server.
pub opaque type ServerStreamingCall(res) {
  ServerStreamingCall(
    next_fn: fn() -> Result(Option(res), RpcError),
    cancel_fn: fn() -> Nil,
    headers_fn: fn() -> Headers,
    trailers_fn: fn() -> Headers,
  )
}

/// Internal constructor for `ServerStreamingCall`.
pub fn new_server_streaming_call(
  next_fn: fn() -> Result(Option(res), RpcError),
  cancel_fn: fn() -> Nil,
  headers_fn: fn() -> Headers,
  trailers_fn: fn() -> Headers,
) -> ServerStreamingCall(res) {
  ServerStreamingCall(
    next_fn: next_fn,
    cancel_fn: cancel_fn,
    headers_fn: headers_fn,
    trailers_fn: trailers_fn,
  )
}

/// Reads the next response message from the server stream.
pub fn next_response(
  call: ServerStreamingCall(res),
) -> Result(Option(res), RpcError) {
  call.next_fn()
}

/// Collects all remaining response messages into a list.
pub fn collect_responses(
  call: ServerStreamingCall(res),
) -> Result(List(res), RpcError) {
  collect_loop(call.next_fn, [])
}

/// Cancels the response stream by sending HTTP/2 `RST_STREAM(CANCEL)`.
pub fn cancel_server_stream(call: ServerStreamingCall(res)) -> Nil {
  call.cancel_fn()
}

/// Returns the initial response headers received from the server.
pub fn server_stream_headers(call: ServerStreamingCall(res)) -> Headers {
  call.headers_fn()
}

/// Returns the trailing headers received from the server (populated once the
/// stream reaches EOF or terminates).
pub fn server_stream_trailers(call: ServerStreamingCall(res)) -> Headers {
  call.trailers_fn()
}

/// Imperative push-based handle for a client-side request-streaming RPC
/// (`open_client_stream`).
pub opaque type ClientWritableCall(req, res) {
  ClientWritableCall(
    write_fn: fn(req) -> Result(Nil, RpcError),
    end_fn: fn() -> Result(Nil, RpcError),
    response_fn: fn() -> Result(res, RpcError),
    headers_fn: fn() -> Headers,
    trailers_fn: fn() -> Headers,
    cancel_fn: fn() -> Nil,
  )
}

/// Internal constructor for `ClientWritableCall`.
pub fn new_client_writable_call(
  write_fn: fn(req) -> Result(Nil, RpcError),
  end_fn: fn() -> Result(Nil, RpcError),
  response_fn: fn() -> Result(res, RpcError),
  headers_fn: fn() -> Headers,
  trailers_fn: fn() -> Headers,
  cancel_fn: fn() -> Nil,
) -> ClientWritableCall(req, res) {
  ClientWritableCall(
    write_fn: write_fn,
    end_fn: end_fn,
    response_fn: response_fn,
    headers_fn: headers_fn,
    trailers_fn: trailers_fn,
    cancel_fn: cancel_fn,
  )
}

/// Sends a request message on the client stream.
pub fn write_request(
  call: ClientWritableCall(req, res),
  value: req,
) -> Result(Nil, RpcError) {
  call.write_fn(value)
}

/// Half-closes the client request stream (`END_STREAM`).
pub fn end_requests(call: ClientWritableCall(req, res)) -> Result(Nil, RpcError) {
  call.end_fn()
}

/// Waits for and returns the server's single response message.
pub fn await_response(
  call: ClientWritableCall(req, res),
) -> Result(res, RpcError) {
  call.response_fn()
}

/// Returns the server's initial response headers.
pub fn client_stream_headers(call: ClientWritableCall(req, res)) -> Headers {
  call.headers_fn()
}

/// Returns the server's trailing headers.
pub fn client_stream_trailers(call: ClientWritableCall(req, res)) -> Headers {
  call.trailers_fn()
}

/// Cancels the request stream by sending HTTP/2 `RST_STREAM(CANCEL)`.
pub fn cancel_client_stream(call: ClientWritableCall(req, res)) -> Nil {
  call.cancel_fn()
}

/// Full-duplex handle for a client-side bidirectional-streaming RPC
/// (`open_bidi_stream`).
pub opaque type BidiDuplexCall(req, res) {
  BidiDuplexCall(
    write_fn: fn(req) -> Result(Nil, RpcError),
    end_fn: fn() -> Result(Nil, RpcError),
    next_fn: fn() -> Result(Option(res), RpcError),
    headers_fn: fn() -> Headers,
    trailers_fn: fn() -> Headers,
    cancel_fn: fn() -> Nil,
  )
}

/// Internal constructor for `BidiDuplexCall`.
pub fn new_bidi_duplex_call(
  write_fn: fn(req) -> Result(Nil, RpcError),
  end_fn: fn() -> Result(Nil, RpcError),
  next_fn: fn() -> Result(Option(res), RpcError),
  headers_fn: fn() -> Headers,
  trailers_fn: fn() -> Headers,
  cancel_fn: fn() -> Nil,
) -> BidiDuplexCall(req, res) {
  BidiDuplexCall(
    write_fn: write_fn,
    end_fn: end_fn,
    next_fn: next_fn,
    headers_fn: headers_fn,
    trailers_fn: trailers_fn,
    cancel_fn: cancel_fn,
  )
}

/// Sends a request message on the bidi stream.
pub fn bidi_write(
  call: BidiDuplexCall(req, res),
  value: req,
) -> Result(Nil, RpcError) {
  call.write_fn(value)
}

/// Half-closes the outbound request side of the bidi stream (`END_STREAM`).
pub fn bidi_end(call: BidiDuplexCall(req, res)) -> Result(Nil, RpcError) {
  call.end_fn()
}

/// Reads the next response message from the bidi stream.
pub fn bidi_next(
  call: BidiDuplexCall(req, res),
) -> Result(Option(res), RpcError) {
  call.next_fn()
}

/// Collects all remaining response messages from the bidi stream.
pub fn bidi_collect(
  call: BidiDuplexCall(req, res),
) -> Result(List(res), RpcError) {
  collect_loop(call.next_fn, [])
}

/// Returns the server's initial response headers.
pub fn bidi_headers(call: BidiDuplexCall(req, res)) -> Headers {
  call.headers_fn()
}

/// Returns the server's trailing headers.
pub fn bidi_trailers(call: BidiDuplexCall(req, res)) -> Headers {
  call.trailers_fn()
}

/// Cancels the bidi stream by sending HTTP/2 `RST_STREAM(CANCEL)`.
pub fn bidi_cancel(call: BidiDuplexCall(req, res)) -> Nil {
  call.cancel_fn()
}

fn collect_loop(
  next_fn: fn() -> Result(Option(a), RpcError),
  acc: List(a),
) -> Result(List(a), RpcError) {
  case next_fn() {
    Ok(Some(item)) -> collect_loop(next_fn, [item, ..acc])
    Ok(None) -> Ok(list.reverse(acc))
    Error(e) -> Error(e)
  }
}
