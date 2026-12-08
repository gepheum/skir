# typed: strict
# frozen_string_literal: true

require "http/2"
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
  # DNS lookup record returned by custom `dns_resolver` resolvers on {StreamingRpcClient}.
  class DnsRecord
    extend T::Sig

    sig { returns(String) }
    attr_reader :address

    sig { returns(Integer) }
    attr_reader :family

    sig { returns(T.nilable(Integer)) }
    attr_reader :port

    sig { params(address: String, family: Integer, port: T.nilable(Integer)).void }
    def initialize(address:, family: 4, port: nil)
      @address = T.let(address.dup.freeze, String)
      @family = T.let(family, Integer)
      @port = T.let(port, T.nilable(Integer))
      freeze
    end
  end

  # Multiplexed HTTP/2 SkirRPC client supporting all 4 RPC modes (unary,
  # response-streaming, request-streaming, and full-duplex bidirectional
  # streaming), connection pooling with `SETTINGS_MAX_CONCURRENT_STREAMS`
  # scaling, `GOAWAY` draining, `dns:///` & `dns+https:///` load balancing
  # (`round_robin` & `pick_first`), `wait_for_ready`, `PING` keepalives,
  # deadlines & `parent_context` cascading cancellation, unary retries,
  # `gzip`/`deflate`/custom compression, TLS/mTLS, and interceptors.
  #
  # Compatible with HTTP/2 SkirRPC services ({RpcServer}).
  class StreamingRpcClient
    extend T::Sig

    DEFAULT_MAX_SESSIONS_PER_ENDPOINT = T.let(4, Integer)
    DEFAULT_DNS_REFRESH_INTERVAL_SECS = T.let(30.0, Float)
    DEFAULT_KEEPALIVE_TIMEOUT_SECS = T.let(5.0, Float)

    HeaderProvider = T.type_alias do
      T.proc.params(arg0: Skir::AnyMethod).returns(Skir::HeadersInit)
    end

    DnsLookupFn = T.type_alias do
      T.proc.params(arg0: String).returns(T::Array[T.any(DnsRecord, T::Hash[Symbol, T.untyped])])
    end

    class ParsedEndpoint
      extend T::Sig

      sig { returns(String) }
      attr_reader :origin

      sig { returns(String) }
      attr_reader :base_path

      sig { returns(T::Boolean) }
      attr_reader :secure

      sig { returns(String) }
      attr_reader :hostname

      sig { returns(Integer) }
      attr_reader :port

      sig { returns(String) }
      attr_reader :authority

      sig do
        params(
          origin: String,
          base_path: String,
          secure: T::Boolean,
          hostname: String,
          port: Integer,
          authority: String
        ).void
      end
      def initialize(origin:, base_path:, secure:, hostname:, port:, authority:)
        @origin = T.let(origin.dup.freeze, String)
        @base_path = T.let(base_path.dup.freeze, String)
        @secure = T.let(secure, T::Boolean)
        @hostname = T.let(hostname.dup.freeze, String)
        @port = T.let(port, Integer)
        @authority = T.let(authority.dup.freeze, String)
        freeze
      end
    end

    class PooledH2Connection
      extend T::Sig

      sig { returns(H2ConnectionDriver) }
      attr_reader :driver

      sig { returns(Integer) }
      attr_accessor :in_flight_streams

      sig { returns(Integer) }
      attr_accessor :remote_max_streams

      sig { returns(T::Boolean) }
      attr_accessor :healthy

      sig { returns(T.nilable(Thread)) }
      attr_accessor :keepalive_thread

      sig { params(driver: H2ConnectionDriver, remote_max_streams: Integer).void }
      def initialize(driver:, remote_max_streams:)
        @driver = T.let(driver, H2ConnectionDriver)
        @in_flight_streams = T.let(0, Integer)
        @remote_max_streams = T.let(remote_max_streams, Integer)
        @healthy = T.let(false, T::Boolean)
        @keepalive_thread = T.let(nil, T.nilable(Thread))
      end
    end

    class PendingDial
      extend T::Sig

      sig { returns(FutureValue[PooledH2Connection]) }
      attr_reader :future

      sig { returns(Integer) }
      attr_accessor :reserved_slots

      sig { void }
      def initialize
        @future = T.let(FutureValue[PooledH2Connection].new, FutureValue[PooledH2Connection])
        @reserved_slots = T.let(1, Integer)
      end
    end

    class EndpointSubchannel
      extend T::Sig

      sig { returns(ParsedEndpoint) }
      attr_reader :endpoint

      sig { returns(T::Array[PooledH2Connection]) }
      attr_reader :connections

      sig { returns(T::Set[PendingDial]) }
      attr_reader :pending_dials

      sig { returns(Integer) }
      attr_accessor :known_max_streams

      sig { returns(T::Boolean) }
      attr_accessor :evicted

      sig { returns(Mutex) }
      attr_reader :mutex

      sig { returns(ConditionVariable) }
      attr_reader :slot_cv

      sig { params(endpoint: ParsedEndpoint).void }
      def initialize(endpoint)
        @endpoint = T.let(endpoint, ParsedEndpoint)
        @connections = T.let([], T::Array[PooledH2Connection])
        @pending_dials = T.let(Set.new, T::Set[PendingDial])
        @known_max_streams = T.let(100, Integer)
        @evicted = T.let(false, T::Boolean)
        @mutex = T.let(Mutex.new, Mutex)
        @slot_cv = T.let(ConditionVariable.new, ConditionVariable)
      end
    end

    class AcquiredStreamSlot
      extend T::Sig

      sig { returns(H2ConnectionDriver) }
      attr_reader :driver

      sig { returns(ParsedEndpoint) }
      attr_reader :endpoint

      sig do
        params(
          driver: H2ConnectionDriver,
          endpoint: ParsedEndpoint,
          release_fn: T.proc.void
        ).void
      end
      def initialize(driver:, endpoint:, release_fn:)
        @driver = T.let(driver, H2ConnectionDriver)
        @endpoint = T.let(endpoint, ParsedEndpoint)
        @release_fn = T.let(release_fn, T.proc.void)
      end

      sig { void }
      def release
        @release_fn.call
      end
    end

    # Initializes a {StreamingRpcClient}.
    #
    # @param target [String, Array<String>] Single endpoint URL (`"http://..."`,
    #   `"https://..."`, `"dns:///host:port/path"`, `"dns+https:///host:port/path"`)
    #   or non-empty array of endpoint URLs.
    # @param headers [Skir::HeadersInit, HeaderProvider] Default HTTP headers (or
    #   callable receiving the method descriptor) attached to every outgoing RPC.
    # @param interceptors [Array<ClientInterceptor>, nil] Client interceptors
    #   executed in registration order around every RPC.
    # @param request_compression [String, nil] Request payload compression
    #   (`"gzip"`, `"deflate"`, `"identity"`, or custom codec). Defaults to `"identity"`.
    # @param min_compression_bytes [Integer] Minimum bytes before compressing a
    #   request message. Defaults to `256`.
    # @param compression_codecs [Array<CompressionCodec>, nil] Custom compression
    #   codecs to register alongside `gzip` and `deflate`.
    # @param keep_unrecognized_values [Boolean] Whether to retain unrecognized
    #   schema fields/variants when deserializing responses. Defaults to `true`.
    # @param default_timeout_secs [Numeric, nil] Default per-call timeout in
    #   seconds if not overridden in {CallOptions}.
    # @param max_receive_message_bytes [Integer] Maximum inbound uncompressed
    #   response message size in bytes. Defaults to 4 MiB.
    # @param max_send_message_bytes [Integer] Maximum outbound uncompressed
    #   request message size in bytes. Defaults to 4 MiB.
    # @param stream_high_water_mark [Integer] Inbound/outbound stream message
    #   buffer high-water mark before applying backpressure. Defaults to `16`.
    # @param tls [TlsClientOptions, Hash, nil] TLS / mTLS options when connecting
    #   to `https://` or `dns+https:///` endpoints.
    # @param load_balancing_policy [String, Symbol] `"round_robin"`/`:round_robin`
    #   (default) or `"pick_first"`/`:pick_first`.
    # @param max_sessions_per_endpoint [Integer] Maximum HTTP/2 sessions opened
    #   to a single endpoint when active streams reach `MAX_CONCURRENT_STREAMS`. Defaults to `4`.
    # @param dns_refresh_interval_secs [Numeric] Periodic background re-resolution
    #   interval in seconds for `dns:///` targets. Defaults to `30.0` (`0` disables).
    # @param dns_resolver [Proc, nil] Optional custom DNS / service-discovery
    #   resolver for `dns:///` targets.
    # @param wait_for_ready [Boolean] When `true`, RPC calls wait and retry
    #   connection establishment with backoff until connected, deadline expiry, or
    #   cancellation. Defaults to `false`.
    # @param retry_policy [RetryPolicy, nil] Default unary retry policy.
    # @param keepalive_interval_secs [Numeric, nil] Interval in seconds between
    #   HTTP/2 `PING` keepalive frames (`nil` disables keepalives).
    # @param keepalive_timeout_secs [Numeric] Seconds to wait for an HTTP/2 `PING`
    #   ACK before closing a dead session. Defaults to `5.0`.
    sig do
      params(
        target: T.any(String, T::Array[String]),
        headers: T.any(Skir::HeadersInit, HeaderProvider),
        interceptors: T.nilable(T::Array[ClientInterceptor]),
        request_compression: T.nilable(String),
        min_compression_bytes: Integer,
        compression_codecs: T.nilable(T::Array[CompressionCodec]),
        keep_unrecognized_values: T::Boolean,
        default_timeout_secs: T.nilable(Numeric),
        max_receive_message_bytes: Integer,
        max_send_message_bytes: Integer,
        stream_high_water_mark: Integer,
        tls: T.nilable(T.any(TlsClientOptions, T::Hash[Symbol, T.untyped])),
        load_balancing_policy: T.any(String, Symbol),
        max_sessions_per_endpoint: Integer,
        dns_refresh_interval_secs: Numeric,
        dns_resolver: T.nilable(DnsLookupFn),
        wait_for_ready: T::Boolean,
        retry_policy: T.nilable(RetryPolicy),
        keepalive_interval_secs: T.nilable(Numeric),
        keepalive_timeout_secs: Numeric
      ).void
    end
    def initialize(
      target,
      headers: nil,
      interceptors: nil,
      request_compression: nil,
      min_compression_bytes: DEFAULT_MIN_COMPRESSION_BYTES,
      compression_codecs: nil,
      keep_unrecognized_values: true,
      default_timeout_secs: nil,
      max_receive_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
      max_send_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
      stream_high_water_mark: 16,
      tls: nil,
      load_balancing_policy: "round_robin",
      max_sessions_per_endpoint: DEFAULT_MAX_SESSIONS_PER_ENDPOINT,
      dns_refresh_interval_secs: DEFAULT_DNS_REFRESH_INTERVAL_SECS,
      dns_resolver: nil,
      wait_for_ready: false,
      retry_policy: nil,
      keepalive_interval_secs: nil,
      keepalive_timeout_secs: DEFAULT_KEEPALIVE_TIMEOUT_SECS
    )
      @default_headers = T.let(headers, T.any(Skir::HeadersInit, HeaderProvider))
      @interceptors = T.let(interceptors ? interceptors.dup : [], T::Array[ClientInterceptor])
      @request_compression = T.let(request_compression, T.nilable(String))
      @min_compression_bytes = T.let(min_compression_bytes, Integer)
      @compression_registry = T.let(CompressionRegistry.new(compression_codecs), CompressionRegistry)
      @keep_unrecognized_values = T.let(keep_unrecognized_values, T::Boolean)
      @default_timeout_secs = T.let(default_timeout_secs&.to_f, T.nilable(Float))
      @max_receive_message_bytes = T.let(max_receive_message_bytes, Integer)
      @max_send_message_bytes = T.let(max_send_message_bytes, Integer)
      @stream_high_water_mark = T.let([2, stream_high_water_mark].max, Integer)
      @tls = T.let(tls ? TlsClientOptions.coerce(tls) : nil, T.nilable(TlsClientOptions))
      lb_policy_str = load_balancing_policy.to_s
      unless lb_policy_str == "round_robin" || lb_policy_str == "pick_first"
        raise ArgumentError,
              "Invalid load_balancing_policy #{load_balancing_policy.inspect}; expected \"round_robin\" or \"pick_first\""
      end
      @lb_policy = T.let(lb_policy_str.freeze, String)
      @max_sessions_per_endpoint = T.let([1, max_sessions_per_endpoint].max, Integer)
      @dns_refresh_interval_secs = T.let(dns_refresh_interval_secs.to_f, Float)
      @dns_resolver = T.let(dns_resolver, T.nilable(DnsLookupFn))
      @wait_for_ready = T.let(wait_for_ready, T::Boolean)
      @retry_policy = T.let(retry_policy, T.nilable(RetryPolicy))
      @keepalive_interval_secs = T.let(keepalive_interval_secs&.to_f, T.nilable(Float))
      @keepalive_timeout_secs = T.let(keepalive_timeout_secs.to_f, Float)

      @pool_mutex = T.let(Mutex.new, Mutex)
      @dns_mutex = T.let(Mutex.new, Mutex)
      @subchannels_by_origin = T.let({}, T::Hash[String, EndpointSubchannel])
      @subchannels = T.let(nil, T.nilable(T::Array[EndpointSubchannel]))
      @dns_refresh_thread = T.let(nil, T.nilable(Thread))
      @rr_cursor = T.let(0, Integer)
      @closed = T.let(false, T::Boolean)

      if target.is_a?(String) &&
         (target.start_with?("dns://") || target.start_with?("dns+https://") || target.start_with?("dnss://"))
        @is_dns_target = T.let(true, T::Boolean)
        is_https = target.start_with?("dns+https://") || target.start_with?("dnss://")
        normalized = target
          .sub(%r{\Adns\+https:///?}, "https://")
          .sub(%r{\Adnss:///?}, "https://")
          .sub(%r{\Adns:///?}, "http://")
        @dns_template = T.let(parse_endpoint_url(normalized), T.nilable(ParsedEndpoint))
        @dns_is_https = T.let(is_https, T::Boolean)
      elsif target.is_a?(String)
        @is_dns_target = T.let(false, T::Boolean)
        @dns_template = T.let(nil, T.nilable(ParsedEndpoint))
        @dns_is_https = T.let(false, T::Boolean)
        ep = parse_endpoint_url(target)
        sc = EndpointSubchannel.new(ep)
        @subchannels_by_origin[ep.origin] = sc
        @subchannels = [sc]
      else
        raise ArgumentError, "StreamingRpcClient endpoints array must not be empty" if target.empty?

        @is_dns_target = T.let(false, T::Boolean)
        @dns_template = T.let(nil, T.nilable(ParsedEndpoint))
        @dns_is_https = T.let(false, T::Boolean)
        list = T.let([], T::Array[EndpointSubchannel])
        target.each do |raw_url|
          parsed_ep = parse_endpoint_url(raw_url)
          sub_chan = @subchannels_by_origin[parsed_ep.origin] || begin
            created = EndpointSubchannel.new(parsed_ep)
            @subchannels_by_origin[parsed_ep.origin] = created
            created
          end
          list << sub_chan
        end
        @subchannels = list
      end
    end

    # Block helper opening a {StreamingRpcClient} and ensuring {#close} on exit.
    sig do
      type_parameters(:R)
        .params(
          target: T.any(String, T::Array[String]),
          kwargs: T.untyped,
          blk: T.proc.params(arg0: StreamingRpcClient).returns(T.type_parameter(:R))
        )
        .returns(T.type_parameter(:R))
    end
    def self.open(target, **kwargs, &blk)
      client = T.unsafe(self).new(target, **kwargs)
      begin
        blk.call(client)
      ensure
        client.close
      end
    end

    # Number of currently open and healthy HTTP/2 sessions across all endpoints.
    sig { returns(Integer) }
    def active_session_count
      subchannels = @pool_mutex.synchronize { @subchannels_by_origin.values.dup }
      count = 0
      subchannels.each do |sc|
        sc.mutex.synchronize do
          sc.connections.each do |conn|
            count += 1 if conn.healthy && !conn.driver.closed? && !conn.driver.conn.closed?
          end
        end
      end
      count
    end

    # Appends a client interceptor to this client.
    sig do
      params(
        interceptor: T.nilable(ClientInterceptor),
        blk: T.nilable(ClientInterceptor)
      ).returns(T.self_type)
    end
    def use(interceptor = nil, &blk)
      fn = interceptor || blk
      raise ArgumentError, "Client interceptor proc or block is required" if fn.nil?

      @interceptors << fn
      self
    end

    # Pre-establishes HTTP/2 session(s) to the configured endpoint(s).
    sig { void }
    def connect
      entries = ensure_subchannels
      return if entries.empty?

      if @lb_policy == "pick_first"
        slot = acquire_slot_on_subchannel(T.must(entries.first), nil)
        slot.release
      else
        threads = entries.map do |sc|
          Thread.new do
            acquired_slot = acquire_slot_on_subchannel(sc, nil)
            acquired_slot.release
          end
        end
        threads.each(&:join)
      end
    end

    # Triggers an immediate DNS re-resolution when configured with a `dns://` target.
    sig { void }
    def refresh_dns
      return if !@is_dns_target || closed?

      perform_dns_refresh
    end

    # Closes all pooled HTTP/2 sessions, stops background DNS/keepalive threads,
    # and releases resources.
    sig { void }
    def close
      all_scs = T.let([], T::Array[EndpointSubchannel])
      dns_thr = T.let(nil, T.nilable(Thread))
      @pool_mutex.synchronize do
        return if @closed

        @closed = true
        dns_thr = @dns_refresh_thread
        @dns_refresh_thread = nil
        all_scs = @subchannels_by_origin.values.dup
        @subchannels_by_origin.clear
        @subchannels = []
      end

      dns_thr&.kill
      all_scs.each { |sc| close_subchannel(sc, destroy_immediately: true) }
    end

    sig { returns(T::Boolean) }
    def closed?
      @pool_mutex.synchronize { @closed }
    end

    # ==========================================================================
    # Built-in Health Helpers
    # ==========================================================================

    # Invokes the built-in `skir.health.Check` RPC.
    sig do
      params(
        service: String,
        options: T.nilable(CallOptions),
        kw_opts: T.untyped
      ).returns(ServingStatus)
    end
    def check_health(service = "", options = nil, **kw_opts)
      opts = merge_call_options(options, kw_opts)
      T.cast(invoke_remote(HealthCheckMethod, service, opts), ServingStatus)
    end

    # Subscribes to real-time health status changes via `skir.health.Watch`.
    sig do
      params(
        service: String,
        options: T.nilable(CallOptions),
        kw_opts: T.untyped
      ).returns(ServerStreamingCall[ServingStatus])
    end
    def watch_health(service = "", options = nil, **kw_opts)
      opts = merge_call_options(options, kw_opts)
      T.cast(invoke_remote(HealthWatchMethod, service, opts), ServerStreamingCall[ServingStatus])
    end

    # ==========================================================================
    # RPC Invocation Methods
    # ==========================================================================

    # Invokes an RPC method across any of the 4 cardinalities:
    # - `Skir::Method` -> blocks and returns `Response`
    # - `Skir::ResponseStreamingMethod` -> returns {ServerStreamingCall}`[Response]` (`Enumerable`)
    # - `Skir::RequestStreamingMethod` -> streams `req_or_enum` (`Enumerable`) and returns `Response`
    # - `Skir::BidiStreamingMethod` -> streams `req_or_enum` (`Enumerable`) and returns {ServerStreamingCall}`[Response]`
    #
    # Options may be passed either as a {CallOptions} instance or as keyword arguments
    # (`headers:`, `timeout_secs:`, `deadline:`, `cancel_token:`, `parent_context:`,
    # `request_compression:`, `wait_for_ready:`, `retry_policy:`, `on_headers:`, `on_trailers:`).
    sig do
      params(
        method: Skir::AnyMethod,
        req_or_enum: T.untyped,
        options: T.nilable(CallOptions),
        kw_opts: T.untyped
      ).returns(T.untyped)
    end
    def invoke_remote(method, req_or_enum, options = nil, **kw_opts)
      opts = merge_call_options(options, kw_opts)
      if method.request_stream && method.response_stream
        reqs = coerce_request_enumerable(req_or_enum, method.name)
        ServerStreamingCall[T.untyped].new(-> { start_pipeline(method, reqs, opts) })
      elsif method.request_stream
        reqs = coerce_request_enumerable(req_or_enum, method.name)
        stream = start_pipeline(method, reqs, opts)
        collect_single_response(stream.responses, method.name)
      elsif method.response_stream
        ServerStreamingCall[T.untyped].new(-> { start_pipeline(method, [req_or_enum], opts) })
      else
        invoke_unary_with_retry(method, req_or_enum, opts)
      end
    end

    # Opens an imperative push-based stream ({ClientWritableCall} or {BidiDuplexCall})
    # for a `Skir::RequestStreamingMethod` or `Skir::BidiStreamingMethod`.
    #
    # Call `#write(msg)` to send messages and `#end_stream` (aliased as
    # `#close_send`) to half-close.
    sig do
      params(
        method: T.any(
          Skir::RequestStreamingMethod[T.untyped, T.untyped],
          Skir::BidiStreamingMethod[T.untyped, T.untyped]
        ),
        options: T.nilable(CallOptions),
        kw_opts: T.untyped
      ).returns(T.any(ClientWritableCall[T.untyped, T.untyped], BidiDuplexCall[T.untyped, T.untyped]))
    end
    def open_stream(method, options = nil, **kw_opts)
      unless method.request_stream
        raise TypeError, "open_stream requires a RequestStreamingMethod or BidiStreamingMethod (got '#{method.name}')"
      end

      opts = merge_call_options(options, kw_opts)
      if method.response_stream
        open_bidi_stream_impl(method, opts)
      else
        open_request_stream_impl(method, opts)
      end
    end

    private

    sig { params(options: T.nilable(CallOptions), kw_opts: T::Hash[Symbol, T.untyped]).returns(CallOptions) }
    def merge_call_options(options, kw_opts)
      return options || CallOptions.new if kw_opts.empty?

      base = options
      retry_val =
        if kw_opts.key?(:retry_policy)
          kw_opts[:retry_policy]
        elsif kw_opts.key?(:retry)
          kw_opts[:retry]
        else
          base&.retry_policy
        end

      CallOptions.new(
        headers: kw_opts.key?(:headers) ? kw_opts[:headers] : base&.headers,
        timeout_secs: kw_opts.key?(:timeout_secs) ? kw_opts[:timeout_secs] : base&.timeout_secs,
        deadline: kw_opts.key?(:deadline) ? kw_opts[:deadline] : base&.deadline,
        cancel_token: kw_opts.key?(:cancel_token) ? kw_opts[:cancel_token] : base&.cancel_token,
        parent_context: kw_opts.key?(:parent_context) ? kw_opts[:parent_context] : base&.parent_context,
        request_compression: kw_opts.key?(:request_compression) ? kw_opts[:request_compression] : base&.request_compression,
        wait_for_ready: kw_opts.key?(:wait_for_ready) ? kw_opts[:wait_for_ready] : base&.wait_for_ready,
        retry_policy: retry_val,
        on_headers: kw_opts.key?(:on_headers) ? kw_opts[:on_headers] : base&.on_headers,
        on_trailers: kw_opts.key?(:on_trailers) ? kw_opts[:on_trailers] : base&.on_trailers
      )
    end

    sig { params(input: T.untyped, method_name: String).returns(T::Enumerable[T.untyped]) }
    def coerce_request_enumerable(input, method_name)
      if !input.is_a?(String) && input.is_a?(Enumerable)
        return input
      end

      raise TypeError, "Request-streaming method '#{method_name}' expects an Enumerable of requests (got #{input.class})"
    end

    sig { params(responses: T::Enumerable[T.untyped], method_name: String).returns(T.untyped) }
    def collect_single_response(responses, method_name)
      got_val = T.let(false, T::Boolean)
      val = T.let(nil, T.untyped)
      responses.each do |item|
        val = item
        got_val = true
      end
      unless got_val
        raise Skir::RpcError.new(
          "internal",
          "Unary/request-streaming call '#{method_name}' completed without a response message"
        )
      end
      val
    end

    sig do
      params(
        method: Skir::AnyMethod,
        request: T.untyped,
        opts: CallOptions
      ).returns(T.untyped)
    end
    def invoke_unary_with_retry(method, request, opts)
      policy_opt = opts.retry_policy
      policy =
        if policy_opt == false
          nil
        elsif policy_opt.is_a?(RetryPolicy)
          policy_opt
        else
          @retry_policy
        end

      max_attempts = policy ? policy.max_attempts : 1

      # Compute overall deadline once across all retry attempts so retries respect
      # the overall call deadline budget!
      overall_deadline_ms = WireTimeout.resolve_effective_deadline_ms(
        timeout_secs: opts.timeout_secs,
        deadline: opts.deadline,
        parent_deadline_epoch_ms: opts.parent_context&.deadline_epoch_ms,
        default_timeout_secs: @default_timeout_secs
      )

      attempt_opts =
        if overall_deadline_ms
          CallOptions.new(
            headers: opts.headers,
            timeout_secs: nil,
            deadline: overall_deadline_ms / 1000.0,
            cancel_token: opts.cancel_token,
            parent_context: opts.parent_context,
            request_compression: opts.request_compression,
            wait_for_ready: opts.wait_for_ready,
            retry_policy: false,
            on_headers: opts.on_headers,
            on_trailers: opts.on_trailers
          )
        else
          opts
        end

      combined_cancel, cleanup_cancel = CancelToken.combine(
        opts.cancel_token,
        opts.parent_context&.cancel_token
      )

      begin
        attempt = 0
        backoff = policy ? policy.initial_backoff_secs : 0.1
        loop do
          attempt += 1
          begin
            stream = start_pipeline(method, [request], attempt_opts)
            return collect_single_response(stream.responses, method.name)
          rescue Skir::RpcError => e
            raise if policy.nil? || attempt >= max_attempts
            raise if closed? || combined_cancel.cancelled?
            raise unless policy.retryable_status_codes.include?(e.code)

            if overall_deadline_ms && (Time.now.to_f * 1000.0) >= overall_deadline_ms
              raise Skir::RpcError.new("deadline_exceeded", "Deadline exceeded during unary retry", cause: e)
            end

            jitter_factor = 1.0 + (((rand * 2.0) - 1.0) * policy.jitter_ratio)
            sleep_secs = [0.001, backoff * jitter_factor].max
            if overall_deadline_ms
              rem_secs = (overall_deadline_ms - (Time.now.to_f * 1000.0)) / 1000.0
              raise Skir::RpcError.new("deadline_exceeded", "Deadline exceeded during unary retry", cause: e) if rem_secs <= 0.0

              sleep_secs = [sleep_secs, rem_secs].min
            end
            sleep_with_cancel(sleep_secs, combined_cancel)
            backoff = [policy.max_backoff_secs, backoff * policy.backoff_multiplier].min
          end
        end
      ensure
        cleanup_cancel.call
      end
    end

    sig do
      params(
        method: Skir::AnyMethod,
        opts: CallOptions
      ).returns(ClientWritableCall[T.untyped, T.untyped])
    end
    def open_request_stream_impl(method, opts)
      outbound_queue = StreamQueue[T.untyped].new(high_water_mark: @stream_high_water_mark)
      write_cancel, cleanup_write_cancel = CancelToken.combine(
        opts.cancel_token,
        opts.parent_context&.cancel_token
      )

      stream = start_pipeline(method, outbound_queue, opts)
      response_future = FutureValue[T.untyped].new

      Thread.new do
        begin
          res = collect_single_response(stream.responses, method.name)
          response_future.resolve(res)
        rescue Exception => e # rubocop:disable Lint/RescueException
          response_future.reject(e)
        ensure
          cleanup_write_cancel.call
        end
      end

      ClientWritableCall[T.untyped, T.untyped].new(
        write_fn: ->(msg) { outbound_queue.push(msg, cancel_token: write_cancel) },
        end_fn: -> { outbound_queue.close },
        response_future: response_future,
        headers_future: stream.headers_future,
        trailers_future: stream.trailers_future,
        cancel_fn: lambda do |reason|
          outbound_queue.abort(Skir::RpcError.new("cancelled", reason || "Client cancelled stream"))
          stream.cancel(reason)
        end
      )
    end

    sig do
      params(
        method: Skir::AnyMethod,
        opts: CallOptions
      ).returns(BidiDuplexCall[T.untyped, T.untyped])
    end
    def open_bidi_stream_impl(method, opts)
      outbound_queue = StreamQueue[T.untyped].new(high_water_mark: @stream_high_water_mark)
      write_cancel, cleanup_write_cancel = CancelToken.combine(
        opts.cancel_token,
        opts.parent_context&.cancel_token
      )

      bidi = T.let(nil, T.nilable(BidiDuplexCall[T.untyped, T.untyped]))
      bidi = BidiDuplexCall[T.untyped, T.untyped].new(
        write_fn: ->(msg) { outbound_queue.push(msg, cancel_token: write_cancel) },
        end_fn: lambda do
          outbound_queue.close
          cleanup_write_cancel.call
        end,
        start_fn: lambda do
          inner = start_pipeline(method, outbound_queue, opts)
          wrapped_responses = Enumerator.new do |yielder|
            begin
              inner.responses.each { |item| yielder << item }
            ensure
              cleanup_write_cancel.call
            end
          end
          InterceptedClientStream[T.untyped].new(
            responses: wrapped_responses,
            headers_future: inner.headers_future,
            trailers_future: inner.trailers_future,
            cancel_fn: lambda do |reason|
              outbound_queue.abort(Skir::RpcError.new("cancelled", reason || "Client cancelled stream"))
              cleanup_write_cancel.call
              inner.cancel(reason)
            end
          )
        end
      )
      bidi
    end

    # ==========================================================================
    # Client Interceptor Pipeline & HTTP/2 Stream Transport
    # ==========================================================================

    sig do
      params(
        method: Skir::AnyMethod,
        requests: T::Enumerable[T.untyped],
        opts: CallOptions
      ).returns(InterceptedClientStream[T.untyped])
    end
    def start_pipeline(method, requests, opts)
      raise Skir::RpcError.new("failed_precondition", "StreamingRpcClient is closed") if closed?

      merged_headers = resolve_outgoing_headers(method, opts.headers)
      deadline_epoch_ms = WireTimeout.resolve_effective_deadline_ms(
        timeout_secs: opts.timeout_secs,
        deadline: opts.deadline,
        parent_deadline_epoch_ms: opts.parent_context&.deadline_epoch_ms,
        default_timeout_secs: @default_timeout_secs
      )
      combined_cancel, cleanup_combined = CancelToken.combine(
        opts.cancel_token,
        opts.parent_context&.cancel_token
      )

      intercept_call = ClientInterceptCall.new(
        method: method,
        headers: merged_headers,
        deadline_epoch_ms: deadline_epoch_ms,
        cancel_token: combined_cancel,
        options: opts
      )

      dispatch = T.let(
        nil,
        T.nilable(
          T.proc.params(
            arg0: Integer,
            arg1: ClientInterceptCall,
            arg2: T::Enumerable[T.untyped]
          ).returns(InterceptedClientStream[T.untyped])
        )
      )
      dispatch = lambda do |idx, call_obj, reqs_enum|
        if idx >= @interceptors.length
          invoke_http2_transport(call_obj, reqs_enum, opts, cleanup_combined)
        else
          interceptor = T.must(@interceptors[idx])
          interceptor.call(
            call_obj,
            reqs_enum,
            ->(next_call, next_reqs) { T.must(dispatch).call(idx + 1, next_call, next_reqs) }
          )
        end
      end

      raw_stream = dispatch.call(0, intercept_call, requests)

      # Hook on_headers / on_trailers callbacks if supplied in CallOptions.
      on_hdrs = opts.on_headers
      on_trls = opts.on_trailers
      if on_hdrs || on_trls
        Thread.new do
          if on_hdrs
            begin
              on_hdrs.call(raw_stream.headers_future.value)
            rescue StandardError
              nil
            end
          end
          if on_trls
            begin
              on_trls.call(raw_stream.trailers_future.value)
            rescue StandardError
              nil
            end
          end
        end
      end

      raw_stream
    end

    sig do
      params(
        call: ClientInterceptCall,
        requests: T::Enumerable[T.untyped],
        opts: CallOptions,
        cleanup_parent_cancel: T.proc.void
      ).returns(InterceptedClientStream[T.untyped])
    end
    def invoke_http2_transport(call, requests, opts, cleanup_parent_cancel)
      call_cancel = CancelToken.new
      unsub_external = call.cancel_token.add_callback do
        call_cancel.cancel(call.cancel_token.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
      end

      headers_future = FutureValue[Skir::Headers].new
      trailers_future = FutureValue[Skir::Headers].new
      response_queue = StreamQueue[T.untyped].new(high_water_mark: @stream_high_water_mark)

      deadline_thread = T.let(nil, T.nilable(Thread))
      dl_ms = call.deadline_epoch_ms
      unless dl_ms.nil?
        rem_ms = dl_ms - (Time.now.to_f * 1000.0)
        if rem_ms <= 0.0
          call_cancel.cancel(Skir::RpcError.new("deadline_exceeded", "Deadline already expired"))
        else
          rem_secs = [0.001, rem_ms / 1000.0].max
          deadline_thread = Thread.new do
            sleep(rem_secs)
            call_cancel.cancel(Skir::RpcError.new("deadline_exceeded", "Deadline exceeded (#{rem_ms.round}ms)"))
          end
        end
      end

      state_mutex = Mutex.new
      settled_done = T.let(false, T::Boolean)
      active_driver = T.let(nil, T.nilable(H2ConnectionDriver))
      active_stream = T.let(nil, T.nilable(HTTP2::Stream))
      slot_holder = T.let(nil, T.nilable(AcquiredStreamSlot))

      unsub_driver_disc = T.let(nil, T.nilable(T.proc.void))

      cleanup_resources = lambda do
        unsub_external.call
        cleanup_parent_cancel.call
        unsub_driver_disc&.call
        if deadline_thread && deadline_thread.alive?
          deadline_thread.kill
        end
        s = state_mutex.synchronize do
          prev = slot_holder
          slot_holder = nil
          prev
        end
        s&.release
      end

      settle_failure = lambda do |err|
        should_settle = state_mutex.synchronize do
          if settled_done
            false
          else
            settled_done = true
            true
          end
        end
        next unless should_settle

        rpc_err = err.is_a?(Skir::RpcError) ? err : Skir::RpcError.new("internal", err.message, cause: err)
        headers_future.reject(rpc_err)
        trailers_future.reject(rpc_err)
        response_queue.abort(rpc_err)
        cleanup_resources.call
      end

      call_cancel.add_callback do
        reason_err = call_cancel.reason || Skir::RpcError.new("cancelled", "Call cancelled")
        drv, strm = state_mutex.synchronize { [active_driver, active_stream] }
        if drv && strm
          drv.enqueue do
            strm.cancel unless strm.closed?
          rescue StandardError
            nil
          end
        end
        settle_failure.call(reason_err)
      end

      cancel_fn = lambda do |reason|
        call_cancel.cancel(Skir::RpcError.new("cancelled", reason || "Call cancelled"))
      end

      # Launch async transport execution thread
      Thread.new do
        if call_cancel.cancelled?
          settle_failure.call(call_cancel.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
          next
        end

        req_comp_name = opts.request_compression || @request_compression || "identity"
        outbound_codec = @compression_registry.get(req_comp_name)
        if outbound_codec.nil?
          settle_failure.call(
            Skir::RpcError.new("invalid_argument", "Unknown request compression codec '#{req_comp_name}'")
          )
          next
        end

        wait_ready = opts.wait_for_ready.nil? ? @wait_for_ready : T.must(opts.wait_for_ready)
        acquired =
          begin
            acquire_stream_slot(
              wait_for_ready: wait_ready,
              deadline_epoch_ms: call.deadline_epoch_ms,
              cancel_token: call_cancel
            )
          rescue StandardError => e
            settle_failure.call(
              e.is_a?(Skir::RpcError) ? e : Skir::RpcError.new("unavailable", "Failed to connect HTTP/2 session: #{e.message}", cause: e)
            )
            next
          end

        if call_cancel.cancelled?
          acquired.release
          next
        end

        state_mutex.synchronize { slot_holder = acquired }
        driver = acquired.driver
        endpoint = acquired.endpoint
        prefix = endpoint.base_path == "/" ? "" : endpoint.base_path
        encoded_name = URI.encode_www_form_component(call.method.name).gsub("+", "%20")
        req_path = "#{prefix}/#{encoded_name}:#{call.method.number}"
        scheme = endpoint.secure ? "https" : "http"

        out_headers = T.let(
          [
            [":scheme", scheme],
            [":method", "POST"],
            [":authority", endpoint.authority],
            [":path", req_path],
            ["content-type", CONTENT_TYPE_SKIR],
            ["te", "trailers"],
            ["skir-accept-encoding", @compression_registry.accept_encoding_header_value]
          ],
          T::Array[[String, String]]
        )
        out_headers << ["skir-encoding", outbound_codec.name] if outbound_codec.name != "identity"
        if !call.deadline_epoch_ms.nil?
          rem_ms = [1.0, T.must(call.deadline_epoch_ms) - (Time.now.to_f * 1000.0)].max
          out_headers << ["skir-timeout", WireTimeout.format_timeout_header(rem_ms)]
        end
        reserved_hdrs = %w[content-type te skir-accept-encoding skir-encoding skir-timeout host connection transfer-encoding content-length]
        call.headers.multi_items.each do |k, v|
          next if k.start_with?(":") || reserved_hdrs.include?(k)

          out_headers << [k, v]
        end

        inbound_chunks = StreamQueue[String].new(high_water_mark: 64)
        http_status_box = T.let([200], T::Array[Integer])
        initial_raw_pairs = T.let([], T::Array[[String, String]])
        trailing_raw_pairs = T.let([], T::Array[[String, String]])
        got_initial_headers = T.let(false, T::Boolean)
        decoder = FrameDecoder.new(
          max_receive_message_bytes: @max_receive_message_bytes,
          codec: Compression::IDENTITY_CODEC
        )

        # Open HTTP/2 stream and wire listeners atomically on the driver's I/O thread!
        opened_stream =
          begin
            driver.execute_sync do
              st = driver.conn.new_stream
              st.on(:headers) do |hdrs_raw|
                pairs = T.cast(hdrs_raw, T::Array[[String, String]])
                if !got_initial_headers
                  got_initial_headers = true
                  pairs.each do |pair|
                    lk = pair[0].downcase
                    v = pair[1]
                    if lk == ":status"
                      http_status_box[0] = v.to_i
                    else
                      initial_raw_pairs << [lk, v]
                    end
                  end
                  resp_hdrs = Skir::Headers.new(initial_raw_pairs)
                  resp_enc = resp_hdrs.get("skir-encoding")
                  in_codec = @compression_registry.get(resp_enc)
                  if in_codec.nil?
                    st.close(:internal_error) unless st.closed?
                    settle_failure.call(
                      Skir::RpcError.new("internal", "Server responded with unsupported compression '#{resp_enc}'")
                    )
                  else
                    decoder.codec = in_codec
                    if resp_hdrs.get("skir-status").nil? && http_status_box[0] == 200
                      headers_future.resolve(resp_hdrs)
                    end
                  end
                else
                  pairs.each do |pair|
                    lk = pair[0].downcase
                    trailing_raw_pairs << [lk, pair[1]] unless lk.start_with?(":")
                  end
                end
              end

              st.on(:data) do |chunk_raw|
                chunk = T.cast(chunk_raw, String)
                inbound_chunks.push_nonblock(chunk.b) unless chunk.empty?
              end

              st.on(:half_close) do |_unused|
                inbound_chunks.close if st.state == :half_closed_remote
              end

              st.on(:close) do |err_sym|
                acquired.release
                state_mutex.synchronize { slot_holder = nil }
                if st.closed == :remote_rst || (!err_sym.nil? && err_sym != :no_error)
                  rst_err =
                    if err_sym == :cancel
                      Skir::RpcError.new("cancelled", "Stream cancelled by server")
                    else
                      Skir::RpcError.new("unavailable", "HTTP/2 stream reset by peer (#{err_sym || st.closed})")
                    end
                  inbound_chunks.abort(rst_err)
                else
                  inbound_chunks.close
                end
              end

              st.headers(out_headers, end_stream: false)
              st
            end
          rescue StandardError => e
            settle_failure.call(
              Skir::RpcError.new("unavailable", "Failed to open HTTP/2 stream: #{e.message}", cause: e)
            )
            next
          end

        state_mutex.synchronize do
          active_driver = driver
          active_stream = opened_stream
        end

        unsub_driver_disc = driver.add_disconnect_listener do |disc_err|
          unless state_mutex.synchronize { settled_done }
            msg = disc_err ? "HTTP/2 connection closed (#{disc_err.message})" : "HTTP/2 connection closed prematurely"
            inbound_chunks.abort(Skir::RpcError.new("unavailable", msg, cause: disc_err))
          end
        end

        if call_cancel.cancelled?
          driver.enqueue do
            opened_stream.cancel unless opened_stream.closed?
          rescue StandardError
            nil
          end
          next
        end

        # Spawn inbound frame decoding thread
        Thread.new do
          end_envelope = T.let(nil, T.nilable(EndStreamEnvelope))
          begin
            inbound_chunks.each do |chunk|
              next if http_status_box[0] != 200

              frames = decoder.push(chunk)
              frames.each do |frame|
                if frame.is_a?(MessageFrame)
                  msg = Framing.deserialize_message(
                    call.method.response_serializer,
                    frame.payload,
                    @keep_unrecognized_values
                  )
                  response_queue.push(msg, cancel_token: call_cancel)
                else
                  end_envelope = frame.envelope
                  if frame.envelope.code != "ok"
                    headers_future.resolve(Skir::Headers.new(initial_raw_pairs))
                    trailers_future.resolve(frame.envelope.trailers)
                    err = Skir::RpcError.new(
                      frame.envelope.code,
                      frame.envelope.message,
                      headers: frame.envelope.trailers
                    )
                    details = frame.envelope.details
                    err = err.with_packed_details(details) if details && !details.empty?
                    settle_failure.call(err)
                  end
                end
              end
            end

            http_status = T.must(http_status_box[0])
            decoder.finish if http_status == 200

            if !end_envelope.nil?
              final_trailers =
                if trailing_raw_pairs.empty?
                  end_envelope.trailers
                else
                  Skir::Headers.new(trailing_raw_pairs).merged_with(end_envelope.trailers)
                end

              headers_future.resolve(Skir::Headers.new(initial_raw_pairs))
              trailers_future.resolve(final_trailers)

              if end_envelope.code != "ok"
                err = Skir::RpcError.new(
                  end_envelope.code,
                  end_envelope.message,
                  headers: final_trailers
                )
                details = end_envelope.details
                err = err.with_packed_details(details) if details && !details.empty?
                settle_failure.call(err)
              else
                should_finish = state_mutex.synchronize do
                  if settled_done
                    false
                  else
                    settled_done = true
                    true
                  end
                end
                if should_finish
                  response_queue.close
                  cleanup_resources.call
                end
              end
            else
              # Fallback for HTTP/2 Trailers-Only responses or intermediary HTTP errors.
              status_source = trailing_raw_pairs.empty? ? initial_raw_pairs : trailing_raw_pairs
              parsed_hdrs = Skir::Headers.new(status_source)
              raw_status = parsed_hdrs.get("skir-status")

              headers_future.resolve(
                trailing_raw_pairs.empty? ? Skir::Headers.new : Skir::Headers.new(initial_raw_pairs)
              )
              trailers_future.resolve(parsed_hdrs)

              if raw_status.nil?
                if http_status != 200
                  settle_failure.call(
                    Skir::RpcError.new(
                      Skir::RpcError.http_status_to_rpc_error_code(http_status),
                      "HTTP status #{http_status}",
                      headers: parsed_hdrs
                    )
                  )
                else
                  settle_failure.call(
                    Skir::RpcError.new(
                      "unavailable",
                      "Stream closed before receiving SkirRPC end-of-stream frame",
                      headers: parsed_hdrs
                    )
                  )
                end
              else
                code = Status.parse_rpc_status_code(raw_status)
                if code != "ok"
                  raw_msg = parsed_hdrs.get("skir-message")
                  decoded_msg = raw_msg ? Status.decode_status_message(raw_msg) : nil
                  raw_details_b64 = parsed_hdrs.get("skir-status-details-bin") || parsed_hdrs.get("skir-error-details-bin")
                  err = Skir::RpcError.new(code, decoded_msg, headers: parsed_hdrs)
                  if raw_details_b64 && !raw_details_b64.empty?
                    err = err.with_packed_details(Status.decode_error_details_base64(raw_details_b64))
                  end
                  settle_failure.call(err)
                else
                  should_finish = state_mutex.synchronize do
                    if settled_done
                      false
                    else
                      settled_done = true
                      true
                    end
                  end
                  if should_finish
                    response_queue.close
                    cleanup_resources.call
                  end
                end
              end
            end
          rescue StandardError => in_err
            settle_failure.call(in_err)
          end
        end

        # Pump outbound request messages concurrently with receiving responses.
        begin
          requests.each do |req_msg|
            break if call_cancel.cancelled? || driver.closed? || state_mutex.synchronize { settled_done }

            raw_bytes = Framing.serialize_message(call.method.request_serializer, req_msg)
            frame = Framing.encode_envelope_frame(
              raw_bytes,
              codec: outbound_codec,
              min_compression_bytes: @min_compression_bytes,
              max_send_message_bytes: @max_send_message_bytes
            )
            driver.wait_for_outbound_drain(call_cancel)
            driver.enqueue do
              opened_stream.data(frame, end_stream: false) unless opened_stream.closed?
            rescue StandardError
              nil
            end
          end

          unless call_cancel.cancelled? || driver.closed?
            driver.enqueue do
              if !opened_stream.closed? && opened_stream.state != :half_closed_local
                opened_stream.data("".b, end_stream: true)
              end
            rescue StandardError
              nil
            end
          end
        rescue StandardError => send_err
          unless state_mutex.synchronize { settled_done }
            driver.enqueue do
              opened_stream.cancel unless opened_stream.closed?
            rescue StandardError
              nil
            end
            settle_failure.call(send_err)
          end
        end
      end

      InterceptedClientStream[T.untyped].new(
        responses: response_queue,
        headers_future: headers_future,
        trailers_future: trailers_future,
        cancel_fn: cancel_fn
      )
    end

    sig { params(method: Skir::AnyMethod, per_call_headers: Skir::HeadersInit).returns(Skir::Headers) }
    def resolve_outgoing_headers(method, per_call_headers)
      base = Skir::Headers.new
      def_hdrs = @default_headers
      if def_hdrs.is_a?(Proc)
        base = base.overridden_with(def_hdrs.call(method))
      elsif !def_hdrs.nil?
        base = base.overridden_with(def_hdrs)
      end
      base.overridden_with(per_call_headers)
    end

    # ==========================================================================
    # Subchannel Pool, Dynamic DNS Re-Resolution, `wait_for_ready` & Keepalives
    # ==========================================================================

    sig do
      params(
        wait_for_ready: T::Boolean,
        deadline_epoch_ms: T.nilable(Float),
        cancel_token: CancelToken
      ).returns(AcquiredStreamSlot)
    end
    def acquire_stream_slot(wait_for_ready:, deadline_epoch_ms:, cancel_token:)
      backoff_secs = 0.025
      max_backoff_secs = 0.25

      loop do
        raise Skir::RpcError.new("failed_precondition", "StreamingRpcClient is closed") if closed?
        if cancel_token.cancelled?
          raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
        end

        begin
          return pick_slot_across_subchannels(cancel_token)
        rescue StandardError => e
          raise if !wait_for_ready || closed? || cancel_token.cancelled?

          now_ms = Time.now.to_f * 1000.0
          if !deadline_epoch_ms.nil? && now_ms >= deadline_epoch_ms
            raise Skir::RpcError.new(
              "deadline_exceeded",
              "Deadline exceeded while waiting for channel to become ready",
              cause: e
            )
          end

          sleep_secs =
            if deadline_epoch_ms.nil?
              backoff_secs
            else
              [backoff_secs, [0.001, (deadline_epoch_ms - now_ms) / 1000.0].max].min
            end
          sleep_with_cancel(sleep_secs, cancel_token)
          backoff_secs = [max_backoff_secs, backoff_secs * 1.6].min
          if @is_dns_target
            begin
              perform_dns_refresh
            rescue StandardError
              nil
            end
          end
        end
      end
    end

    sig { params(cancel_token: CancelToken).returns(AcquiredStreamSlot) }
    def pick_slot_across_subchannels(cancel_token)
      entries = ensure_subchannels
      n = entries.length
      raise Skir::RpcError.new("unavailable", "No endpoints available") if n.zero?
      return acquire_slot_on_subchannel(T.must(entries.first), cancel_token) if n == 1

      start_idx =
        if @lb_policy == "round_robin"
          @pool_mutex.synchronize do
            idx = @rr_cursor % n
            @rr_cursor += 1
            idx
          end
        else
          0
        end

      last_err = T.let(nil, T.nilable(Exception))
      n.times do |offset|
        entry = T.must(entries[(start_idx + offset) % n])
        begin
          return acquire_slot_on_subchannel(entry, cancel_token)
        rescue StandardError => e
          last_err = e
        end
      end

      raise last_err if last_err.is_a?(Skir::RpcError)

      raise Skir::RpcError.new(
        "unavailable",
        "All #{n} configured endpoints failed to connect: #{last_err&.message}",
        cause: last_err
      )
    end

    sig do
      params(
        sc: EndpointSubchannel,
        cancel_token: T.nilable(CancelToken)
      ).returns(AcquiredStreamSlot)
    end
    def acquire_slot_on_subchannel(sc, cancel_token)
      loop do
        raise Skir::RpcError.new("unavailable", "Subchannel closed") if closed? || sc.evicted
        if !cancel_token.nil? && cancel_token.cancelled?
          raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
        end

        wait_dial = T.let(nil, T.nilable(PendingDial))
        need_new_dial = T.let(false, T::Boolean)
        new_dial_entry = T.let(nil, T.nilable(PendingDial))
        acquired_slot = T.let(nil, T.nilable(AcquiredStreamSlot))

        sc.mutex.synchronize do
          raise Skir::RpcError.new("unavailable", "Subchannel closed") if sc.evicted

          prune_dead_connections_locked(sc)

          # 1. Prefer an existing healthy connection with spare stream capacity (least-loaded).
          best_conn = T.let(nil, T.nilable(PooledH2Connection))
          sc.connections.each do |conn|
            if conn.in_flight_streams < conn.remote_max_streams
              if best_conn.nil? || conn.in_flight_streams < best_conn.in_flight_streams
                best_conn = conn
              end
            end
          end

          if !best_conn.nil?
            acquired_slot = make_slot_locked(sc, best_conn)
          elsif sc.connections.empty? && !sc.pending_dials.empty?
            # 2. Wait on the initial dial to learn peer's SETTINGS_MAX_CONCURRENT_STREAMS first.
            wait_dial = sc.pending_dials.first
          else
            # 3. Reuse an in-flight dial with unreserved stream capacity.
            sc.pending_dials.each do |dial|
              if dial.reserved_slots < sc.known_max_streams
                dial.reserved_slots += 1
                wait_dial = dial
                break
              end
            end

            if wait_dial.nil?
              if sc.connections.length + sc.pending_dials.size < @max_sessions_per_endpoint
                # 4. Open an additional HTTP/2 session up to max_sessions_per_endpoint.
                need_new_dial = true
                new_dial_entry = PendingDial.new
                sc.pending_dials.add(new_dial_entry)
              elsif !sc.pending_dials.empty?
                # 5. Wait for an in-flight dial to finish.
                wait_dial = sc.pending_dials.first
              else
                # 6. All max_sessions_per_endpoint connections are full; wait cooperatively for a slot release.
                wait_for_slot_locked(sc, cancel_token)
              end
            end
          end
        end

        return acquired_slot unless acquired_slot.nil?

        if need_new_dial && !new_dial_entry.nil?
          dial_new_connection(sc, new_dial_entry)
        elsif !wait_dial.nil?
          wait_dial.future.value
        end
      end
    end

    sig { params(sc: EndpointSubchannel).void }
    def prune_dead_connections_locked(sc)
      sc.connections.reject! do |conn|
        dead = !conn.healthy || conn.driver.closed? || conn.driver.conn.closed?
        if dead
          ka = conn.keepalive_thread
          ka.kill if ka && ka.alive?
          conn.keepalive_thread = nil
        end
        dead
      end
    end

    sig { params(sc: EndpointSubchannel, conn: PooledH2Connection).returns(AcquiredStreamSlot) }
    def make_slot_locked(sc, conn)
      conn.in_flight_streams += 1
      released = T.let(false, T::Boolean)
      release_mutex = Mutex.new

      AcquiredStreamSlot.new(
        driver: conn.driver,
        endpoint: sc.endpoint,
        release_fn: lambda do
          do_release = release_mutex.synchronize do
            if released
              false
            else
              released = true
              true
            end
          end
          next unless do_release

          should_close_drained_driver = T.let(false, T::Boolean)
          sc.mutex.synchronize do
            conn.in_flight_streams = [0, conn.in_flight_streams - 1].max
            sc.slot_cv.broadcast
            if !conn.healthy && conn.in_flight_streams.zero?
              should_close_drained_driver = true
            end
          end
          conn.driver.close_now if should_close_drained_driver
        end
      )
    end

    sig { params(sc: EndpointSubchannel, cancel_token: T.nilable(CancelToken)).void }
    def wait_for_slot_locked(sc, cancel_token)
      unsub = T.let(nil, T.nilable(T.proc.void))
      unless cancel_token.nil?
        unsub = cancel_token.add_callback do
          sc.mutex.synchronize { sc.slot_cv.broadcast }
        end
      end
      begin
        if !cancel_token.nil? && cancel_token.cancelled?
          raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
        end
        sc.slot_cv.wait(sc.mutex, 0.1)
        if !cancel_token.nil? && cancel_token.cancelled?
          raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
        end
      ensure
        unsub&.call
      end
    end

    sig { params(sc: EndpointSubchannel, dial_entry: PendingDial).void }
    def dial_new_connection(sc, dial_entry)
      ep = sc.endpoint
      raw_host = ep.hostname.start_with?("[") && ep.hostname.end_with?("]") ? (ep.hostname[1...-1] || ep.hostname) : ep.hostname

      begin
        tcp_sock = Socket.tcp(raw_host, ep.port, connect_timeout: 5.0)
        tcp_sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)

        transport_sock = T.let(tcp_sock, H2ConnectionDriver::RawSocket)
        if ep.secure
          tls_opts = @tls || TlsClientOptions.new
          ssl_ctx = tls_opts.to_ssl_context(alpn_protocols: ["h2"])
          ssl_sock = OpenSSL::SSL::SSLSocket.new(tcp_sock, ssl_ctx)
          ssl_sock.sync_close = true
          sni = tls_opts.servername || raw_host
          ssl_sock.hostname = sni if ssl_sock.respond_to?(:hostname=)
          ssl_sock.connect
          if tls_opts.reject_unauthorized && tls_opts.servername.nil? && !raw_host.match?(/\A[0-9.]+\z/) && !raw_host.include?(":")
            ssl_sock.post_connection_check(sni)
          end
          transport_sock = ssl_sock
        end

        h2_client = HTTP2::Client.new(settings_initial_window_size: 1_048_576)
        settings_ready = FutureValue[T::Boolean].new

        pooled_conn = T.let(nil, T.nilable(PooledH2Connection))

        driver = H2ConnectionDriver.new(
          socket: transport_sock,
          conn: h2_client,
          on_disconnect: lambda do |_err|
            settings_ready.resolve(false)
            pc = pooled_conn
            if pc
              mark_connection_unhealthy(sc, pc)
            end
          end
        )

        pc = PooledH2Connection.new(driver: driver, remote_max_streams: sc.known_max_streams)
        pooled_conn = pc

        update_remote_max = lambda do
          raw_max = h2_client.remote_settings.settings_max_concurrent_streams
          if raw_max.positive? && raw_max < 0x7fffffff
            sc.mutex.synchronize do
              pc.remote_max_streams = raw_max
              sc.known_max_streams = raw_max
              sc.slot_cv.broadcast
            end
          end
        end

        # Fired immediately after `connection_settings(frame)` updates `remote_settings`!
        h2_client.on(:frame_sent) do |frame_raw|
          frame = T.cast(frame_raw, T::Hash[Symbol, T.untyped])
          if frame[:type] == :settings && (T.cast(frame[:flags] || 0, Integer) & 0x01) != 0
            update_remote_max.call
            settings_ready.resolve(true)
          end
        end

        h2_client.on(:goaway) do |_last_stream|
          # Mark session draining (no new streams), allowing open streams on it to finish!
          mark_connection_unhealthy(sc, pc)
        end

        driver.start

        # Wait briefly (up to 50ms) for the server's initial SETTINGS frame so we know
        # exact SETTINGS_MAX_CONCURRENT_STREAMS before fanning out concurrent calls.
        begin
          settings_ready.value(timeout_secs: 0.05)
        rescue Skir::RpcError
          nil
        end

        if driver.closed?
          raise Skir::RpcError.new("unavailable", "Connection closed during HTTP/2 preface (#{ep.origin})")
        end

        should_keep = T.let(false, T::Boolean)
        sc.mutex.synchronize do
          sc.pending_dials.delete(dial_entry)
          if !closed? && !sc.evicted && !driver.closed? && !h2_client.closed?
            pc.healthy = true
            sc.connections << pc
            should_keep = true
          end
          sc.slot_cv.broadcast
        end

        if should_keep
          start_keepalive_if_configured(sc, pc)
          dial_entry.future.resolve(pc)
        else
          driver.close_now
          err = Skir::RpcError.new("cancelled", "Subchannel closed while dialing")
          dial_entry.future.reject(err)
          raise err
        end
      rescue StandardError => e
        rpc_err =
          if e.is_a?(Skir::RpcError)
            e
          else
            Skir::RpcError.new("unavailable", "HTTP/2 connection error (#{ep.origin}): #{e.message}", cause: e)
          end
        sc.mutex.synchronize do
          sc.pending_dials.delete(dial_entry)
          sc.slot_cv.broadcast
        end
        dial_entry.future.reject(rpc_err)
        raise rpc_err
      end
    end

    sig { params(sc: EndpointSubchannel, conn: PooledH2Connection).void }
    def mark_connection_unhealthy(sc, conn)
      ka = T.let(nil, T.nilable(Thread))
      sc.mutex.synchronize do
        conn.healthy = false
        sc.connections.delete(conn)
        ka = conn.keepalive_thread
        conn.keepalive_thread = nil
        sc.slot_cv.broadcast
      end
      ka.kill if ka && ka.alive?
    end

    sig { params(sc: EndpointSubchannel, conn: PooledH2Connection).void }
    def start_keepalive_if_configured(sc, conn)
      interval = @keepalive_interval_secs
      return if interval.nil? || interval <= 0.0

      timeout_secs = @keepalive_timeout_secs
      ping_counter = 0

      thr = Thread.new do
        loop do
          sleep(interval)
          break if closed? || !conn.healthy || conn.driver.closed?

          ping_counter += 1
          payload = [ping_counter].pack("Q>")
          ack_future = FutureValue[T::Boolean].new

          conn.driver.enqueue do
            if conn.driver.conn.closed?
              ack_future.resolve(false)
            else
              conn.driver.conn.ping(payload) do |_ack_payload|
                ack_future.resolve(true)
              end
            end
          rescue StandardError
            ack_future.resolve(false)
          end

          begin
            ok = ack_future.value(timeout_secs: timeout_secs)
            unless ok
              mark_connection_unhealthy(sc, conn)
              conn.driver.close_now
              break
            end
          rescue Skir::RpcError
            # PING ACK timed out -> close dead connection!
            mark_connection_unhealthy(sc, conn)
            conn.driver.close_now
            break
          end
        end
      end
      sc.mutex.synchronize { conn.keepalive_thread = thr }
    end

    sig { params(sc: EndpointSubchannel, destroy_immediately: T::Boolean).void }
    def close_subchannel(sc, destroy_immediately:)
      conns = T.let([], T::Array[PooledH2Connection])
      sc.mutex.synchronize do
        sc.evicted = true
        conns = sc.connections.dup
        sc.connections.clear
        sc.slot_cv.broadcast
      end

      conns.each do |conn|
        conn.healthy = false
        ka = conn.keepalive_thread
        ka.kill if ka && ka.alive?
        conn.keepalive_thread = nil

        if destroy_immediately || conn.in_flight_streams.zero?
          conn.driver.close_now
          conn.driver.join(0.5) if destroy_immediately
        end
      end
    end

    sig { returns(T::Array[EndpointSubchannel]) }
    def ensure_subchannels
      existing = @pool_mutex.synchronize { @subchannels }
      return existing if !existing.nil? && !existing.empty?

      perform_dns_refresh
    end

    sig { returns(T::Array[EndpointSubchannel]) }
    def perform_dns_refresh
      template = @dns_template
      if template.nil?
        return @pool_mutex.synchronize { @subchannels || [] }
      end

      @dns_mutex.synchronize do
        raw_records =
          if !@dns_resolver.nil?
            @dns_resolver.call(template.hostname)
          else
            default_dns_lookup(template.hostname)
          end

        if raw_records.empty?
          current = @pool_mutex.synchronize { @subchannels }
          return current if !current.nil? && !current.empty?

          raise Skir::RpcError.new("unavailable", "DNS lookup returned no addresses for '#{template.hostname}'")
        end

        scheme = @dns_is_https ? "https" : "http"
        path_suffix = template.base_path == "/" ? "" : template.base_path
        next_origins = T.let(Set.new, T::Set[String])
        next_list = T.let([], T::Array[EndpointSubchannel])
        evicted_scs = T.let([], T::Array[EndpointSubchannel])

        @pool_mutex.synchronize do
          raw_records.each do |rec|
            addr, fam, rec_port = unpack_dns_record(rec)
            host_literal = fam == 6 && !addr.start_with?("[") ? "[#{addr}]" : addr
            port = rec_port || template.port
            ep = parse_endpoint_url(
              "#{scheme}://#{host_literal}:#{port}#{path_suffix}",
              authority_override: template.authority
            )
            next if next_origins.include?(ep.origin)

            next_origins.add(ep.origin)
            sc = @subchannels_by_origin[ep.origin]
            if sc.nil?
              sc = EndpointSubchannel.new(ep)
              @subchannels_by_origin[ep.origin] = sc
            end
            next_list << sc
          end

          @subchannels_by_origin.keys.each do |origin|
            unless next_origins.include?(origin)
              old_sc = @subchannels_by_origin.delete(origin)
              evicted_scs << old_sc if old_sc
            end
          end

          @subchannels = next_list
          start_dns_refresh_thread_locked
        end

        # Gracefully drain subchannels removed from DNS without dropping active streams!
        evicted_scs.each { |sc| close_subchannel(sc, destroy_immediately: false) }
        next_list
      end
    end

    sig { void }
    def start_dns_refresh_thread_locked
      return if !@is_dns_target || !@dns_refresh_thread.nil? || @closed || @dns_refresh_interval_secs <= 0.0

      interval = @dns_refresh_interval_secs
      @dns_refresh_thread = Thread.new do
        loop do
          sleep(interval)
          break if closed?

          begin
            perform_dns_refresh
          rescue StandardError
            # Transient DNS lookup failures preserve existing healthy subchannels.
            nil
          end
        end
      end
    end

    sig { params(hostname: String).returns(T::Array[DnsRecord]) }
    def default_dns_lookup(hostname)
      infos = Addrinfo.getaddrinfo(hostname, nil, nil, :STREAM)
      infos.map do |ai|
        fam = ai.ipv6? ? 6 : 4
        DnsRecord.new(address: ai.ip_address, family: fam)
      end
    rescue SocketError => e
      raise Skir::RpcError.new("unavailable", "DNS lookup failed for '#{hostname}': #{e.message}", cause: e)
    end

    sig { params(rec: T.any(DnsRecord, T::Hash[Symbol, T.untyped])).returns([String, Integer, T.nilable(Integer)]) }
    def unpack_dns_record(rec)
      if rec.is_a?(DnsRecord)
        [rec.address, rec.family, rec.port]
      else
        addr = rec.fetch(:address).to_s
        fam = (rec[:family] || (addr.include?(":") ? 6 : 4)).to_i
        port = rec[:port] ? rec[:port].to_i : nil
        [addr, fam, port]
      end
    end

    sig { params(raw: String, authority_override: T.nilable(String)).returns(ParsedEndpoint) }
    def parse_endpoint_url(raw, authority_override: nil)
      uri = URI.parse(raw)
      q = uri.query
      frag = uri.fragment
      if (!q.nil? && !q.empty?) || (!frag.nil? && !frag.empty?)
        raise ArgumentError, "Endpoint URL must not contain query or fragment: '#{raw}'"
      end

      scheme = uri.scheme
      unless scheme == "http" || scheme == "https"
        raise ArgumentError, "Unsupported endpoint scheme '#{scheme}' in '#{raw}'"
      end

      host = uri.host
      raise ArgumentError, "Endpoint URL must specify a host: '#{raw}'" if host.nil? || host.empty?

      secure = scheme == "https"
      default_port = secure ? 443 : 80
      port = uri.port || default_port

      base_path = uri.path || "/"
      base_path = "/" if base_path.empty?
      base_path = base_path.chomp("/") while base_path.length > 1 && base_path.end_with?("/")

      origin = "#{scheme}://#{host}:#{port}"
      authority =
        if !authority_override.nil?
          authority_override
        elsif port == default_port
          host
        else
          "#{host}:#{port}"
        end

      ParsedEndpoint.new(
        origin: origin,
        base_path: base_path,
        secure: secure,
        hostname: host,
        port: port,
        authority: authority
      )
    end

    sig { params(duration_secs: Float, cancel_token: CancelToken).void }
    def sleep_with_cancel(duration_secs, cancel_token)
      if cancel_token.cancelled?
        raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
      end

      mutex = Mutex.new
      cv = ConditionVariable.new
      unsub = cancel_token.add_callback do
        mutex.synchronize { cv.broadcast }
      end
      begin
        mutex.synchronize do
          cv.wait(mutex, duration_secs) unless cancel_token.cancelled?
        end
        if cancel_token.cancelled?
          raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Call cancelled"))
        end
      ensure
        unsub.call
      end
    end
  end
end
