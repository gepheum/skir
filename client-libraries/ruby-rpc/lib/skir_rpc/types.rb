# typed: strict
# frozen_string_literal: true

require "openssl"
require "skir"
require "sorbet-runtime"
require_relative "timeout"

module SkirRpc
  # Thread-safe cooperative cancellation token supporting callbacks and
  # parent/child cancellation propagation.
  class CancelToken
    extend T::Sig

    sig { void }
    def initialize
      @mutex = T.let(Mutex.new, Mutex)
      @cancelled = T.let(false, T::Boolean)
      @reason = T.let(nil, T.nilable(Skir::RpcError))
      @callbacks = T.let({}, T::Hash[Integer, T.proc.void])
      @next_id = T.let(0, Integer)
    end

    # Returns `true` once cancelled.
    sig { returns(T::Boolean) }
    def cancelled?
      @mutex.synchronize { @cancelled }
    end

    alias is_cancelled cancelled?

    # Cancellation reason (`Skir::RpcError`), if cancelled.
    sig { returns(T.nilable(Skir::RpcError)) }
    def reason
      @mutex.synchronize { @reason }
    end

    # Triggers cancellation with an optional reason (`String` or `Skir::RpcError`).
    sig { params(reason: T.nilable(T.any(String, Skir::RpcError))).void }
    def cancel(reason = nil)
      to_run = T.let([], T::Array[T.proc.void])
      @mutex.synchronize do
        return if @cancelled

        @cancelled = true
        @reason =
          if reason.is_a?(Skir::RpcError)
            reason
          elsif reason.is_a?(String)
            Skir::RpcError.new("cancelled", reason)
          else
            Skir::RpcError.new("cancelled", "Call cancelled")
          end
        to_run = @callbacks.values
        @callbacks.clear
      end
      to_run.each do |cb|
        cb.call
      rescue StandardError
        # Ignore callback exceptions so remaining listeners always run.
      end
    end

    # Registers a callback invoked immediately if already cancelled, or when
    # {#cancel} is called. Returns an unsubscribe `Proc`.
    sig { params(blk: T.proc.void).returns(T.proc.void) }
    def add_callback(&blk)
      call_now = T.let(false, T::Boolean)
      id = T.let(0, Integer)
      @mutex.synchronize do
        if @cancelled
          call_now = true
        else
          @next_id += 1
          id = @next_id
          @callbacks[id] = blk
        end
      end
      if call_now
        begin
          blk.call
        rescue StandardError
          nil
        end
        return -> {}
      end
      lambda do
        @mutex.synchronize { @callbacks.delete(id) }
        nil
      end
    end

    alias on_cancel add_callback

    # Creates a child {CancelToken} that cancels whenever any non-nil token in
    # `tokens` cancels. Returns `[combined_token, cleanup_proc]`.
    sig { params(tokens: T.nilable(CancelToken)).returns([CancelToken, T.proc.void]) }
    def self.combine(*tokens)
      combined = CancelToken.new
      cleanups = T.let([], T::Array[T.proc.void])
      tokens.each do |tok|
        next if tok.nil?

        unsub = tok.add_callback do
          combined.cancel(tok.reason)
        end
        cleanups << unsub
      end
      cleanup = lambda do
        cleanups.each(&:call)
        nil
      end
      [combined, cleanup]
    end
  end

  # Thread-safe single-assignment future for initial headers, trailers, and
  # unary/request-streaming responses.
  class FutureValue
    extend T::Sig
    extend T::Generic

    Val = type_member

    sig { void }
    def initialize
      @mutex = T.let(Mutex.new, Mutex)
      @cv = T.let(ConditionVariable.new, ConditionVariable)
      @settled = T.let(false, T::Boolean)
      @value = T.let(nil, T.untyped)
      @error = T.let(nil, T.nilable(Exception))
    end

    sig { returns(T::Boolean) }
    def settled?
      @mutex.synchronize { @settled }
    end

    sig { params(val: Val).void }
    def resolve(val)
      @mutex.synchronize do
        return if @settled

        @settled = true
        @value = val
        @cv.broadcast
      end
    end

    sig { params(err: Exception).void }
    def reject(err)
      @mutex.synchronize do
        return if @settled

        @settled = true
        @error = err
        @cv.broadcast
      end
    end

    # Blocks until resolved or rejected, returning the resolved value or raising
    # the rejected exception.
    sig { params(timeout_secs: T.nilable(Numeric)).returns(Val) }
    def value(timeout_secs: nil)
      @mutex.synchronize do
        if !@settled
          if timeout_secs.nil?
            @cv.wait(@mutex) until @settled
          else
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_secs.to_f
            until @settled
              rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
              if rem <= 0
                raise Skir::RpcError.new("deadline_exceeded", "Timed out waiting for RPC future")
              end
              @cv.wait(@mutex, rem)
            end
          end
        end
        err = @error
        raise err unless err.nil?

        T.unsafe(@value)
      end
    end
  end

  # Thread-safe bounded `Enumerable` push queue with high/low water-mark
  # backpressure and cooperative cancellation.
  class StreamQueue
    extend T::Sig
    extend T::Generic
    include Enumerable

    Elem = type_member

    sig do
      params(
        high_water_mark: Integer,
        on_pause: T.nilable(T.proc.void),
        on_resume: T.nilable(T.proc.void)
      ).void
    end
    def initialize(high_water_mark: 16, on_pause: nil, on_resume: nil)
      @mutex = T.let(Mutex.new, Mutex)
      @cv = T.let(ConditionVariable.new, ConditionVariable)
      @items = T.let([], T::Array[Elem])
      @closed = T.let(false, T::Boolean)
      @error = T.let(nil, T.nilable(Exception))
      @paused = T.let(false, T::Boolean)
      @high_water_mark = T.let([2, high_water_mark].max, Integer)
      @low_water_mark = T.let([1, @high_water_mark / 2].max, Integer)
      @on_pause = T.let(on_pause, T.nilable(T.proc.void))
      @on_resume = T.let(on_resume, T.nilable(T.proc.void))
    end

    sig { returns(Integer) }
    def buffered_count
      @mutex.synchronize { @items.length }
    end

    sig { returns(T::Boolean) }
    def closed?
      @mutex.synchronize { @closed }
    end

    # Pushes an item without blocking the caller (used by network I/O pumps),
    # triggering `on_pause` when `high_water_mark` is reached.
    sig { params(item: Elem).void }
    def push_nonblock(item)
      pause_cb = T.let(nil, T.nilable(T.proc.void))
      @mutex.synchronize do
        return if @closed || !@error.nil?

        @items << item
        if !@paused && @items.length >= @high_water_mark
          @paused = true
          pause_cb = @on_pause
        end
        @cv.broadcast
      end
      pause_cb&.call
    end

    # Pushes an item and waits if the queue is currently paused above
    # `high_water_mark`, unblocking once consumers drain to `low_water_mark` or
    # `cancel_token` cancels.
    sig { params(item: Elem, cancel_token: T.nilable(CancelToken)).void }
    def push(item, cancel_token: nil)
      if !cancel_token.nil? && cancel_token.cancelled?
        raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Stream cancelled"))
      end

      unsub = T.let(nil, T.nilable(T.proc.void))
      unless cancel_token.nil?
        unsub = cancel_token.add_callback do
          @mutex.synchronize { @cv.broadcast }
        end
      end

      pause_cb = T.let(nil, T.nilable(T.proc.void))
      begin
        @mutex.synchronize do
          err = @error
          raise err unless err.nil?
          raise Skir::RpcError.new("failed_precondition", "Stream already closed") if @closed

          @items << item
          if !@paused && @items.length >= @high_water_mark
            @paused = true
            pause_cb = @on_pause
          end
          @cv.broadcast
        end
        pause_cb&.call

        @mutex.synchronize do
          while @paused && !@closed && @error.nil?
            if !cancel_token.nil? && cancel_token.cancelled?
              raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Stream cancelled"))
            end
            @cv.wait(@mutex)
          end
          err = @error
          raise err unless err.nil?
        end
      ensure
        unsub&.call
      end
    end

    # Marks the queue complete so consumers finish iterating cleanly after draining buffered items.
    sig { void }
    def close
      @mutex.synchronize do
        return if @closed || !@error.nil?

        @closed = true
        @paused = false
        @cv.broadcast
      end
    end

    # Aborts the queue with `error`, waking all blocked consumers and writers.
    sig { params(error: Exception).void }
    def abort(error)
      @mutex.synchronize do
        return if @closed || !@error.nil?

        @error = error
        @closed = true
        @paused = false
        @cv.broadcast
      end
    end

    # Iterates over streamed items, blocking as needed until {#close} or {#abort}.
    sig do
      override
        .params(blk: T.nilable(T.proc.params(arg0: Elem).void))
        .returns(T.untyped)
    end
    def each(&blk)
      return enum_for(:each) if blk.nil?

      loop do
        has_item = T.let(false, T::Boolean)
        item = T.let(nil, T.untyped)
        resume_cb = T.let(nil, T.nilable(T.proc.void))

        @mutex.synchronize do
          @cv.wait(@mutex) while @items.empty? && !@closed && @error.nil?

          if !@items.empty?
            item = @items.shift
            has_item = true
            if @paused && @items.length <= @low_water_mark
              @paused = false
              resume_cb = @on_resume
              @cv.broadcast
            end
          else
            err = @error
            raise err unless err.nil?
          end
        end

        resume_cb&.call
        break unless has_item

        blk.call(T.unsafe(item))
      end
      self
    end
  end

  # Policy controlling automatic client retries on transient unary RPC failures.
  class RetryPolicy
    extend T::Sig

    # Maximum total attempts (including the initial attempt). Defaults to `3`.
    sig { returns(Integer) }
    attr_reader :max_attempts

    # Initial backoff delay in seconds before attempt #2. Defaults to `0.1`.
    sig { returns(Float) }
    attr_reader :initial_backoff_secs

    # Maximum backoff cap in seconds. Defaults to `5.0`.
    sig { returns(Float) }
    attr_reader :max_backoff_secs

    # Exponential backoff multiplier. Defaults to `2.0`.
    sig { returns(Float) }
    attr_reader :backoff_multiplier

    # Symmetric random jitter ratio applied to backoff delays (`0.2` = +/-20%). Defaults to `0.2`.
    sig { returns(Float) }
    attr_reader :jitter_ratio

    # Status codes eligible for automatic retry. Defaults to `["unavailable"]`.
    sig { returns(T::Array[Skir::RpcErrorCode]) }
    attr_reader :retryable_status_codes

    sig do
      params(
        max_attempts: Integer,
        initial_backoff_secs: Numeric,
        max_backoff_secs: Numeric,
        backoff_multiplier: Numeric,
        jitter_ratio: Numeric,
        retryable_status_codes: T::Array[T.any(String, Symbol)]
      ).void
    end
    def initialize(
      max_attempts: 3,
      initial_backoff_secs: 0.1,
      max_backoff_secs: 5.0,
      backoff_multiplier: 2.0,
      jitter_ratio: 0.2,
      retryable_status_codes: ["unavailable"]
    )
      @max_attempts = T.let([1, max_attempts].max, Integer)
      @initial_backoff_secs = T.let(initial_backoff_secs.to_f, Float)
      @max_backoff_secs = T.let(max_backoff_secs.to_f, Float)
      @backoff_multiplier = T.let(backoff_multiplier.to_f, Float)
      @jitter_ratio = T.let(jitter_ratio.to_f.clamp(0.0, 1.0), Float)
      @retryable_status_codes = T.let(
        retryable_status_codes.map { |c| c.to_s.downcase.freeze }.freeze,
        T::Array[String]
      )
      freeze
    end
  end

  # Server-side per-call context passed to every method handler and server interceptor.
  class ServerCallContext
    extend T::Sig
    extend T::Generic

    AuthMeta = type_member { { upper: T.anything } }

    # The RPC method descriptor being invoked.
    sig { returns(Skir::AnyMethod) }
    attr_reader :method

    # Incoming HTTP request headers.
    sig { returns(Skir::Headers) }
    attr_reader :request_headers

    # Mutable initial response headers builder. Populate before yielding/returning the
    # first response message (or call {#flush_response_headers} to send them
    # immediately on streaming RPCs).
    sig { returns(Skir::Headers::Builder) }
    attr_reader :response_headers

    # Mutable trailing response headers builder sent in the terminal End-Of-Stream
    # envelope when the call finishes (both on success and when raising an
    # `Skir::RpcError`).
    sig { returns(Skir::Headers::Builder) }
    attr_reader :response_trailers

    # Cooperative cancellation token triggered on client stream cancellation or deadline expiry.
    sig { returns(CancelToken) }
    attr_reader :cancel_token

    # Absolute deadline in Unix epoch milliseconds, if a timeout was set.
    sig { returns(T.nilable(Float)) }
    attr_reader :deadline_epoch_ms

    # Remote peer address (`ip:port`).
    sig { returns(String) }
    attr_reader :peer

    # Target `:authority` / `Host` header.
    sig { returns(String) }
    attr_reader :authority

    # Wire protocol over which this call arrived (`"framed"` or `"simple"`).
    sig { returns(String) }
    attr_reader :protocol

    # Verified peer TLS certificate when running with TLS/mTLS, or `nil`.
    sig { returns(T.nilable(OpenSSL::X509::Certificate)) }
    attr_reader :tls_peer_certificate

    # Custom authentication/application context produced by `auth_extractor`.
    sig { returns(AuthMeta) }
    attr_accessor :auth

    sig do
      params(
        method: Skir::AnyMethod,
        request_headers: Skir::Headers,
        response_headers: Skir::Headers::Builder,
        response_trailers: Skir::Headers::Builder,
        cancel_token: CancelToken,
        deadline_epoch_ms: T.nilable(Float),
        peer: String,
        authority: String,
        protocol: String,
        tls_peer_certificate: T.nilable(OpenSSL::X509::Certificate),
        auth: AuthMeta,
        flush_headers_fn: T.proc.void
      ).void
    end
    def initialize(
      method:,
      request_headers:,
      response_headers:,
      response_trailers:,
      cancel_token:,
      deadline_epoch_ms:,
      peer:,
      authority:,
      protocol:,
      tls_peer_certificate:,
      auth:,
      flush_headers_fn: -> {}
    )
      @method = T.let(method, Skir::AnyMethod)
      @request_headers = T.let(request_headers, Skir::Headers)
      @response_headers = T.let(response_headers, Skir::Headers::Builder)
      @response_trailers = T.let(response_trailers, Skir::Headers::Builder)
      @cancel_token = T.let(cancel_token, CancelToken)
      @deadline_epoch_ms = T.let(deadline_epoch_ms, T.nilable(Float))
      @peer = T.let(peer, String)
      @authority = T.let(authority, String)
      @protocol = T.let(protocol, String)
      @tls_peer_certificate = T.let(tls_peer_certificate, T.nilable(OpenSSL::X509::Certificate))
      @auth = T.let(auth, AuthMeta)
      @flush_headers_fn = T.let(flush_headers_fn, T.proc.void)
    end

    # Explicitly flushes initial HTTP response headers before the first response message.
    sig { void }
    def flush_response_headers
      @flush_headers_fn.call
    end

    # Returns `true` once the client cancels/disconnects or the call deadline expires.
    sig { returns(T::Boolean) }
    def cancelled?
      @cancel_token.cancelled?
    end

    alias is_cancelled cancelled?

    # Registers a callback invoked immediately if already cancelled, or when cancelled.
    sig { params(callback: T.nilable(T.proc.void), blk: T.nilable(T.proc.void)).returns(T.proc.void) }
    def add_cancel_callback(callback = nil, &blk)
      fn = callback || blk
      raise ArgumentError, "Cancel callback proc or block is required" if fn.nil?

      @cancel_token.add_callback(&fn)
    end

    # Seconds remaining before {#deadline_epoch_ms}, or `nil` if unbounded.
    sig { returns(T.nilable(Float)) }
    def remaining_time_secs
      dl = @deadline_epoch_ms
      return nil if dl.nil?

      [0.0, (dl - (Time.now.to_f * 1000.0)) / 1000.0].max
    end

    # Milliseconds remaining before {#deadline_epoch_ms}, or `nil` if unbounded.
    sig { returns(T.nilable(Float)) }
    def remaining_time_ms
      dl = @deadline_epoch_ms
      return nil if dl.nil?

      [0.0, dl - (Time.now.to_f * 1000.0)].max
    end
  end

  # Error details passed to {RpcServer} `error_logger` and `can_send_unknown_error_message`.
  class RpcServerErrorInfo
    extend T::Sig
    extend T::Generic

    AuthMeta = type_member { { upper: T.anything } }

    sig { returns(Exception) }
    attr_reader :error

    sig { returns(Skir::AnyMethod) }
    attr_reader :method

    sig { returns(ServerCallContext[AuthMeta]) }
    attr_reader :context

    sig do
      params(
        error: Exception,
        method: Skir::AnyMethod,
        context: ServerCallContext[AuthMeta]
      ).void
    end
    def initialize(error:, method:, context:)
      @error = T.let(error, Exception)
      @method = T.let(method, Skir::AnyMethod)
      @context = T.let(context, ServerCallContext[AuthMeta])
      freeze
    end
  end

  # Call descriptor passed into {ServerInterceptor} callables.
  class ServerInterceptCall
    extend T::Sig
    extend T::Generic

    AuthMeta = type_member { { upper: T.anything } }

    sig { returns(ServerCallContext[AuthMeta]) }
    attr_reader :context

    sig { returns(T::Enumerable[T.untyped]) }
    attr_reader :requests

    sig { params(context: ServerCallContext[AuthMeta], requests: T::Enumerable[T.untyped]).void }
    def initialize(context:, requests:)
      @context = T.let(context, ServerCallContext[AuthMeta])
      @requests = T.let(requests, T::Enumerable[T.untyped])
      freeze
    end
  end

  # Unified server-side interceptor supporting all 4 RPC cardinalities:
  # `(call, next_fn) -> Enumerable<Response>`
  ServerInterceptor = T.type_alias do
    T.proc.params(
      arg0: ServerInterceptCall[T.untyped],
      arg1: T.proc.params(arg0: T::Enumerable[T.untyped]).returns(T::Enumerable[T.untyped])
    ).returns(T::Enumerable[T.untyped])
  end

  # Push-based writer passed to {SkirRpc.using_stream_writer} handlers.
  class ServerStreamWriter
    extend T::Sig
    extend T::Generic

    Res = type_member

    sig { params(queue: StreamQueue[Res], cancel_token: CancelToken).void }
    def initialize(queue, cancel_token)
      @queue = T.let(queue, StreamQueue[Res])
      @cancel_token = T.let(cancel_token, CancelToken)
    end

    # Writes a response message to the outbound stream, blocking if backpressure
    # reaches `high_water_mark`.
    sig { params(message: Res).void }
    def write(message)
      @queue.push(message, cancel_token: @cancel_token)
    end

    # Closes the outbound response stream early.
    sig { void }
    def close
      @queue.close
    end
  end

  # Bound address returned by {RpcServer#listen}.
  class BoundServerAddress
    extend T::Sig

    sig { returns(String) }
    attr_reader :host

    sig { returns(Integer) }
    attr_reader :port

    sig { returns(String) }
    attr_reader :base_path

    sig { returns(String) }
    attr_reader :protocol

    # Full base URL suitable for passing directly to
    # `SkirRpc::StreamingRpcClient.new(addr.url)` or
    # `Skir::SimpleRpcClient.new(addr.url)`.
    sig { returns(String) }
    attr_reader :url

    sig do
      params(
        host: String,
        port: Integer,
        base_path: String,
        protocol: String,
        url: String
      ).void
    end
    def initialize(host:, port:, base_path:, protocol:, url:)
      @host = T.let(host.dup.freeze, String)
      @port = T.let(port, Integer)
      @base_path = T.let(base_path.dup.freeze, String)
      @protocol = T.let(protocol.dup.freeze, String)
      @url = T.let(url.dup.freeze, String)
      freeze
    end
  end

  # Per-call options accepted by {StreamingRpcClient} calls.
  class CallOptions
    extend T::Sig

    # Additional per-call HTTP headers overriding matching client default header keys.
    sig { returns(Skir::HeadersInit) }
    attr_reader :headers

    # Relative timeout in seconds for this call.
    sig { returns(T.nilable(Float)) }
    attr_reader :timeout_secs

    # Absolute deadline (`Time` or Unix epoch seconds `Numeric`).
    sig { returns(T.nilable(DeadlineInput)) }
    attr_reader :deadline

    # External {CancelToken} to cancel the RPC (sends HTTP/2 `RST_STREAM`).
    sig { returns(T.nilable(CancelToken)) }
    attr_reader :cancel_token

    # Propagates remaining deadline budget and cooperative cancellation from an
    # incoming {ServerCallContext} to a downstream outgoing RPC.
    sig { returns(T.nilable(ServerCallContext[T.untyped])) }
    attr_reader :parent_context

    # Per-call request compression override (`"identity"`, `"gzip"`, `"deflate"`, etc.).
    sig { returns(T.nilable(String)) }
    attr_reader :request_compression

    # Per-call `wait_for_ready` override.
    sig { returns(T.nilable(T::Boolean)) }
    attr_reader :wait_for_ready

    # Per-call unary retry policy override (`false` disables retries for this call).
    sig { returns(T.nilable(T.any(RetryPolicy, T::Boolean))) }
    attr_reader :retry_policy

    # Invoked once initial response headers arrive.
    sig { returns(T.nilable(T.proc.params(arg0: Skir::Headers).void)) }
    attr_reader :on_headers

    # Invoked once trailing headers arrive at the end of the call.
    sig { returns(T.nilable(T.proc.params(arg0: Skir::Headers).void)) }
    attr_reader :on_trailers

    sig do
      params(
        headers: Skir::HeadersInit,
        timeout_secs: T.nilable(Numeric),
        deadline: T.nilable(DeadlineInput),
        cancel_token: T.nilable(CancelToken),
        parent_context: T.nilable(ServerCallContext[T.untyped]),
        request_compression: T.nilable(String),
        wait_for_ready: T.nilable(T::Boolean),
        retry_policy: T.nilable(T.any(RetryPolicy, T::Boolean)),
        on_headers: T.nilable(T.proc.params(arg0: Skir::Headers).void),
        on_trailers: T.nilable(T.proc.params(arg0: Skir::Headers).void)
      ).void
    end
    def initialize(
      headers: nil,
      timeout_secs: nil,
      deadline: nil,
      cancel_token: nil,
      parent_context: nil,
      request_compression: nil,
      wait_for_ready: nil,
      retry_policy: nil,
      on_headers: nil,
      on_trailers: nil
    )
      @headers = T.let(headers, Skir::HeadersInit)
      @timeout_secs = T.let(timeout_secs&.to_f, T.nilable(Float))
      @deadline = T.let(deadline, T.nilable(DeadlineInput))
      @cancel_token = T.let(cancel_token, T.nilable(CancelToken))
      @parent_context = T.let(parent_context, T.nilable(ServerCallContext[T.untyped]))
      @request_compression = T.let(request_compression, T.nilable(String))
      @wait_for_ready = T.let(wait_for_ready, T.nilable(T::Boolean))
      @retry_policy = T.let(retry_policy, T.nilable(T.any(RetryPolicy, T::Boolean)))
      @on_headers = T.let(on_headers, T.nilable(T.proc.params(arg0: Skir::Headers).void))
      @on_trailers = T.let(on_trailers, T.nilable(T.proc.params(arg0: Skir::Headers).void))
      freeze
    end
  end

  # Call descriptor passed to {ClientInterceptor} callables.
  class ClientInterceptCall
    extend T::Sig

    sig { returns(Skir::AnyMethod) }
    attr_reader :method

    sig { returns(Skir::Headers) }
    attr_accessor :headers

    sig { returns(T.nilable(Float)) }
    attr_accessor :deadline_epoch_ms

    sig { returns(CancelToken) }
    attr_reader :cancel_token

    sig { returns(CallOptions) }
    attr_reader :options

    sig do
      params(
        method: Skir::AnyMethod,
        headers: Skir::Headers,
        deadline_epoch_ms: T.nilable(Float),
        cancel_token: CancelToken,
        options: CallOptions
      ).void
    end
    def initialize(method:, headers:, deadline_epoch_ms:, cancel_token:, options:)
      @method = T.let(method, Skir::AnyMethod)
      @headers = T.let(headers, Skir::Headers)
      @deadline_epoch_ms = T.let(deadline_epoch_ms, T.nilable(Float))
      @cancel_token = T.let(cancel_token, CancelToken)
      @options = T.let(options, CallOptions)
    end

    # Returns a copy of this call descriptor with `key` set to `value` in `headers`.
    sig { params(key: T.any(String, Symbol), value: String).returns(ClientInterceptCall) }
    def with_header(key, value)
      ClientInterceptCall.new(
        method: @method,
        headers: @headers.with_set(key, value),
        deadline_epoch_ms: @deadline_epoch_ms,
        cancel_token: @cancel_token,
        options: @options
      )
    end

    # Returns a copy of this call descriptor with `headers` replaced.
    sig { params(new_headers: Skir::HeadersInit).returns(ClientInterceptCall) }
    def with_headers(new_headers)
      ClientInterceptCall.new(
        method: @method,
        headers: Skir::Headers.of(new_headers),
        deadline_epoch_ms: @deadline_epoch_ms,
        cancel_token: @cancel_token,
        options: @options
      )
    end
  end

  # Low-level duplex stream abstraction returned through the client interceptor chain.
  class InterceptedClientStream
    extend T::Sig
    extend T::Generic

    Res = type_member

    sig { returns(T::Enumerable[Res]) }
    attr_reader :responses

    sig { returns(FutureValue[Skir::Headers]) }
    attr_reader :headers_future

    sig { returns(FutureValue[Skir::Headers]) }
    attr_reader :trailers_future

    sig { returns(T.proc.params(arg0: T.nilable(String)).void) }
    attr_reader :cancel_fn

    sig do
      params(
        responses: T::Enumerable[Res],
        headers_future: FutureValue[Skir::Headers],
        trailers_future: FutureValue[Skir::Headers],
        cancel_fn: T.proc.params(arg0: T.nilable(String)).void
      ).void
    end
    def initialize(responses:, headers_future:, trailers_future:, cancel_fn:)
      @responses = T.let(responses, T::Enumerable[Res])
      @headers_future = T.let(headers_future, FutureValue[Skir::Headers])
      @trailers_future = T.let(trailers_future, FutureValue[Skir::Headers])
      @cancel_fn = T.let(cancel_fn, T.proc.params(arg0: T.nilable(String)).void)
      freeze
    end

    sig { returns(Skir::Headers) }
    def headers
      @headers_future.value
    end

    sig { returns(Skir::Headers) }
    def trailers
      @trailers_future.value
    end

    sig { params(reason: T.nilable(String)).void }
    def cancel(reason = nil)
      @cancel_fn.call(reason)
    end
  end

  # Unified client-side interceptor wrapping unary, response-streaming,
  # request-streaming, and bidirectional-streaming RPCs.
  ClientInterceptor = T.type_alias do
    T.proc.params(
      arg0: ClientInterceptCall,
      arg1: T::Enumerable[T.untyped],
      arg2: T.proc.params(
        arg0: ClientInterceptCall,
        arg1: T::Enumerable[T.untyped]
      ).returns(InterceptedClientStream[T.untyped])
    ).returns(InterceptedClientStream[T.untyped])
  end

  # Returned by response-streaming (and enumerable-input bidi-streaming) client
  # calls. Implements `Enumerable` (`call.each { |msg| ... }`, `call.take(3)`,
  # `call.to_a`) while exposing {#headers}, {#trailers}, and {#cancel}.
  #
  # Exiting `#each` early (e.g. via `break`, `return`, `take`, or an exception)
  # **immediately cancels** the underlying HTTP/2 stream (`RST_STREAM(CANCEL)`).
  class ServerStreamingCall
    extend T::Sig
    extend T::Generic
    include Enumerable

    Elem = type_member

    sig { params(start_fn: T.proc.returns(InterceptedClientStream[Elem])).void }
    def initialize(start_fn)
      @mutex = T.let(Mutex.new, Mutex)
      @start_fn = T.let(start_fn, T.proc.returns(InterceptedClientStream[Elem]))
      @started = T.let(nil, T.nilable(InterceptedClientStream[Elem]))
      @cancelled = T.let(false, T::Boolean)
      @cancel_reason = T.let(nil, T.nilable(String))
    end

    # Blocks until initial HTTP response headers arrive from the server and returns them.
    sig { returns(Skir::Headers) }
    def headers
      ensure_started.headers
    end

    # Blocks until response trailers arrive at stream completion and returns them.
    sig { returns(Skir::Headers) }
    def trailers
      ensure_started.trailers
    end

    # Cancels the in-flight stream immediately (sends HTTP/2 `RST_STREAM(CANCEL)`).
    sig { params(reason: T.nilable(String)).void }
    def cancel(reason = nil)
      inner = T.let(nil, T.nilable(InterceptedClientStream[Elem]))
      @mutex.synchronize do
        @cancelled = true
        @cancel_reason = reason
        inner = @started
      end
      inner&.cancel(reason)
    end

    # Iterates over response messages from the server. If iteration terminates
    # early (`break`, `take`, exception), an `ensure` block immediately cancels
    # the HTTP/2 stream (`RST_STREAM(CANCEL)`).
    sig do
      override
        .params(blk: T.nilable(T.proc.params(arg0: Elem).void))
        .returns(T.untyped)
    end
    def each(&blk)
      return enum_for(:each) if blk.nil?

      inner = ensure_started
      completed_normally = T.let(false, T::Boolean)
      begin
        inner.responses.each do |item|
          blk.call(item)
        end
        completed_normally = true
      ensure
        if !completed_normally && !@mutex.synchronize { @cancelled }
          cancel("Consumer exited stream iteration early")
        end
      end
      self
    end

    private

    sig { returns(InterceptedClientStream[Elem]) }
    def ensure_started
      to_cancel = T.let(false, T::Boolean)
      reason = T.let(nil, T.nilable(String))
      stream = @mutex.synchronize do
        if @started.nil?
          @started = @start_fn.call
          if @cancelled
            to_cancel = true
            reason = @cancel_reason
          end
        end
        @started
      end
      stream.cancel(reason) if to_cancel
      stream
    end
  end

  # Returned by `client.open_stream(request_streaming_method)` for imperative
  # push-based request streaming (`call.write(...)`, `call.end_stream`, `call.response`).
  #
  # Note: Because `end` is a reserved keyword in Ruby, {#end_stream} (aliased as
  # {#close_write}, {#finish}, {#end_writes}, and {#close_send}) is used to
  # half-close the request stream.
  class ClientWritableCall
    extend T::Sig
    extend T::Generic

    Req = type_member
    Res = type_member

    sig do
      params(
        write_fn: T.proc.params(arg0: Req).void,
        end_fn: T.proc.void,
        response_future: FutureValue[Res],
        headers_future: FutureValue[Skir::Headers],
        trailers_future: FutureValue[Skir::Headers],
        cancel_fn: T.proc.params(arg0: T.nilable(String)).void
      ).void
    end
    def initialize(
      write_fn:,
      end_fn:,
      response_future:,
      headers_future:,
      trailers_future:,
      cancel_fn:
    )
      @write_fn = T.let(write_fn, T.proc.params(arg0: Req).void)
      @end_fn = T.let(end_fn, T.proc.void)
      @response_future = T.let(response_future, FutureValue[Res])
      @headers_future = T.let(headers_future, FutureValue[Skir::Headers])
      @trailers_future = T.let(trailers_future, FutureValue[Skir::Headers])
      @cancel_fn = T.let(cancel_fn, T.proc.params(arg0: T.nilable(String)).void)
    end

    # Writes a request message to the outbound stream (respecting stream backpressure).
    sig { params(message: Req).void }
    def write(message)
      @write_fn.call(message)
    end

    # Signals half-close (end of client requests) so the server can finish and respond.
    #
    # Provided as `#end_stream` (with aliases `#close_write`, `#finish`,
    # `#end_writes`, `#close_send`) because `end` is a reserved keyword in Ruby.
    sig { void }
    def end_stream
      @end_fn.call
    end

    alias close_write end_stream
    alias finish end_stream
    alias end_writes end_stream
    alias close_send end_stream

    # Blocks until the server's unary response arrives and returns it.
    sig { returns(Res) }
    def response
      @response_future.value
    end

    # Blocks until initial response headers arrive and returns them.
    sig { returns(Skir::Headers) }
    def headers
      @headers_future.value
    end

    # Blocks until response trailers arrive at stream completion and returns them.
    sig { returns(Skir::Headers) }
    def trailers
      @trailers_future.value
    end

    # Cancels the in-flight stream immediately (sends HTTP/2 `RST_STREAM(CANCEL)`).
    sig { params(reason: T.nilable(String)).void }
    def cancel(reason = nil)
      @cancel_fn.call(reason)
    end
  end

  # Returned by `client.open_stream(bidi_streaming_method)` for full-duplex
  # bidirectional streaming: push requests via {#write} / {#end_stream} while
  # concurrently reading responses via `call.each { |reply| ... }`.
  #
  # Note: Because `end` is a reserved keyword in Ruby, {#end_stream} (aliased as
  # {#close_write}, {#finish}, {#end_writes}, and {#close_send}) is used to
  # half-close the outbound request stream.
  class BidiDuplexCall < ServerStreamingCall
    extend T::Sig
    extend T::Generic

    Elem = type_member
    Req = type_member

    sig do
      params(
        write_fn: T.proc.params(arg0: Req).void,
        end_fn: T.proc.void,
        start_fn: T.proc.returns(InterceptedClientStream[Elem])
      ).void
    end
    def initialize(write_fn:, end_fn:, start_fn:)
      super(start_fn)
      @write_fn = T.let(write_fn, T.proc.params(arg0: Req).void)
      @end_fn = T.let(end_fn, T.proc.void)
    end

    # Writes a request message to the outbound stream (respecting stream backpressure).
    sig { params(message: Req).void }
    def write(message)
      ensure_started
      @write_fn.call(message)
    end

    # Signals half-close (end of client requests) while continuing to read server responses.
    #
    # Provided as `#end_stream` (with aliases `#close_write`, `#finish`,
    # `#end_writes`, `#close_send`) because `end` is a reserved keyword in Ruby.
    sig { void }
    def end_stream
      ensure_started
      @end_fn.call
    end

    alias close_write end_stream
    alias finish end_stream
    alias end_writes end_stream
    alias close_send end_stream
  end

  extend T::Sig

  # Adapts an imperative push-based callback (`writer.write(msg)`) into a
  # streaming handler compatible with {RpcServer#add_method} for
  # response-streaming and bidirectional-streaming methods.
  #
  # When the block returns normally, `writer.close` is called automatically; if
  # it raises an exception, the stream aborts with that error.
  #
  # @example
  #   server.add_method(
  #     WatchUsers,
  #     SkirRpc.using_stream_writer do |req, writer, ctx|
  #       writer.write(event)
  #     end
  #   )
  sig do
    params(
      high_water_mark: Integer,
      handler: T.proc.params(
        arg0: T.untyped,
        arg1: ServerStreamWriter[T.untyped],
        arg2: ServerCallContext[T.untyped]
      ).void
    ).returns(
      T.proc.params(
        arg0: T.untyped,
        arg1: ServerCallContext[T.untyped]
      ).returns(StreamQueue[T.untyped])
    )
  end
  def self.using_stream_writer(high_water_mark: 16, &handler)
    lambda do |input, context|
      queue = StreamQueue[T.untyped].new(high_water_mark: high_water_mark)
      writer = ServerStreamWriter[T.untyped].new(queue, context.cancel_token)
      Thread.new do
        begin
          handler.call(input, writer, context)
          queue.close
        rescue StandardError => e
          queue.abort(e)
        end
      end
      queue
    end
  end
end
