# typed: strict
# frozen_string_literal: true

require "cgi"
require "http/2"
require "json"
require "logger"
require "openssl"
require "set"
require "skir"
require "socket"
require "sorbet-runtime"
require "uri"
require_relative "compression"
require_relative "framing"
require_relative "h2_connection_driver"
require_relative "health"
require_relative "status"
require_relative "timeout"
require_relative "tls"
require_relative "types"

module SkirRpc
  # Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server, with unconditional
  # single-port backward compatibility for HTTP/1.1 SkirRPC clients
  # (`Skir::SimpleRpcClient` / `Skir::ServiceClient`) and browser/Edge
  # `WebStreamingRpcClient`.
  #
  # Supports:
  # - HTTP/2 (`h2` with TLS/mTLS ALPN and cleartext `h2c` prior knowledge via `"PRI "` peek)
  # - Browser / Edge `fetch()` streaming over HTTP/1.1 chunked & HTTP/2 via `0x02` End-Of-Stream frames
  # - All 4 RPC modes: unary, response-streaming, request-streaming, and full-duplex bidirectional streaming
  # - HTTP/1.1 unary client compatibility (`POST` & cacheable `GET`) on the same port
  # - Built-in Health Checking (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`),
  #   `?list` Server Reflection, interactive Skir Studio (`?studio`), compression (`gzip`, `deflate`, custom codecs),
  #   deadlines (`skir-timeout`), cooperative cancellation, interceptors, and graceful `GOAWAY` connection draining.
  class RpcServer
    extend T::Sig
    extend T::Generic

    AuthMeta = type_member { { upper: T.anything } }

    DEFAULT_STUDIO_URL = T.let(
      "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
      String
    )
    H2_PREFACE_PREFIX = T.let("PRI ".b.freeze, String)
    RAPID_RESET_WINDOW_SECS = T.let(10.0, Float)
    MAX_H1_HEADER_BYTES = T.let(65_536, Integer)

    # Subclass of `HTTP2::Server` that still advertises our configured
    # `settings_max_concurrent_streams` in the initial SETTINGS frame, while
    # deferring enforcement to our stream handler so exceeding streams receive
    # `RST_STREAM(REFUSED_STREAM = 0x07)` instead of raising `StreamLimitExceeded`.
    class HardenedH2Server < HTTP2::Server
      extend T::Sig

      MAX_STREAM_ID = T.let(0x7fffffff, Integer)

      sig do
        params(
          id: Integer,
          max_concurrent_streams: Integer,
          args: T.untyped
        ).returns(HTTP2::Stream)
      end
      def activate_stream(id:, max_concurrent_streams: MAX_STREAM_ID, **args)
        T.unsafe(self).method(:activate_stream).super_method.call(
          id: id,
          max_concurrent_streams: MAX_STREAM_ID,
          **args
        )
      end
    end

    # Internal registered method wrapper normalizing all 4 cardinalities into
    # `(requests: Enumerable, ctx: ServerCallContext) -> Enumerable`.
    class RegisteredMethod
      extend T::Sig

      sig { returns(Skir::AnyMethod) }
      attr_reader :method

      sig { returns(T::Boolean) }
      attr_reader :builtin

      sig do
        returns(
          T.proc.params(
            arg0: T::Enumerable[T.untyped],
            arg1: ServerCallContext[T.untyped]
          ).returns(T::Enumerable[T.untyped])
        )
      end
      attr_reader :invoke_stream

      sig do
        params(
          method: Skir::AnyMethod,
          builtin: T::Boolean,
          invoke_stream: T.proc.params(
            arg0: T::Enumerable[T.untyped],
            arg1: ServerCallContext[T.untyped]
          ).returns(T::Enumerable[T.untyped])
        ).void
      end
      def initialize(method:, builtin:, invoke_stream:)
        @method = T.let(method, Skir::AnyMethod)
        @builtin = T.let(builtin, T::Boolean)
        @invoke_stream = T.let(
          invoke_stream,
          T.proc.params(
            arg0: T::Enumerable[T.untyped],
            arg1: ServerCallContext[T.untyped]
          ).returns(T::Enumerable[T.untyped])
        )
        freeze
      end
    end

    # Transport adapter unifying HTTP/2 streams and HTTP/1.1 chunked `application/skir` streams.
    class FramedTransportAdapter
      extend T::Sig

      sig { returns(T::Array[[String, String]]) }
      attr_reader :raw_headers

      sig { returns(String) }
      attr_reader :pathname

      sig { returns(String) }
      attr_reader :peer

      sig { returns(String) }
      attr_reader :authority

      sig { returns(T.nilable(OpenSSL::X509::Certificate)) }
      attr_reader :tls_peer_certificate

      sig { returns(StreamQueue[String]) }
      attr_reader :inbound_chunks

      sig { returns(CancelToken) }
      attr_reader :peer_cancel_token

      sig do
        params(
          raw_headers: T::Array[[String, String]],
          pathname: String,
          peer: String,
          authority: String,
          tls_peer_certificate: T.nilable(OpenSSL::X509::Certificate),
          inbound_chunks: StreamQueue[String],
          peer_cancel_token: CancelToken,
          is_closed_fn: T.proc.returns(T::Boolean),
          send_initial_headers_fn: T.proc.params(arg0: T::Array[[String, String]]).void,
          write_frame_fn: T.proc.params(arg0: String, arg1: T.nilable(CancelToken)).void,
          end_stream_fn: T.proc.void
        ).void
      end
      def initialize(
        raw_headers:,
        pathname:,
        peer:,
        authority:,
        tls_peer_certificate:,
        inbound_chunks:,
        peer_cancel_token:,
        is_closed_fn:,
        send_initial_headers_fn:,
        write_frame_fn:,
        end_stream_fn:
      )
        @raw_headers = T.let(raw_headers, T::Array[[String, String]])
        @pathname = T.let(pathname, String)
        @peer = T.let(peer, String)
        @authority = T.let(authority, String)
        @tls_peer_certificate = T.let(tls_peer_certificate, T.nilable(OpenSSL::X509::Certificate))
        @inbound_chunks = T.let(inbound_chunks, StreamQueue[String])
        @peer_cancel_token = T.let(peer_cancel_token, CancelToken)
        @is_closed_fn = T.let(is_closed_fn, T.proc.returns(T::Boolean))
        @send_initial_headers_fn = T.let(send_initial_headers_fn, T.proc.params(arg0: T::Array[[String, String]]).void)
        @write_frame_fn = T.let(write_frame_fn, T.proc.params(arg0: String, arg1: T.nilable(CancelToken)).void)
        @end_stream_fn = T.let(end_stream_fn, T.proc.void)
      end

      sig { returns(T::Boolean) }
      def closed?
        @is_closed_fn.call
      end

      sig { params(headers: T::Array[[String, String]]).void }
      def send_initial_headers(headers)
        @send_initial_headers_fn.call(headers)
      end

      sig { params(frame_bytes: String, cancel_token: T.nilable(CancelToken)).void }
      def write_frame(frame_bytes, cancel_token = nil)
        @write_frame_fn.call(frame_bytes, cancel_token)
      end

      sig { void }
      def end_stream
        @end_stream_fn.call
      end
    end

    # Initializes an {RpcServer}.
    #
    # @param base_path [String] URL path prefix where RPC endpoints are mounted
    #   (e.g. `"/myapi"` or `"/"`). Defaults to `"/"`.
    # @param tls [TlsServerOptions, Hash, nil] Optional TLS / mTLS configuration.
    #   When omitted, runs cleartext `h2c` + HTTP/1.1 on the same port.
    # @param auth_extractor [Proc, nil] Extracts typed `AuthMeta` from incoming
    #   `Skir::Headers` (and optional `ServerCallContext`) before invoking
    #   handlers. May raise `Skir::RpcError` (e.g. `"unauthenticated"`).
    # @param interceptors [Array<ServerInterceptor>, nil] Server-side interceptors
    #   executed in registration order around every RPC.
    # @param keep_unrecognized_values [Boolean] Whether to keep unrecognized
    #   values when deserializing requests.
    #   **WARNING:** Only enable this for data from trusted sources. Malicious
    #   actors could inject fields with IDs not yet defined in your schema. If you
    #   preserve this data and later define those IDs in a future schema version,
    #   the injected data could be deserialized as valid fields, leading to
    #   security vulnerabilities or data corruption.
    #   Defaults to `false`.
    # @param max_nesting_depth [Integer] Maximum allowed container nesting depth
    #   when deserializing incoming request payloads (both Skir binary and JSON).
    #   Setting a non-negative limit protects the server from denial-of-service
    #   attacks (such as `SystemStackError` or `JSON::NestingError`) caused by
    #   maliciously crafted, deeply nested payloads. Requests exceeding this
    #   limit are rejected with `invalid_argument` (framed) or HTTP 400
    #   (HTTP/1.1 unary) before recursive parsing occurs. Negative values
    #   disable the check. Defaults to `128`.
    # @param can_send_unknown_error_message [Boolean, Proc] Whether unexpected
    #   (non-`RpcError`, non-`ServiceError`) error messages may be exposed to
    #   clients. Defaults to `false` (masks as `"internal server error"`).
    # @param error_logger [Proc, nil] Callback invoked when an unexpected error
    #   is raised in a handler.
    # @param max_receive_message_bytes [Integer] Maximum inbound uncompressed
    #   message size in bytes. Defaults to 4 MiB.
    # @param max_send_message_bytes [Integer] Maximum outbound uncompressed
    #   message size in bytes. Defaults to 4 MiB.
    # @param response_compression [String, nil] Default server response
    #   compression when accepted by client (`"gzip"`, `"deflate"`, `"identity"`).
    # @param min_compression_bytes [Integer] Minimum bytes before compressing a
    #   response message. Defaults to `256`.
    # @param compression_codecs [Array<CompressionCodec>, nil] Custom compression
    #   codecs to register alongside `gzip` and `deflate`.
    # @param max_concurrent_streams [Integer] HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS`
    #   per connection. Defaults to `256`.
    # @param enable_health_service [Boolean] Enables built-in Health Check
    #   (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`). Defaults to `true`.
    # @param enable_cors [Boolean] Enables permissive CORS headers for browser /
    #   `WebStreamingRpcClient` / Skir Studio clients. Defaults to `true`.
    # @param studio_app_js_url [String] Custom URL for the Skir Studio standalone JS bundle.
    #   Only used when `expose_schema` is `true` (the default).
    # @param expose_schema [Boolean] Whether to expose the service's method signatures and
    #   schema via the `?list` reflection endpoint and the `?studio` (or empty query) Skir
    #   Studio web UI. Set to `false` in production if you do not want clients to inspect your
    #   service's schema or access Skir Studio. When `false`, requests to `?list`, `?studio`,
    #   or an empty query return HTTP 404. Defaults to `true`.
    # @param header_read_timeout_ms [Integer] Maximum time in milliseconds to receive an
    #   HTTP/1.1 request head or HTTP/2 connection preface before closing. Defaults to `30_000`.
    # @param idle_timeout_ms [Integer] Maximum time in milliseconds an idle connection
    #   (0 active streams) may remain open without data before closing cleanly. Defaults to `60_000`.
    # @param max_rapid_resets [Integer] Maximum client `RST_STREAM` frames allowed within
    #   a 10-second window on an HTTP/2 connection before sending `GOAWAY(ENHANCE_YOUR_CALM)`
    #   and closing. When `<= 0`, defaults to `[max_concurrent_streams * 2, 100].max`.
    sig do
      params(
        base_path: String,
        tls: T.nilable(T.any(TlsServerOptions, T::Hash[Symbol, T.untyped])),
        auth_extractor: T.nilable(
          T.any(
            T.proc.params(arg0: Skir::Headers).returns(AuthMeta),
            T.proc.params(arg0: Skir::Headers, arg1: ServerCallContext[AuthMeta]).returns(AuthMeta)
          )
        ),
        interceptors: T.nilable(T::Array[ServerInterceptor]),
        keep_unrecognized_values: T::Boolean,
        max_nesting_depth: Integer,
        can_send_unknown_error_message: T.any(
          T::Boolean,
          T.proc.params(arg0: ServerErrorInfo[AuthMeta]).returns(T::Boolean)
        ),
        error_logger: T.nilable(T.proc.params(arg0: ServerErrorInfo[AuthMeta]).void),
        max_receive_message_bytes: Integer,
        max_send_message_bytes: Integer,
        response_compression: T.nilable(String),
        min_compression_bytes: Integer,
        compression_codecs: T.nilable(T::Array[CompressionCodec]),
        max_concurrent_streams: Integer,
        enable_health_service: T::Boolean,
        enable_cors: T::Boolean,
        studio_app_js_url: String,
        expose_schema: T::Boolean,
        header_read_timeout_ms: Integer,
        idle_timeout_ms: Integer,
        max_rapid_resets: Integer
      ).void
    end
    def initialize(
      base_path: "/",
      tls: nil,
      auth_extractor: nil,
      interceptors: nil,
      keep_unrecognized_values: false,
      max_nesting_depth: 128,
      can_send_unknown_error_message: false,
      error_logger: nil,
      max_receive_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
      max_send_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
      response_compression: nil,
      min_compression_bytes: DEFAULT_MIN_COMPRESSION_BYTES,
      compression_codecs: nil,
      max_concurrent_streams: 256,
      enable_health_service: true,
      enable_cors: true,
      studio_app_js_url: DEFAULT_STUDIO_URL,
      expose_schema: true,
      header_read_timeout_ms: 30_000,
      idle_timeout_ms: 60_000,
      max_rapid_resets: 0
    )
      @base_path = T.let(normalize_base_path(base_path), String)
      @tls = T.let(tls ? TlsServerOptions.coerce(tls) : nil, T.nilable(TlsServerOptions))
      @ssl_context = T.let(@tls&.to_ssl_context, T.nilable(OpenSSL::SSL::SSLContext))
      @auth_extractor = T.let(
        auth_extractor,
        T.nilable(
          T.any(
            T.proc.params(arg0: Skir::Headers).returns(AuthMeta),
            T.proc.params(arg0: Skir::Headers, arg1: ServerCallContext[AuthMeta]).returns(AuthMeta)
          )
        )
      )
      @interceptors = T.let(interceptors ? interceptors.dup : [], T::Array[ServerInterceptor])
      @keep_unrecognized_values = T.let(keep_unrecognized_values, T::Boolean)
      @max_nesting_depth = T.let(max_nesting_depth, Integer)
      @can_send_unknown_error_message = T.let(
        can_send_unknown_error_message,
        T.any(T::Boolean, T.proc.params(arg0: ServerErrorInfo[AuthMeta]).returns(T::Boolean))
      )
      default_logger = Logger.new($stderr)
      @error_logger = T.let(
        error_logger || lambda do |info|
          default_logger.error("Error in method #{info.method.name}: #{info.error}")
        end,
        T.proc.params(arg0: ServerErrorInfo[AuthMeta]).void
      )
      @max_receive_message_bytes = T.let(max_receive_message_bytes, Integer)
      @max_send_message_bytes = T.let(max_send_message_bytes, Integer)
      @response_compression = T.let(response_compression, T.nilable(String))
      @min_compression_bytes = T.let(min_compression_bytes, Integer)
      @compression_registry = T.let(CompressionRegistry.new(compression_codecs), CompressionRegistry)
      @max_concurrent_streams = T.let([1, max_concurrent_streams].max, Integer)
      @enable_health_service = T.let(enable_health_service, T::Boolean)
      @enable_cors = T.let(enable_cors, T::Boolean)
      @studio_app_js_url = T.let(studio_app_js_url, String)
      @expose_schema = T.let(expose_schema, T::Boolean)
      @header_read_timeout_ms = T.let(header_read_timeout_ms, Integer)
      @idle_timeout_ms = T.let(idle_timeout_ms, Integer)
      @max_rapid_resets = T.let(
        max_rapid_resets.positive? ? max_rapid_resets : [@max_concurrent_streams * 2, 100].max,
        Integer
      )

      @methods_by_number = T.let({}, T::Hash[Integer, RegisteredMethod])
      @health_registry = T.let(HealthRegistry.new, HealthRegistry)

      @state_mutex = T.let(Mutex.new, Mutex)
      @drain_cv = T.let(ConditionVariable.new, ConditionVariable)
      @tcp_server = T.let(nil, T.nilable(TCPServer))
      @accept_thread = T.let(nil, T.nilable(Thread))
      @active_h2_drivers = T.let(Set.new, T::Set[H2ConnectionDriver])
      @active_h1_sockets = T.let(Set.new, T::Set[T.untyped])
      @in_flight_calls = T.let(0, Integer)
      @shutting_down = T.let(false, T::Boolean)
      @bound_address = T.let(nil, T.nilable(BoundServerAddress))

      if @enable_health_service
        register_internal_method(HealthCheckMethod, true) do |reqs, _ctx|
          service = take_single_request(reqs, HealthCheckMethod.name)
          [@health_registry.handle_check(T.cast(service, String))]
        end
        register_internal_method(HealthWatchMethod, true) do |reqs, ctx|
          Enumerator.new do |yielder|
            service = take_single_request(reqs, HealthWatchMethod.name)
            @health_registry.handle_watch(T.cast(service, String), ctx.cancel_token).each do |status|
              yielder << status
            end
          end
        end
      end
    end

    # Returns the currently bound address if listening, or `nil`.
    sig { returns(T.nilable(BoundServerAddress)) }
    def address
      @state_mutex.synchronize { @bound_address }
    end

    # Appends a server interceptor at runtime (before or after method registration).
    sig do
      params(
        interceptor: T.nilable(ServerInterceptor),
        blk: T.nilable(ServerInterceptor)
      ).returns(T.self_type)
    end
    def use(interceptor = nil, &blk)
      fn = interceptor || blk
      raise ArgumentError, "Server interceptor proc or block is required" if fn.nil?

      @interceptors << fn
      self
    end

    # Updates the serving health status reported by `skir.health.Check`,
    # `skir.health.Watch`, and `GET /healthz`.
    sig { params(service: String, status: ServingStatus).returns(T.self_type) }
    def set_health_status(service, status)
      @health_registry.set_status(service, status)
      self
    end

    # Registers a method implementation for any of the 4 RPC cardinalities
    # (`Skir::Method`, `Skir::ResponseStreamingMethod`,
    # `Skir::RequestStreamingMethod`, `Skir::BidiStreamingMethod`).
    #
    # Handlers accept `(request_or_requests)` or `(request_or_requests, context)`.
    # Streaming-response handlers return any `Enumerable` (e.g. `Array`,
    # `Enumerator`, or via {SkirRpc.using_stream_writer}).
    sig do
      params(
        method: Skir::AnyMethod,
        handler: T.nilable(T.proc.params(arg0: T.untyped, arg1: T.untyped).returns(T.untyped)),
        blk: T.nilable(T.proc.params(arg0: T.untyped, arg1: T.untyped).returns(T.untyped))
      ).returns(T.self_type)
    end
    def add_method(method, handler = nil, &blk)
      callable = handler || blk
      raise ArgumentError, "Method handler proc or block is required" if callable.nil?

      arity = callable.arity
      invoke_user = lambda do |input, ctx|
        if arity == 1
          T.unsafe(callable).call(input)
        else
          T.unsafe(callable).call(input, ctx)
        end
      end

      if method.request_stream && method.response_stream
        register_internal_method(method, false) do |reqs, ctx|
          out = invoke_user.call(reqs, ctx)
          ensure_enumerable_response(out, method.name)
        end
      elsif method.request_stream
        register_internal_method(method, false) do |reqs, ctx|
          Enumerator.new do |yielder|
            yielder << invoke_user.call(reqs, ctx)
          end
        end
      elsif method.response_stream
        register_internal_method(method, false) do |reqs, ctx|
          Enumerator.new do |yielder|
            single_req = take_single_request(reqs, method.name)
            out = invoke_user.call(single_req, ctx)
            ensure_enumerable_response(out, method.name).each do |item|
              yielder << item
            end
          end
        end
      else
        register_internal_method(method, false) do |reqs, ctx|
          Enumerator.new do |yielder|
            single_req = take_single_request(reqs, method.name)
            yielder << invoke_user.call(single_req, ctx)
          end
        end
      end
      self
    end

    # Starts listening for HTTP/2 and HTTP/1.1 RPC traffic on the configured port.
    #
    # @param port [Integer] TCP port (`0` selects an available ephemeral port). Defaults to `0`.
    # @param host [String] Host/interface to bind. Defaults to `"127.0.0.1"`.
    # @param base_path [String, nil] Optional override for `base_path`.
    # @return [BoundServerAddress]
    sig do
      params(
        port: Integer,
        host: String,
        base_path: T.nilable(String)
      ).returns(BoundServerAddress)
    end
    def listen(port: 0, host: "127.0.0.1", base_path: nil)
      @state_mutex.synchronize do
        raise RuntimeError, "RpcServer is already listening" unless @tcp_server.nil?

        @base_path = normalize_base_path(base_path) unless base_path.nil?
        @shutting_down = false
      end

      tcp = TCPServer.new(host, port)
      local_addr = tcp.addr
      bound_port = T.cast(local_addr[1], Integer)
      bound_ip = T.cast(local_addr[3], String)
      family = T.cast(local_addr[0], String)

      protocol = @tls.nil? ? "http" : "https"
      connect_host =
        if bound_ip == "0.0.0.0" || bound_ip == "::"
          "127.0.0.1"
        elsif family.include?("INET6") || bound_ip.include?(":")
          "[#{bound_ip}]"
        else
          bound_ip
        end
      path_part = @base_path == "/" ? "" : @base_path
      addr = BoundServerAddress.new(
        host: bound_ip,
        port: bound_port,
        base_path: @base_path,
        protocol: protocol,
        url: "#{protocol}://#{connect_host}:#{bound_port}#{path_part}"
      )

      accept_thr = Thread.new { run_accept_loop(tcp) }
      @state_mutex.synchronize do
        @tcp_server = tcp
        @accept_thread = accept_thr
        @bound_address = addr
      end
      addr
    end

    # Gracefully drains active RPCs (sending HTTP/2 `GOAWAY(NO_ERROR)` to
    # connected clients and setting overall health to `"NOT_SERVING"`) before
    # closing remaining sockets.
    #
    # @param grace_period_secs [Numeric] Maximum seconds to wait for in-flight
    #   calls to complete before force-closing remaining connections. Defaults to `5.0`.
    sig { params(grace_period_secs: Numeric).void }
    def shutdown(grace_period_secs: 5.0)
      tcp = T.let(nil, T.nilable(TCPServer))
      accept_thr = T.let(nil, T.nilable(Thread))
      drivers = T.let([], T::Array[H2ConnectionDriver])

      @state_mutex.synchronize do
        return if @tcp_server.nil? || @shutting_down

        @shutting_down = true
        tcp = @tcp_server
        accept_thr = @accept_thread
        @tcp_server = nil
        @accept_thread = nil
        @bound_address = nil
        drivers = @active_h2_drivers.to_a
      end

      @health_registry.set_status("", HealthStatus::NOT_SERVING)

      begin
        tcp&.close
      rescue IOError
        nil
      end
      accept_thr&.join(1.0)

      # Send graceful HTTP/2 GOAWAY(NO_ERROR) on all active HTTP/2 sessions.
      drivers.each do |driver|
        driver.enqueue do
          driver.conn.goaway(:no_error) unless driver.conn.closed?
        rescue StandardError
          nil
        end
      end

      # Wait up to grace_period_secs for all in-flight RPCs to complete.
      grace = grace_period_secs.to_f
      if grace.positive?
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + grace
        @state_mutex.synchronize do
          while @in_flight_calls.positive?
            rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            break if rem <= 0.0

            @drain_cv.wait(@state_mutex, rem)
          end
        end
      end

      # Give HTTP/2 drivers a brief moment to flush final END_STREAM / GOAWAY bytes,
      # then close any lingering sessions and HTTP/1.1 keep-alive sockets.
      remaining_drivers = T.let([], T::Array[H2ConnectionDriver])
      remaining_h1 = T.let([], T::Array[T.untyped])
      @state_mutex.synchronize do
        remaining_drivers = @active_h2_drivers.to_a
        @active_h2_drivers.clear
        remaining_h1 = @active_h1_sockets.to_a
        @active_h1_sockets.clear
      end

      remaining_drivers.each do |drv|
        begin
          drv.execute_sync {} unless drv.closed?
        rescue StandardError
          nil
        end
        drv.close_now
        drv.join(0.5)
      end

      remaining_h1.each do |sock|
        sock.close unless sock.closed?
      rescue StandardError
        nil
      end
    end

    private

    sig do
      params(
        method: Skir::AnyMethod,
        builtin: T::Boolean,
        invoke_stream: T.proc.params(
          arg0: T::Enumerable[T.untyped],
          arg1: ServerCallContext[T.untyped]
        ).returns(T::Enumerable[T.untyped])
      ).void
    end
    def register_internal_method(method, builtin, &invoke_stream)
      if @methods_by_number.key?(method.number)
        raise ArgumentError, "Method with number #{method.number} ('#{method.name}') is already registered"
      end

      @methods_by_number[method.number] = RegisteredMethod.new(
        method: method,
        builtin: builtin,
        invoke_stream: invoke_stream
      )
    end

    sig { params(out: T.untyped, method_name: String).returns(T::Enumerable[T.untyped]) }
    def ensure_enumerable_response(out, method_name)
      if !out.is_a?(String) && out.is_a?(Enumerable)
        return out
      end

      raise TypeError, "Streaming handler for '#{method_name}' must return an Enumerable (got #{out.class})"
    end

    sig { params(reqs: T::Enumerable[T.untyped], method_name: String).returns(T.untyped) }
    def take_single_request(reqs, method_name)
      got_one = T.let(false, T::Boolean)
      first_val = T.let(nil, T.untyped)
      reqs.each do |item|
        if got_one
          raise Skir::RpcError.new(
            "invalid_argument",
            "Method '#{method_name}' expects a single request message, received multiple"
          )
        end
        first_val = item
        got_one = true
      end
      unless got_one
        raise Skir::RpcError.new(
          "invalid_argument",
          "Method '#{method_name}' received an empty request stream"
        )
      end
      first_val
    end

    sig { void }
    def on_call_start
      @state_mutex.synchronize { @in_flight_calls += 1 }
    end

    sig { void }
    def on_call_end
      @state_mutex.synchronize do
        @in_flight_calls = [0, @in_flight_calls - 1].max
        @drain_cv.broadcast if @in_flight_calls.zero?
      end
    end

    # ==========================================================================
    # Single-Port Accept & Protocol Demultiplexing
    # ==========================================================================

    sig { params(tcp_server: TCPServer).void }
    def run_accept_loop(tcp_server)
      loop do
        raw_sock =
          begin
            tcp_server.accept
          rescue IOError, Errno::EBADF, Errno::EINVAL
            break
          end

        begin
          raw_sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
        rescue StandardError
          nil
        end

        Thread.new(raw_sock) do |tcp_sock|
          handle_accepted_socket(tcp_sock)
        end
      end
    end

    sig { params(tcp_sock: TCPSocket).void }
    def handle_accepted_socket(tcp_sock)
      head_timeout = @header_read_timeout_ms.positive? ? (@header_read_timeout_ms / 1000.0) : 10.0
      ssl_ctx = @ssl_context
      if !ssl_ctx.nil?
        ssl_sock = OpenSSL::SSL::SSLSocket.new(tcp_sock, ssl_ctx)
        ssl_sock.sync_close = true
        unless perform_tls_handshake(ssl_sock, head_timeout)
          close_quietly(ssl_sock)
          return
        end
        alpn = ssl_sock.respond_to?(:alpn_protocol) ? T.unsafe(ssl_sock).alpn_protocol : nil
        if alpn == "h2"
          serve_http2_connection(ssl_sock, "".b)
        else
          serve_http1_connection(ssl_sock, "".b)
        end
      else
        peeked = read_cleartext_preface_prefix(tcp_sock, head_timeout)
        if peeked.nil? || peeked.empty?
          close_quietly(tcp_sock)
          return
        end
        if peeked == H2_PREFACE_PREFIX
          serve_http2_connection(tcp_sock, peeked)
        else
          serve_http1_connection(tcp_sock, peeked)
        end
      end
    rescue StandardError
      close_quietly(tcp_sock)
    end

    sig { params(ssl_sock: OpenSSL::SSL::SSLSocket, timeout_secs: Float).returns(T::Boolean) }
    def perform_tls_handshake(ssl_sock, timeout_secs)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_secs
      loop do
        res = T.unsafe(ssl_sock).accept_nonblock(exception: false)
        case res
        when :wait_readable
          rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return false if rem <= 0.0 || IO.select([ssl_sock.to_io], nil, nil, rem).nil?
        when :wait_writable
          rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return false if rem <= 0.0 || IO.select(nil, [ssl_sock.to_io], nil, rem).nil?
        else
          return true
        end
      end
    rescue OpenSSL::SSL::SSLError, IOError, SystemCallError
      false
    end

    sig { params(tcp_sock: TCPSocket, timeout_secs: Float).returns(T.nilable(String)) }
    def read_cleartext_preface_prefix(tcp_sock, timeout_secs)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_secs
      buf = +"".b
      while buf.bytesize < 4
        rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if rem <= 0.0 || IO.select([tcp_sock], nil, nil, rem).nil?

        chunk = T.unsafe(tcp_sock).read_nonblock(4 - buf.bytesize, exception: false)
        case chunk
        when String
          return nil if chunk.empty?

          buf << chunk
          # If bytes already diverge from "PRI ", no need to wait for 4 bytes (e.g. "GET")
          break unless H2_PREFACE_PREFIX.start_with?(buf)
        when :wait_readable
          next
        when nil
          return buf.empty? ? nil : buf
        end
      end
      buf
    rescue IOError, SystemCallError
      nil
    end

    # ==========================================================================
    # HTTP/2 Session & Stream Handling
    # ==========================================================================

    sig { params(socket: H2ConnectionDriver::RawSocket, initial_bytes: String).void }
    def serve_http2_connection(socket, initial_bytes)
      peer_str = extract_peer_string(socket)
      peer_cert = extract_peer_certificate(socket)

      h2_server = HardenedH2Server.new(
        settings_max_concurrent_streams: @max_concurrent_streams,
        settings_initial_window_size: 1_048_576
      )

      seen_stream_ids = T.let(Set.new, T::Set[Integer])
      open_stream_cancels = T.let({}, T::Hash[Integer, CancelToken])
      open_stream_queues = T.let({}, T::Hash[Integer, StreamQueue[String]])
      rst_window_start = T.let(0.0, Float)
      rst_count_in_window = T.let(0, Integer)

      driver = T.let(nil, T.nilable(H2ConnectionDriver))
      driver = H2ConnectionDriver.new(
        socket: socket,
        conn: h2_server,
        initial_inbound_bytes: initial_bytes,
        header_read_timeout_ms: @header_read_timeout_ms,
        idle_timeout_ms: @idle_timeout_ms,
        on_disconnect: lambda do |_err|
          d = driver
          @state_mutex.synchronize { @active_h2_drivers.delete(d) } if d
          open_stream_queues.each_value do |q|
            q.abort(Skir::RpcError.new("cancelled", "Client HTTP/2 connection closed"))
          end
          open_stream_cancels.each_value do |tok|
            tok.cancel("Client HTTP/2 connection closed")
          end
          open_stream_queues.clear
          open_stream_cancels.clear
        end
      )

      @state_mutex.synchronize { @active_h2_drivers.add(driver) }

      # CVE-2023-44487 Rapid Reset (RST_STREAM flood) guard
      h2_server.on(:frame_received) do |frame_raw|
        frame = T.cast(frame_raw, T::Hash[Symbol, T.untyped])
        next unless frame[:type] == :rst_stream

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC).to_f
        if rst_window_start == 0.0 || (now - rst_window_start) >= RAPID_RESET_WINDOW_SECS
          rst_window_start = now
          rst_count_in_window = 0
        end
        rst_count_in_window += 1
        if rst_count_in_window > @max_rapid_resets
          begin
            h2_server.goaway(:enhance_your_calm, "Rapid reset limit exceeded") unless h2_server.closed?
          rescue StandardError
            nil
          end
          driver.close_now
        end
      end

      h2_server.on(:stream) do |raw_stream|
        stream = T.cast(raw_stream, HTTP2::Stream)
        next if seen_stream_ids.include?(stream.id)

        seen_stream_ids.add(stream.id)

        # Bug #12 prevention: attach :headers, :data, :half_close, and :close
        # synchronously on the HTTP/2 I/O thread BEFORE any further frames parse!
        req_headers = T.let([], T::Array[[String, String]])
        inbound_chunks = StreamQueue[String].new(high_water_mark: 64)
        peer_cancel = CancelToken.new
        worker_launched = T.let(false, T::Boolean)
        refused = T.let(false, T::Boolean)
        response_finished_mutex = Mutex.new
        response_finished = T.let(false, T::Boolean)

        stream.on(:headers) do |hdrs_raw|
          next if refused

          hdr_list = T.cast(hdrs_raw, T::Array[[String, String]])
          hdr_list.each { |pair| req_headers << [pair[0].downcase, pair[1]] }
          unless worker_launched
            if open_stream_cancels.size >= @max_concurrent_streams
              refused = true
              begin
                stream.refuse
              rescue StandardError
                nil
              end
              next
            end

            worker_launched = true
            open_stream_cancels[stream.id] = peer_cancel
            open_stream_queues[stream.id] = inbound_chunks
            # Note: if initial HEADERS frame carried END_STREAM (e.g. GET),
            # stream.rb transitions through :half_closing AFTER emitting :headers,
            # which triggers :half_close right below!
            headers_snapshot = req_headers.dup
            Thread.new do
              handle_http2_stream(
                driver: driver,
                stream: stream,
                raw_headers: headers_snapshot,
                inbound_chunks: inbound_chunks,
                peer_cancel: peer_cancel,
                peer_str: peer_str,
                peer_cert: peer_cert,
                mark_response_finished: lambda do
                  response_finished_mutex.synchronize { response_finished = true }
                end
              )
            end
          end
        end

        stream.on(:data) do |chunk_raw|
          next if refused

          chunk = T.cast(chunk_raw, String)
          inbound_chunks.push_nonblock(chunk.b) unless chunk.empty?
        end

        stream.on(:half_close) do |_unused|
          next if refused

          inbound_chunks.close if stream.state == :half_closed_remote
        end

        stream.on(:close) do |err_sym|
          open_stream_cancels.delete(stream.id)
          open_stream_queues.delete(stream.id)
          next if refused

          done = response_finished_mutex.synchronize { response_finished }
          if !done && (stream.closed == :remote_rst || err_sym == :cancel)
            cancel_err = Skir::RpcError.new("cancelled", "Client cancelled HTTP/2 stream")
            inbound_chunks.abort(cancel_err)
            peer_cancel.cancel(cancel_err)
          else
            inbound_chunks.close
          end
        end
      end

      driver.start
      driver.join
    end

    sig do
      params(
        driver: H2ConnectionDriver,
        stream: HTTP2::Stream,
        raw_headers: T::Array[[String, String]],
        inbound_chunks: StreamQueue[String],
        peer_cancel: CancelToken,
        peer_str: String,
        peer_cert: T.nilable(OpenSSL::X509::Certificate),
        mark_response_finished: T.proc.void
      ).void
    end
    def handle_http2_stream(
      driver:,
      stream:,
      raw_headers:,
      inbound_chunks:,
      peer_cancel:,
      peer_str:,
      peer_cert:,
      mark_response_finished:
    )
      pseudo = T.let({}, T::Hash[String, String])
      content_type = T.let(nil, T.nilable(String))
      content_length = T.let(nil, T.nilable(Integer))
      host_hdr = T.let("", String)
      raw_headers.each do |k, v|
        if k.start_with?(":")
          pseudo[k] = v
        elsif k == "content-type"
          content_type ||= v
        elsif k == "content-length"
          if content_length.nil? && /\A\d+\z/.match?(v.strip)
            content_length = v.strip.to_i
          end
        elsif k == "host"
          host_hdr = v if host_hdr.empty?
        end
      end

      http_method = (pseudo[":method"] || "GET").upcase
      raw_path = pseudo[":path"] || "/"
      authority = pseudo[":authority"] || host_hdr
      pathname, raw_query = split_path_and_query(raw_path)

      if http_method == "OPTIONS" && @enable_cors
        mark_response_finished.call
        send_h2_full_response(driver, stream, 204, cors_header_pairs, "".b)
        return
      end

      if http_method == "GET" && @enable_health_service && health_http_path?(pathname)
        mark_response_finished.call
        status_code, body = handle_healthz_query(raw_query)
        hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
        send_h2_full_response(driver, stream, status_code, hdrs, body)
        return
      end

      if http_method == "POST" && Framing.framed_content_type?(content_type)
        stream_ended = T.let(false, T::Boolean)
        stream_end_mutex = Mutex.new

        adapter = FramedTransportAdapter.new(
          raw_headers: raw_headers,
          pathname: pathname,
          peer: peer_str,
          authority: authority,
          tls_peer_certificate: peer_cert,
          inbound_chunks: inbound_chunks,
          peer_cancel_token: peer_cancel,
          is_closed_fn: lambda do
            driver.closed? || stream_end_mutex.synchronize { stream_ended } || peer_cancel.cancelled?
          end,
          send_initial_headers_fn: lambda do |extra_pairs|
            driver.enqueue do
              if !stream.closed?
                out_pairs = [[":status", "200"]] + extra_pairs
                stream.headers(out_pairs, end_stream: false)
              end
            rescue StandardError
              nil
            end
          end,
          write_frame_fn: lambda do |frame_bytes, cancel_tok|
            driver.wait_for_outbound_drain(cancel_tok)
            driver.enqueue do
              stream.data(frame_bytes, end_stream: false) unless stream.closed?
            rescue StandardError
              nil
            end
          end,
          end_stream_fn: lambda do
            mark_response_finished.call
            already = stream_end_mutex.synchronize do
              prev = stream_ended
              stream_ended = true
              prev
            end
            unless already
              driver.enqueue do
                stream.data("".b, end_stream: true) unless stream.closed?
              rescue StandardError
                nil
              end
            end
          end
        )

        execute_framed_call(adapter)
        return
      end

      # Unconditional HTTP/1.1 Simple Unary protocol over HTTP/2 on basePath.
      if matches_base_path?(pathname)
        req_body =
          if http_method == "GET"
            begin
              decode_uri_component(raw_query)
            rescue ArgumentError
              mark_response_finished.call
              send_h2_plain_response(driver, stream, 400, "bad request: invalid query encoding")
              return
            end
          elsif http_method == "POST"
            if !content_length.nil? && content_length > @max_receive_message_bytes
              mark_response_finished.call
              send_h2_plain_response(driver, stream, 413, "Payload Too Large")
              return
            end
            begin
              collect_bounded_utf8_body(inbound_chunks)
            rescue Skir::RpcError => e
              mark_response_finished.call
              code = e.code == "resource_exhausted" ? 413 : 400
              send_h2_plain_response(driver, stream, code, e.message)
              return
            end
          else
            mark_response_finished.call
            send_h2_plain_response(driver, stream, 405, "Method Not Allowed")
            return
          end

        status_code, resp_ct, resp_body, extra_hdrs = execute_simple_request(
          req_body: req_body,
          raw_headers: raw_headers,
          peer: peer_str,
          authority: authority,
          tls_peer_certificate: peer_cert
        )
        mark_response_finished.call
        hdrs = [["content-type", resp_ct]] + extra_hdrs + cors_header_pairs
        send_h2_full_response(driver, stream, status_code, hdrs, resp_body)
        return
      end

      mark_response_finished.call
      send_h2_plain_response(driver, stream, 404, "Not Found")
    end

    sig do
      params(
        driver: H2ConnectionDriver,
        stream: HTTP2::Stream,
        status: Integer,
        header_pairs: T::Array[[String, String]],
        body: String
      ).void
    end
    def send_h2_full_response(driver, stream, status, header_pairs, body)
      raw = body.b
      driver.enqueue do
        next if stream.closed?

        all_hdrs = [[":status", status.to_s]] + header_pairs
        if raw.empty?
          stream.headers(all_hdrs, end_stream: true)
        else
          stream.headers(all_hdrs, end_stream: false)
          stream.data(raw, end_stream: true)
        end
      rescue StandardError
        nil
      end
    end

    sig { params(driver: H2ConnectionDriver, stream: HTTP2::Stream, status: Integer, body: String).void }
    def send_h2_plain_response(driver, stream, status, body)
      hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
      send_h2_full_response(driver, stream, status, hdrs, body)
    end

    sig { params(chunks: StreamQueue[String]).returns(String) }
    def collect_bounded_utf8_body(chunks)
      buf = +"".b
      chunks.each do |chunk|
        if buf.bytesize + chunk.bytesize > @max_receive_message_bytes
          raise Skir::RpcError.new(
            "resource_exhausted",
            "Request body exceeds maximum size (#{@max_receive_message_bytes} bytes)"
          )
        end
        buf << chunk
      end
      buf.force_encoding(Encoding::UTF_8).scrub("\uFFFD")
    end

    # ==========================================================================
    # HTTP/1.1 Connection Handling (Framed Chunked + Simple Unary + Keep-Alive)
    # ==========================================================================

    sig { params(socket: H2ConnectionDriver::RawSocket, initial_bytes: String).void }
    def serve_http1_connection(socket, initial_bytes)
      @state_mutex.synchronize { @active_h1_sockets.add(socket) }
      peer_str = extract_peer_string(socket)
      peer_cert = extract_peer_certificate(socket)
      reader_buf = +initial_bytes.b
      requests_handled = T.let(0, Integer)

      begin
        until @state_mutex.synchronize { @shutting_down }
          req_head = read_http1_request_head(socket, reader_buf, is_first_request: requests_handled.zero?)
          if req_head == :headers_too_large
            hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
            write_http1_simple_response(socket, 431, hdrs, "Request Header Fields Too Large", false)
            break
          end
          break if req_head.nil?

          requests_handled += 1
          http_method, raw_target, http_version, raw_headers = T.cast(
            req_head,
            [String, String, String, T::Array[[String, String]]]
          )
          pathname, raw_query = split_path_and_query(raw_target)
          hdr_map = Skir::Headers.new(raw_headers)
          conn_hdr = (hdr_map.get("connection") || "").downcase
          keep_alive =
            if http_version == "HTTP/1.0"
              conn_hdr.include?("keep-alive")
            else
              !conn_hdr.include?("close")
            end

          if http_method == "OPTIONS" && @enable_cors
            drain_http1_unused_body(socket, reader_buf, hdr_map)
            write_http1_simple_response(socket, 204, cors_header_pairs, "".b, keep_alive)
            break unless keep_alive
            next
          end

          if http_method == "GET" && @enable_health_service && health_http_path?(pathname)
            status_code, body = handle_healthz_query(raw_query)
            hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
            write_http1_simple_response(socket, status_code, hdrs, body, keep_alive)
            break unless keep_alive
            next
          end

          content_type = hdr_map.get("content-type")
          if http_method == "POST" && Framing.framed_content_type?(content_type)
            handle_http1_framed_call(
              socket: socket,
              reader_buf: reader_buf,
              raw_headers: raw_headers,
              hdr_map: hdr_map,
              pathname: pathname,
              peer_str: peer_str,
              peer_cert: peer_cert,
              keep_alive: keep_alive
            )
            break unless keep_alive
            next
          end

          unless matches_base_path?(pathname)
            drain_http1_unused_body(socket, reader_buf, hdr_map)
            hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
            write_http1_simple_response(socket, 404, hdrs, "Not Found", false)
            break
          end

          req_body =
            if http_method == "GET"
              begin
                decode_uri_component(raw_query)
              rescue ArgumentError
                hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
                write_http1_simple_response(socket, 400, hdrs, "bad request: invalid query encoding", false)
                break
              end
            elsif http_method == "POST"
              body_bytes = read_http1_full_body(socket, reader_buf, hdr_map, @max_receive_message_bytes)
              if body_bytes == :too_large
                hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
                write_http1_simple_response(socket, 413, hdrs, "Payload Too Large", false)
                break
              elsif body_bytes.nil?
                hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
                write_http1_simple_response(socket, 400, hdrs, "bad request: failed to read request body", false)
                break
              else
                T.cast(body_bytes, String).force_encoding(Encoding::UTF_8).scrub("\uFFFD")
              end
            else
              drain_http1_unused_body(socket, reader_buf, hdr_map)
              hdrs = [["content-type", "text/plain; charset=utf-8"]] + cors_header_pairs
              write_http1_simple_response(socket, 405, hdrs, "Method Not Allowed", false)
              break
            end

          authority = hdr_map.get("host") || ""
          status_code, resp_ct, resp_body, extra_hdrs = execute_simple_request(
            req_body: req_body,
            raw_headers: raw_headers,
            peer: peer_str,
            authority: authority,
            tls_peer_certificate: peer_cert
          )
          hdrs = [["content-type", resp_ct]] + extra_hdrs + cors_header_pairs
          write_http1_simple_response(socket, status_code, hdrs, resp_body, keep_alive)
          break unless keep_alive
        end
      rescue StandardError
        nil
      ensure
        @state_mutex.synchronize { @active_h1_sockets.delete(socket) }
        close_quietly(socket)
      end
    end

    sig do
      params(
        socket: H2ConnectionDriver::RawSocket,
        reader_buf: String,
        raw_headers: T::Array[[String, String]],
        hdr_map: Skir::Headers,
        pathname: String,
        peer_str: String,
        peer_cert: T.nilable(OpenSSL::X509::Certificate),
        keep_alive: T::Boolean
      ).void
    end
    def handle_http1_framed_call(
      socket:,
      reader_buf:,
      raw_headers:,
      hdr_map:,
      pathname:,
      peer_str:,
      peer_cert:,
      keep_alive:
    )
      inbound_chunks = StreamQueue[String].new(high_water_mark: 64)
      peer_cancel = CancelToken.new
      write_mutex = Mutex.new
      closed = T.let(false, T::Boolean)
      headers_flushed = T.let(false, T::Boolean)

      # Read the HTTP/1.1 request body into inbound_chunks before or concurrently.
      # Note: On a single socket (especially SSLSocket), reading the request body
      # first when Content-Length is finite avoids concurrent SSL_read/SSL_write;
      # for chunked HTTP/1.1 streaming requests over TCP, we stream chunks cleanly.
      te = (hdr_map.get("transfer-encoding") || "").downcase
      if !te.include?("chunked")
        body_res = read_http1_full_body(socket, reader_buf, hdr_map, @max_receive_message_bytes * 4)
        if body_res.is_a?(String)
          inbound_chunks.push_nonblock(body_res) unless body_res.empty?
          inbound_chunks.close
        else
          inbound_chunks.abort(Skir::RpcError.new("invalid_argument", "Failed to read HTTP/1.1 framed body"))
        end
      elsif socket.is_a?(TCPSocket)
        Thread.new do
          stream_http1_chunked_body(socket, reader_buf, inbound_chunks)
        rescue StandardError => e
          peer_cancel.cancel("Client disconnected")
          inbound_chunks.abort(e)
        end
      else
        body_res = read_http1_full_body(socket, reader_buf, hdr_map, @max_receive_message_bytes * 4)
        if body_res.is_a?(String)
          inbound_chunks.push_nonblock(body_res) unless body_res.empty?
          inbound_chunks.close
        else
          inbound_chunks.abort(Skir::RpcError.new("invalid_argument", "Failed to read HTTP/1.1 framed body"))
        end
      end

      adapter = FramedTransportAdapter.new(
        raw_headers: raw_headers,
        pathname: pathname,
        peer: peer_str,
        authority: hdr_map.get("host") || "",
        tls_peer_certificate: peer_cert,
        inbound_chunks: inbound_chunks,
        peer_cancel_token: peer_cancel,
        is_closed_fn: -> { write_mutex.synchronize { closed } },
        send_initial_headers_fn: lambda do |extra_pairs|
          write_mutex.synchronize do
            next if closed || headers_flushed

            headers_flushed = true
            lines = ["HTTP/1.1 200 OK"]
            lines << "cache-control: no-store"
            lines << "x-content-type-options: nosniff"
            lines << "transfer-encoding: chunked"
            lines << (keep_alive ? "connection: keep-alive" : "connection: close")
            extra_pairs.each do |k, v|
              next if k == "transfer-encoding" || k == "connection" || k == "content-length"

              lines << "#{k}: #{v}"
            end
            head_bytes = (lines.join("\r\n") + "\r\n\r\n").b
            begin
              socket.write(head_bytes)
              socket.flush if socket.respond_to?(:flush)
            rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
              closed = true
              peer_cancel.cancel("Client disconnected")
            end
          end
        end,
        write_frame_fn: lambda do |frame_bytes, _cancel_tok|
          next if frame_bytes.empty?

          write_mutex.synchronize do
            next if closed

            chunk_pkt = +"#{frame_bytes.bytesize.to_s(16)}\r\n".b
            chunk_pkt << frame_bytes.b
            chunk_pkt << "\r\n".b
            begin
              socket.write(chunk_pkt)
              socket.flush if socket.respond_to?(:flush)
            rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
              closed = true
              peer_cancel.cancel("Client disconnected")
            end
          end
        end,
        end_stream_fn: lambda do
          write_mutex.synchronize do
            next if closed

            closed = true
            if headers_flushed
              begin
                socket.write("0\r\n\r\n".b)
                socket.flush if socket.respond_to?(:flush)
              rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
                peer_cancel.cancel("Client disconnected")
              end
            end
          end
        end
      )

      execute_framed_call(adapter)
    end

    sig do
      params(
        socket: H2ConnectionDriver::RawSocket,
        buf: String,
        is_first_request: T::Boolean
      ).returns(T.nilable(T.any(Symbol, [String, String, String, T::Array[[String, String]]])))
    end
    def read_http1_request_head(socket, buf, is_first_request: true)
      if !is_first_request && buf.empty?
        idle_secs = @idle_timeout_ms.positive? ? (@idle_timeout_ms / 1000.0) : 60.0
        first_chunk = read_socket_chunk(socket, idle_secs)
        return nil if first_chunk.nil? || first_chunk.empty?

        buf << first_chunk
      end

      head_timeout = @header_read_timeout_ms.positive? ? (@header_read_timeout_ms / 1000.0) : 30.0
      header_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + head_timeout

      idx = T.let(buf.index("\r\n\r\n"), T.nilable(Integer))
      while idx.nil?
        return :headers_too_large if buf.bytesize > MAX_H1_HEADER_BYTES

        rem = header_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if rem <= 0.0

        chunk = read_socket_chunk(socket, rem)
        return nil if chunk.nil? || chunk.empty?

        buf << chunk
        idx = buf.index("\r\n\r\n")
      end
      return :headers_too_large if idx > MAX_H1_HEADER_BYTES

      raw_head = T.must(buf.byteslice(0, idx))
      rest_offset = idx + 4
      remainder = T.must(buf.byteslice(rest_offset, buf.bytesize - rest_offset))
      buf.replace(remainder)

      lines = raw_head.split("\r\n")
      req_line = lines.shift
      return nil if req_line.nil? || req_line.empty?

      parts = req_line.split(" ", 3)
      return nil if parts.length < 2

      http_method = T.must(parts[0]).upcase
      raw_target = T.must(parts[1])
      http_version = parts[2] || "HTTP/1.1"

      headers = T.let([], T::Array[[String, String]])
      lines.each do |line|
        colon = line.index(":")
        next if colon.nil? || colon <= 0

        k = T.must(line[0...colon]).strip.downcase
        v = (line[(colon + 1)..] || "").strip
        headers << [k, v]
      end

      [http_method, raw_target, http_version, headers]
    end

    sig do
      params(
        socket: H2ConnectionDriver::RawSocket,
        buf: String,
        hdr_map: Skir::Headers,
        max_bytes: Integer
      ).returns(T.nilable(T.any(String, Symbol)))
    end
    def read_http1_full_body(socket, buf, hdr_map, max_bytes)
      te = (hdr_map.get("transfer-encoding") || "").downcase
      if te.include?("chunked")
        out = +"".b
        loop do
          rn_idx = T.let(buf.index("\r\n"), T.nilable(Integer))
          while rn_idx.nil?
            return nil if buf.bytesize > 8192

            chunk = read_socket_chunk(socket, 30.0)
            return nil if chunk.nil?

            buf << chunk
            rn_idx = buf.index("\r\n")
          end
          size_line = T.must(buf.byteslice(0, rn_idx))
          buf.replace(T.must(buf.byteslice(rn_idx + 2, buf.bytesize - rn_idx - 2)))
          hex_part = (size_line.split(";", 2)[0] || "").strip
          return nil if hex_part.empty? || !/\A[0-9a-fA-F]+\z/.match?(hex_part)
          return :too_large if hex_part.bytesize > 15

          chunk_size = hex_part.to_i(16)
          if chunk_size.zero?
            # Consume trailing CRLF / optional trailers up to empty line
            if buf.start_with?("\r\n")
              buf.replace(T.must(buf.byteslice(2, buf.bytesize - 2)))
            else
              tr_end = T.let(buf.index("\r\n\r\n"), T.nilable(Integer))
              while tr_end.nil?
                c = read_socket_chunk(socket, 10.0)
                break if c.nil?

                buf << c
                tr_end = buf.index("\r\n\r\n")
              end
              if tr_end
                buf.replace(T.must(buf.byteslice(tr_end + 4, buf.bytesize - tr_end - 4)))
              end
            end
            break
          end
          return :too_large if out.bytesize + chunk_size > max_bytes

          while buf.bytesize < chunk_size + 2
            c = read_socket_chunk(socket, 30.0)
            return nil if c.nil?

            buf << c
          end
          out << T.must(buf.byteslice(0, chunk_size))
          buf.replace(T.must(buf.byteslice(chunk_size + 2, buf.bytesize - chunk_size - 2)))
        end
        return out
      end

      cl_str = hdr_map.get("content-length")
      return "".b if cl_str.nil? || cl_str.empty?

      len = cl_str.to_i
      return "".b if len <= 0
      return :too_large if len > max_bytes

      while buf.bytesize < len
        chunk = read_socket_chunk(socket, 30.0)
        return nil if chunk.nil?

        buf << chunk
      end
      body = T.must(buf.byteslice(0, len))
      buf.replace(T.must(buf.byteslice(len, buf.bytesize - len)))
      body
    end

    sig { params(socket: TCPSocket, buf: String, queue: StreamQueue[String]).void }
    def stream_http1_chunked_body(socket, buf, queue)
      loop do
        rn_idx = T.let(buf.index("\r\n"), T.nilable(Integer))
        while rn_idx.nil?
          chunk = read_socket_chunk(socket, 60.0)
          if chunk.nil?
            queue.abort(Skir::RpcError.new("data_loss", "Truncated HTTP/1.1 chunked request stream"))
            return
          end
          buf << chunk
          rn_idx = buf.index("\r\n")
        end
        size_line = T.must(buf.byteslice(0, rn_idx))
        buf.replace(T.must(buf.byteslice(rn_idx + 2, buf.bytesize - rn_idx - 2)))
        chunk_size = (size_line.split(";", 2)[0] || "0").strip.to_i(16)
        if chunk_size.zero?
          if buf.start_with?("\r\n")
            buf.replace(T.must(buf.byteslice(2, buf.bytesize - 2)))
          end
          queue.close
          return
        end
        while buf.bytesize < chunk_size + 2
          c = read_socket_chunk(socket, 60.0)
          if c.nil?
            queue.abort(Skir::RpcError.new("data_loss", "Truncated HTTP/1.1 chunked request stream"))
            return
          end
          buf << c
        end
        piece = T.must(buf.byteslice(0, chunk_size))
        buf.replace(T.must(buf.byteslice(chunk_size + 2, buf.bytesize - chunk_size - 2)))
        queue.push_nonblock(piece)
      end
    end

    sig { params(socket: H2ConnectionDriver::RawSocket, buf: String, hdr_map: Skir::Headers).void }
    def drain_http1_unused_body(socket, buf, hdr_map)
      read_http1_full_body(socket, buf, hdr_map, @max_receive_message_bytes)
    rescue StandardError
      nil
    end

    sig { params(socket: H2ConnectionDriver::RawSocket, timeout_secs: Float).returns(T.nilable(String)) }
    def read_socket_chunk(socket, timeout_secs)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_secs
      raw_io = socket.is_a?(OpenSSL::SSL::SSLSocket) ? socket.to_io : socket
      loop do
        res = T.unsafe(socket).read_nonblock(16_384, exception: false)
        case res
        when String
          return res.empty? ? nil : res.b
        when :wait_readable
          rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return nil if rem <= 0.0 || IO.select([raw_io], nil, nil, rem).nil?
        when :wait_writable
          rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return nil if rem <= 0.0 || IO.select(nil, [raw_io], nil, rem).nil?
        when nil
          return nil
        end
      end
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end

    sig do
      params(
        socket: H2ConnectionDriver::RawSocket,
        status: Integer,
        header_pairs: T::Array[[String, String]],
        body: String,
        keep_alive: T::Boolean
      ).void
    end
    def write_http1_simple_response(socket, status, header_pairs, body, keep_alive)
      raw_body = body.b
      reason = http_status_reason(status)
      lines = ["HTTP/1.1 #{status} #{reason}"]
      header_pairs.each do |k, v|
        next if k == "content-length" || k == "connection"

        lines << "#{k}: #{v}"
      end
      lines << "content-length: #{raw_body.bytesize}" unless status == 204
      lines << (keep_alive ? "connection: keep-alive" : "connection: close")
      pkt = +(lines.join("\r\n") + "\r\n\r\n").b
      pkt << raw_body unless status == 204 || raw_body.empty?
      socket.write(pkt)
      socket.flush if socket.respond_to?(:flush)
    end

    # ==========================================================================
    # Unified Framed Call Execution Engine (HTTP/2 & HTTP/1.1 Chunked)
    # ==========================================================================

    sig { params(adapter: FramedTransportAdapter).void }
    def execute_framed_call(adapter)
      if @state_mutex.synchronize { @shutting_down }
        send_early_framed_error(adapter, Skir::RpcError.new("unavailable", "Server is shutting down"))
        return
      end

      on_call_start
      deadline_thread = T.let(nil, T.nilable(Thread))
      unsub_peer_cancel = T.let(nil, T.nilable(T.proc.void))

      begin
        # 1. Parse framed subpath & resolve method descriptor.
        registered =
          begin
            parsed_path = parse_framed_subpath(adapter.pathname)
            if parsed_path.nil?
              raise Skir::RpcError.new("unimplemented", "Invalid SkirRPC endpoint path '#{adapter.pathname}'")
            end

            resolve_method_by_number_or_name(parsed_path[1], parsed_path[0])
          rescue Skir::RpcError => e
            send_early_framed_error(adapter, e)
            return
          rescue StandardError => e
            send_early_framed_error(adapter, Skir::RpcError.new("invalid_argument", e.message))
            return
          end

        request_headers = headers_from_raw_pairs(adapter.raw_headers)

        # 2. Negotiate inbound & outbound compression codecs.
        req_encoding = request_headers.get("skir-encoding")
        inbound_codec = @compression_registry.get(req_encoding)
        if inbound_codec.nil?
          send_early_framed_error(
            adapter,
            Skir::RpcError.new("unimplemented", "Unsupported request compression encoding '#{req_encoding}'")
          )
          return
        end

        accept_encoding = request_headers.get("skir-accept-encoding")
        outbound_codec = resolve_outbound_codec(accept_encoding)

        # 3. Parse `skir-timeout` & set up cooperative cancellation + deadline timer.
        call_cancel = CancelToken.new
        raw_timeout = request_headers.get("skir-timeout") || request_headers.get("grpc-timeout")
        timeout_ms = WireTimeout.parse_timeout_header(raw_timeout)
        deadline_epoch_ms = timeout_ms ? ((Time.now.to_f * 1000.0) + timeout_ms) : nil

        if timeout_ms
          timeout_secs = [0.001, timeout_ms / 1000.0].max
          deadline_thread = Thread.new do
            sleep(timeout_secs)
            call_cancel.cancel(Skir::RpcError.new("deadline_exceeded", "Deadline exceeded (#{timeout_ms.round}ms)"))
          end
        end

        response_completed = T.let(false, T::Boolean)
        unsub_peer_cancel = adapter.peer_cancel_token.add_callback do
          unless response_completed
            call_cancel.cancel(
              adapter.peer_cancel_token.reason || Skir::RpcError.new("cancelled", "Client cancelled stream")
            )
          end
        end

        # 4. Construct ServerCallContext & run auth_extractor.
        response_headers = Skir::Headers.builder
        response_trailers = Skir::Headers.builder
        initial_headers_mutex = Mutex.new
        initial_headers_sent = T.let(false, T::Boolean)

        send_initial_headers_if_needed = lambda do
          should_send = initial_headers_mutex.synchronize do
            if initial_headers_sent || adapter.closed?
              false
            else
              initial_headers_sent = true
              true
            end
          end
          return unless should_send

          pairs = T.let(
            [
              ["content-type", CONTENT_TYPE_SKIR],
              ["skir-accept-encoding", @compression_registry.accept_encoding_header_value]
            ],
            T::Array[[String, String]]
          )
          pairs << ["skir-encoding", outbound_codec.name] if outbound_codec.name != "identity"
          pairs.concat(cors_header_pairs)
          pairs.concat(headers_to_outgoing_pairs(response_headers.build))
          adapter.send_initial_headers(pairs)
        end

        ctx = ServerCallContext[AuthMeta].new(
          method: registered.method,
          request_headers: request_headers,
          response_headers: response_headers,
          response_trailers: response_trailers,
          cancel_token: call_cancel,
          deadline_epoch_ms: deadline_epoch_ms,
          peer: adapter.peer,
          authority: adapter.authority,
          protocol: "framed",
          tls_peer_certificate: adapter.tls_peer_certificate,
          auth: T.unsafe(nil),
          flush_headers_fn: send_initial_headers_if_needed
        )

        auth_ext = @auth_extractor
        unless auth_ext.nil?
          begin
            auth_val =
              if auth_ext.arity == 1
                T.unsafe(auth_ext).call(request_headers)
              else
                T.unsafe(auth_ext).call(request_headers, ctx)
              end
            ctx.auth = T.unsafe(auth_val)
          rescue StandardError => e
            rpc_err = normalize_unknown_error(e, registered.method, ctx)
            send_initial_headers_if_needed.call
            write_terminal_status_frame(
              adapter: adapter,
              codec: outbound_codec,
              code: rpc_err.code,
              message: rpc_err.message,
              detail: rpc_err.detail.empty? ? nil : rpc_err.detail,
              trailers: response_trailers.build.merged_with(rpc_err.headers)
            )
            return
          end
        end

        # 5. Wire inbound chunk queue -> FrameDecoder -> request StreamQueue on a decoder pump thread.
        request_queue = StreamQueue[T.untyped].new(high_water_mark: 16)
        decoder = FrameDecoder.new(
          max_receive_message_bytes: @max_receive_message_bytes,
          codec: inbound_codec
        )

        unsub_abort_inbound = call_cancel.add_callback do
          err = call_cancel.reason || Skir::RpcError.new("cancelled", "Call cancelled")
          adapter.inbound_chunks.abort(err)
          request_queue.abort(err)
        end

        decoder_thread = Thread.new do
          begin
            adapter.inbound_chunks.each do |chunk|
              frames = decoder.push(chunk)
              frames.each do |frame|
                if frame.is_a?(MessageFrame)
                  decoded_msg = Framing.deserialize_message(
                    registered.method.request_serializer,
                    frame.payload,
                    @keep_unrecognized_values,
                    max_nesting_depth: @max_nesting_depth
                  )
                  request_queue.push(decoded_msg, cancel_token: call_cancel)
                end
              end
            end
            decoder.finish
            request_queue.close
          rescue StandardError => dec_err
            request_queue.abort(dec_err)
          end
        end

        # 6. Execute interceptor + handler pipeline and stream response frames back.
        pipeline = build_interceptor_chain(registered, ctx)
        begin
          responses = pipeline.call(request_queue)
          responses.each do |res_msg|
            if call_cancel.cancelled?
              raise(call_cancel.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
            end

            raw_bytes = Framing.serialize_message(registered.method.response_serializer, res_msg)
            frame = Framing.encode_envelope_frame(
              raw_bytes,
              codec: outbound_codec,
              min_compression_bytes: @min_compression_bytes,
              max_send_message_bytes: @max_send_message_bytes
            )
            send_initial_headers_if_needed.call
            adapter.write_frame(frame, call_cancel)
          end

          if call_cancel.cancelled?
            raise(call_cancel.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
          end

          response_completed = true
          send_initial_headers_if_needed.call
          write_terminal_status_frame(
            adapter: adapter,
            codec: outbound_codec,
            code: "ok",
            message: nil,
            detail: nil,
            trailers: response_trailers.build
          )
        rescue StandardError => e
          response_completed = true
          rpc_err = normalize_unknown_error(e, registered.method, ctx)
          send_initial_headers_if_needed.call
          write_terminal_status_frame(
            adapter: adapter,
            codec: outbound_codec,
            code: rpc_err.code,
            message: rpc_err.message,
            detail: rpc_err.detail.empty? ? nil : rpc_err.detail,
            trailers: response_trailers.build.merged_with(rpc_err.headers)
          )
        ensure
          unsub_abort_inbound.call
          adapter.inbound_chunks.close
          decoder_thread.join(0.5)
        end
      ensure
        unsub_peer_cancel&.call
        if deadline_thread && deadline_thread.alive?
          deadline_thread.kill
        end
        on_call_end
      end
    end

    sig { params(adapter: FramedTransportAdapter, err: Skir::RpcError).void }
    def send_early_framed_error(adapter, err)
      return if adapter.closed?

      pairs = T.let(
        [
          ["content-type", CONTENT_TYPE_SKIR],
          ["skir-accept-encoding", @compression_registry.accept_encoding_header_value]
        ],
        T::Array[[String, String]]
      )
      pairs.concat(cors_header_pairs)
      adapter.send_initial_headers(pairs)
      write_terminal_status_frame(
        adapter: adapter,
        codec: Compression::IDENTITY_CODEC,
        code: err.code,
        message: err.message,
        detail: err.detail.empty? ? nil : err.detail,
        trailers: err.headers
      )
    end

    sig do
      params(
        adapter: FramedTransportAdapter,
        codec: CompressionCodec,
        code: Status::RpcStatusCode,
        message: T.nilable(String),
        detail: T.nilable(String),
        trailers: Skir::Headers
      ).void
    end
    def write_terminal_status_frame(adapter:, codec:, code:, message:, detail:, trailers:)
      return if adapter.closed?

      begin
        end_frame = Framing.encode_end_stream_frame(
          EndStreamEnvelope.new(
            code: code,
            message: message,
            detail: detail,
            trailers: trailers
          ),
          codec: codec,
          min_compression_bytes: @min_compression_bytes,
          max_send_message_bytes: @max_send_message_bytes
        )
        adapter.write_frame(end_frame, nil)
      rescue StandardError
        nil
      ensure
        adapter.end_stream
      end
    end

    # ==========================================================================
    # Simple HTTP/1.1 Unary Protocol Compatibility (`?list`, `?studio`, GET/POST)
    # ==========================================================================

    sig do
      params(
        req_body: String,
        raw_headers: T::Array[[String, String]],
        peer: String,
        authority: String,
        tls_peer_certificate: T.nilable(OpenSSL::X509::Certificate)
      ).returns([Integer, String, String, T::Array[[String, String]]])
    end
    def execute_simple_request(req_body:, raw_headers:, peer:, authority:, tls_peer_certificate:)
      if req_body == "list"
        return [404, "text/plain; charset=utf-8", "not found", []] unless @expose_schema

        json_code = JSON.pretty_generate(reflected_methods_payload)
        return [200, "application/json", json_code, []]
      end

      if req_body.empty? || req_body == "studio"
        return [404, "text/plain; charset=utf-8", "not found", []] unless @expose_schema

        return [200, "text/html; charset=utf-8", studio_html(@studio_app_js_url), []]
      end

      method_name = T.let(nil, T.nilable(String))
      method_number = T.let(nil, T.nilable(Integer))
      format = T.let("dense", String)
      is_json_obj = T.let(false, T::Boolean)
      raw_payload = T.let(nil, T.untyped)

      first_char = req_body[0] || ""
      if first_char.match?(/\A\s\z/) || first_char == "{"
        if @max_nesting_depth >= 0
          begin
            Skir::Internal::DepthUtils.expect_json_depth_within_limit(req_body, @max_nesting_depth + 1)
          rescue StandardError => e
            return [400, "text/plain; charset=utf-8", "bad request: #{e.message}", []]
          end
        end
        parsed_json =
          begin
            JSON.parse(req_body)
          rescue JSON::ParserError
            return [400, "text/plain; charset=utf-8", "bad request: invalid JSON", []]
          end
        unless parsed_json.is_a?(Hash)
          return [400, "text/plain; charset=utf-8", "bad request: expected JSON object", []]
        end
        unless parsed_json.key?("method")
          return [400, "text/plain; charset=utf-8", "bad request: missing 'method' field in JSON", []]
        end

        method_field = parsed_json["method"]
        if method_field.is_a?(String)
          method_name = method_field
        elsif method_field.is_a?(Integer)
          method_number = method_field
        else
          return [400, "text/plain; charset=utf-8", "bad request: 'method' field must be a string or a number", []]
        end

        unless parsed_json.key?("request")
          return [400, "text/plain; charset=utf-8", "bad request: missing 'request' field in JSON", []]
        end

        format = "readable"
        is_json_obj = true
        raw_payload = parsed_json["request"]
      else
        parts = req_body.split(":", 4)
        if parts.length != 4
          return [400, "text/plain; charset=utf-8", "bad request: invalid request format", []]
        end

        name_part = T.must(parts[0])
        method_name = name_part.empty? ? nil : name_part
        num_str = T.must(parts[1])
        format = T.must(parts[2]) == "readable" ? "readable" : "dense"
        raw_payload = T.must(parts[3])
        unless num_str.empty?
          unless num_str.match?(/\A-?[0-9]+\z/)
            return [400, "text/plain; charset=utf-8", "bad request: can't parse method number", []]
          end

          method_number = num_str.to_i
        end
      end

      registered =
        begin
          resolve_method_by_number_or_name(method_number, method_name)
        rescue Skir::RpcError => e
          return [400, "text/plain; charset=utf-8", "bad request: #{e.message}", []]
        end

      if registered.method.request_stream || registered.method.response_stream
        return [
          400,
          "text/plain; charset=utf-8",
          "bad request: streaming method '#{registered.method.name}' requires the SkirRPC framed protocol",
          []
        ]
      end

      decoded_req =
        begin
          if is_json_obj
            registered.method.request_serializer.from_json(
              raw_payload,
              keep_unrecognized_values: @keep_unrecognized_values
            )
          else
            registered.method.request_serializer.from_json_code(
              raw_payload,
              keep_unrecognized_values: @keep_unrecognized_values,
              max_nesting_depth: @max_nesting_depth
            )
          end
        rescue StandardError => e
          return [400, "text/plain; charset=utf-8", "bad request: can't parse JSON: #{e.message}", []]
        end

      on_call_start
      begin
        request_headers = headers_from_raw_pairs(raw_headers)
        response_headers = Skir::Headers.builder
        response_trailers = Skir::Headers.builder
        cancel_token = CancelToken.new

        raw_timeout = request_headers.get("skir-timeout") || request_headers.get("grpc-timeout")
        timeout_ms = WireTimeout.parse_timeout_header(raw_timeout)
        deadline_epoch_ms = timeout_ms ? ((Time.now.to_f * 1000.0) + timeout_ms) : nil

        ctx = ServerCallContext[AuthMeta].new(
          method: registered.method,
          request_headers: request_headers,
          response_headers: response_headers,
          response_trailers: response_trailers,
          cancel_token: cancel_token,
          deadline_epoch_ms: deadline_epoch_ms,
          peer: peer,
          authority: authority,
          protocol: "simple",
          tls_peer_certificate: tls_peer_certificate,
          auth: T.unsafe(nil)
        )

        begin
          auth_ext = @auth_extractor
          unless auth_ext.nil?
            auth_val =
              if auth_ext.arity == 1
                T.unsafe(auth_ext).call(request_headers)
              else
                T.unsafe(auth_ext).call(request_headers, ctx)
              end
            ctx.auth = T.unsafe(auth_val)
          end

          pipeline = build_interceptor_chain(registered, ctx)
          has_response = T.let(false, T::Boolean)
          response_val = T.let(nil, T.untyped)
          pipeline.call([decoded_req]).each do |item|
            response_val = item
            has_response = true
          end
          unless has_response
            raise Skir::RpcError.new("internal", "Unary handler produced no response")
          end

          json_code = registered.method.response_serializer.to_json_code(
            response_val,
            readable: format == "readable"
          )
          [200, "application/json", json_code, headers_to_outgoing_pairs(response_headers.build)]
        rescue Skir::ServiceError => e
          raw = e.to_raw_response
          [raw.status_code, raw.content_type, raw.data, []]
        rescue StandardError => e
          rpc_err = normalize_unknown_error(e, registered.method, ctx)
          err_headers = headers_to_outgoing_pairs(rpc_err.headers)
          unless rpc_err.detail.empty?
            err_headers << ["skir-detail", Status.encode_status_message(rpc_err.detail)]
          end
          [
            Skir::RpcError.rpc_error_code_to_http_status(rpc_err.code),
            "text/plain; charset=utf-8",
            rpc_err.message,
            err_headers
          ]
        end
      ensure
        on_call_end
      end
    end

    # ==========================================================================
    # Routing, Interceptors, Compression & Reflection Helpers
    # ==========================================================================

    sig do
      params(
        registered: RegisteredMethod,
        ctx: ServerCallContext[AuthMeta]
      ).returns(T.proc.params(arg0: T::Enumerable[T.untyped]).returns(T::Enumerable[T.untyped]))
    end
    def build_interceptor_chain(registered, ctx)
      next_fn = T.let(
        ->(reqs) { registered.invoke_stream.call(reqs, T.unsafe(ctx)) },
        T.proc.params(arg0: T::Enumerable[T.untyped]).returns(T::Enumerable[T.untyped])
      )
      @interceptors.reverse_each do |interceptor|
        downstream = next_fn
        next_fn = lambda do |reqs|
          call = ServerInterceptCall[AuthMeta].new(context: ctx, requests: reqs)
          interceptor.call(T.unsafe(call), downstream)
        end
      end
      next_fn
    end

    sig do
      params(
        err: Exception,
        method: Skir::AnyMethod,
        ctx: ServerCallContext[AuthMeta]
      ).returns(Skir::RpcError)
    end
    def normalize_unknown_error(err, method, ctx)
      return err if err.is_a?(Skir::RpcError)
      return Status.service_error_to_rpc_error(err) if err.is_a?(Skir::ServiceError)

      cancel_reason = ctx.cancel_token.reason
      return cancel_reason if ctx.cancelled? && !cancel_reason.nil?

      info = ServerErrorInfo[AuthMeta].new(error: err, method: method, context: ctx)
      @error_logger.call(info)

      pred = @can_send_unknown_error_message
      allow =
        case pred
        when true, false
          pred
        else
          pred.call(info)
        end
      msg = allow ? "server error: #{err.message}" : "internal server error"
      Skir::RpcError.new("internal", msg, cause: err)
    end

    sig { params(accept_encoding: T.nilable(String)).returns(CompressionCodec) }
    def resolve_outbound_codec(accept_encoding)
      resp_comp = @response_compression
      return Compression::IDENTITY_CODEC if resp_comp == "identity"

      if !resp_comp.nil?
        preferred = @compression_registry.get(resp_comp)
        if !preferred.nil? && !accept_encoding.nil?
          accepted = accept_encoding.split(",").any? do |token|
            (token.split(";", 2)[0] || "").strip.casecmp?(preferred.name)
          end
          return preferred if accepted
        end
        return Compression::IDENTITY_CODEC
      end

      @compression_registry.negotiate(accept_encoding) || Compression::IDENTITY_CODEC
    end

    sig { returns(T::Hash[String, T.untyped]) }
    def reflected_methods_payload
      methods = T.let([], T::Array[T::Hash[String, T.untyped]])
      @methods_by_number.each_value do |entry|
        next if entry.builtin

        m = entry.method
        item = T.let(
          {
            "method" => m.name,
            "number" => m.number,
            "requestStream" => m.request_stream,
            "responseStream" => m.response_stream,
            "request" => m.request_serializer.type_descriptor.as_json,
            "response" => m.response_serializer.type_descriptor.as_json
          },
          T::Hash[String, T.untyped]
        )
        item["doc"] = m.doc unless m.doc.empty?
        methods << item
      end
      { "methods" => methods }
    end

    sig do
      params(
        method_number: T.nilable(Integer),
        method_name: T.nilable(String)
      ).returns(RegisteredMethod)
    end
    def resolve_method_by_number_or_name(method_number, method_name)
      unless method_number.nil?
        found = @methods_by_number[method_number]
        if found.nil?
          raise Skir::RpcError.new(
            "unimplemented",
            "Method not found: #{method_name || '?'} (number: #{method_number})"
          )
        end
        return found
      end

      if method_name.nil? || method_name.empty?
        raise Skir::RpcError.new("invalid_argument", "Missing method identifier")
      end

      matches = @methods_by_number.values.select { |e| e.method.name == method_name }
      if matches.empty?
        raise Skir::RpcError.new("unimplemented", "Method not found: #{method_name}")
      elsif matches.length > 1
        raise Skir::RpcError.new(
          "invalid_argument",
          "Method name '#{method_name}' is ambiguous; specify method number"
        )
      end

      T.must(matches.first)
    end

    # Returns `[method_name_or_nil, method_number_or_nil]` or `nil` if `pathname` is not under `@base_path`.
    sig { params(pathname: String).returns(T.nilable([T.nilable(String), T.nilable(Integer)])) }
    def parse_framed_subpath(pathname)
      suffix =
        if @base_path == "/"
          return nil if !pathname.start_with?("/") || pathname.length <= 1

          pathname[1..] || ""
        else
          prefix = "#{@base_path}/"
          return nil if !pathname.start_with?(prefix) || pathname.length <= prefix.length

          pathname[prefix.length..] || ""
        end
      return nil if suffix.include?("/")

      decoded =
        begin
          decode_uri_component(suffix)
        rescue ArgumentError => e
          raise Skir::RpcError.new("invalid_argument", "Invalid URL encoding in path '#{pathname}': #{e.message}")
        end

      colon_idx = decoded.rindex(":")
      if !colon_idx.nil?
        name_part = decoded[0...colon_idx] || ""
        num_part = decoded[(colon_idx + 1)..] || ""
        unless num_part.match?(/\A-?[0-9]+\z/)
          raise Skir::RpcError.new("invalid_argument", "Invalid method number in path '#{pathname}'")
        end

        return [name_part.empty? ? nil : name_part, num_part.to_i]
      end

      return [nil, decoded.to_i] if decoded.match?(/\A-?[0-9]+\z/)

      [decoded, nil]
    end

    sig { params(pathname: String).returns(T::Boolean) }
    def health_http_path?(pathname)
      return true if pathname == "/healthz"

      @base_path != "/" && pathname == "#{@base_path}/healthz"
    end

    sig { params(raw_query: String).returns([Integer, String]) }
    def handle_healthz_query(raw_query)
      svc = T.let("", String)
      raw_query.split("&").each do |pair|
        next if pair.empty?

        kv = pair.split("=", 2)
        if kv[0] == "service"
          svc = URI.decode_www_form_component(kv[1] || "")
          break
        end
      end
      status = @health_registry.get_status(svc)
      if status == HealthStatus::SERVING
        [200, status]
      elsif status.nil?
        [404, HealthStatus::SERVICE_UNKNOWN]
      else
        [503, status]
      end
    end

    sig { params(pathname: String).returns(T::Boolean) }
    def matches_base_path?(pathname)
      return pathname == "/" if @base_path == "/"

      pathname == @base_path || pathname == "#{@base_path}/"
    end

    sig { returns(T::Array[[String, String]]) }
    def cors_header_pairs
      return [] unless @enable_cors

      [
        ["access-control-allow-origin", "*"],
        ["access-control-allow-methods", "GET, POST, OPTIONS"],
        ["access-control-allow-headers", "*"],
        ["access-control-expose-headers", "*"]
      ]
    end

    sig { params(raw_headers: T::Array[[String, String]]).returns(Skir::Headers) }
    def headers_from_raw_pairs(raw_headers)
      out = Skir::Headers.builder
      raw_headers.each do |k, v|
        next if k.start_with?(":")

        out.append(k, v)
      end
      out.build
    end

    sig { params(headers: Skir::Headers).returns(T::Array[[String, String]]) }
    def headers_to_outgoing_pairs(headers)
      reserved = %w[
        content-type content-length transfer-encoding connection host te
        skir-status skir-message skir-detail skir-encoding skir-accept-encoding skir-timeout
      ]
      out = T.let([], T::Array[[String, String]])
      headers.multi_items.each do |k, v|
        next if k.start_with?(":") || reserved.include?(k)

        out << [k, v]
      end
      out
    end

    sig { params(raw_path: String).returns([String, String]) }
    def split_path_and_query(raw_path)
      q_idx = raw_path.index("?")
      return [raw_path, ""] if q_idx.nil?

      [raw_path[0...q_idx] || "/", raw_path[(q_idx + 1)..] || ""]
    end

    sig { params(encoded: String).returns(String) }
    def decode_uri_component(encoded)
      # Validate raw `%XX` sequences first so malformed escapes return 400.
      if encoded.match?(/%(?![0-9A-Fa-f]{2})/)
        raise ArgumentError, "Malformed percent-encoding"
      end

      URI.decode_www_form_component(encoded.gsub("+", "%2B"))
    end

    sig { params(raw: String).returns(String) }
    def normalize_base_path(raw)
      trimmed = raw.strip
      return "/" if trimmed.empty? || trimmed == "/"

      p = trimmed.start_with?("/") ? trimmed : "/#{trimmed}"
      p = p.chomp("/") while p.length > 1 && p.end_with?("/")
      p
    end

    sig { params(url: String).returns(String) }
    def studio_html(url)
      escaped_url = CGI.escapeHTML(url)
      <<~HTML
        <!DOCTYPE html>
        <html>
          <head>
            <meta charset="utf-8" />
            <title>RPC Studio</title>
            <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>">
            <script src="#{escaped_url}"></script>
          </head>
          <body style="margin: 0; padding: 0;">
            <skir-studio-app></skir-studio-app>
          </body>
        </html>
      HTML
    end

    sig { params(status: Integer).returns(String) }
    def http_status_reason(status)
      case status
      when 200 then "OK"
      when 204 then "No Content"
      when 400 then "Bad Request"
      when 401 then "Unauthorized"
      when 403 then "Forbidden"
      when 404 then "Not Found"
      when 405 then "Method Not Allowed"
      when 408 then "Request Timeout"
      when 409 then "Conflict"
      when 413 then "Payload Too Large"
      when 429 then "Too Many Requests"
      when 431 then "Request Header Fields Too Large"
      when 500 then "Internal Server Error"
      when 501 then "Not Implemented"
      when 503 then "Service Unavailable"
      when 504 then "Gateway Timeout"
      else "Status"
      end
    end

    sig { params(socket: H2ConnectionDriver::RawSocket).returns(String) }
    def extract_peer_string(socket)
      raw_sock = socket.is_a?(OpenSSL::SSL::SSLSocket) ? socket.io : socket
      if raw_sock.respond_to?(:peeraddr)
        addr = T.unsafe(raw_sock).peeraddr(:numeric)
        return "#{addr[3]}:#{addr[1]}" if addr.is_a?(Array) && addr.length >= 4
      end
      "unknown"
    rescue StandardError
      "unknown"
    end

    sig { params(socket: H2ConnectionDriver::RawSocket).returns(T.nilable(OpenSSL::X509::Certificate)) }
    def extract_peer_certificate(socket)
      return nil unless socket.is_a?(OpenSSL::SSL::SSLSocket)

      cert = socket.peer_cert
      cert.is_a?(OpenSSL::X509::Certificate) ? cert : nil
    rescue StandardError
      nil
    end

    sig { params(io: T.untyped).void }
    def close_quietly(io)
      io.close unless io.closed?
    rescue StandardError
      nil
    end
  end
end
