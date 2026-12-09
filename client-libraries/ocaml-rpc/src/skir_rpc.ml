(** Top-level facade for the [skir_rpc] library.

    Re-exports {!Rpc_server}, {!Streaming_rpc_client}, {!Compression},
    {!Framing}, {!Timeout}, {!Health}, {!Tls_transport}, {!Hpack}, {!Http2},
    and convenience aliases for {!Skir.Simple_rpc_client}, {!Skir.Rpc_error},
    {!Skir.Headers}, and all 4 method descriptor modules from [skir_client]. *)

module Compression = Compression
module Timeout = Timeout
module Framing = Framing
module Hpack = Hpack
module Http2 = Http2
module Tls_transport = Tls_transport
module Health = Health
module Rpc_server = Rpc_server
module Streaming_rpc_client = Streaming_rpc_client

(* Convenience re-exports from skir_client *)
module Headers = Skir.Headers
module Rpc_error = Skir.Rpc_error
module Simple_rpc_client = Skir.Simple_rpc_client
module Service = Skir.Service
module Method = Skir.Method
module Response_streaming_method = Skir.Response_streaming_method
module Request_streaming_method = Skir.Request_streaming_method
module Bidi_streaming_method = Skir.Bidi_streaming_method
module Any_method = Skir.Any_method

type rpc_error_code = Skir.rpc_error_code
type serving_status = Health.serving_status
type tls_server_options = Tls_transport.tls_server_options
type tls_client_options = Tls_transport.tls_client_options

let using_stream_writer = Rpc_server.using_stream_writer
let health_check_method = Health.health_check_method
let health_watch_method = Health.health_watch_method
