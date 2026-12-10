# typed: strict
# frozen_string_literal: true

require "http/2"
require "openssl"
require "skir"
require "socket"
require "sorbet-runtime"
require_relative "types"

module SkirRpc
  # Single-threaded non-blocking I/O event loop driving an `HTTP2::Connection`
  # over a `TCPSocket` or `OpenSSL::SSL::SSLSocket`.
  #
  # All interactions with `HTTP2::Connection`, `HTTP2::Stream`, and the underlying
  # socket execute exclusively on the driver's dedicated I/O thread, eliminating
  # HPACK state races and OpenSSL concurrent read/write hazards.
  class H2ConnectionDriver
    extend T::Sig

    RawSocket = T.type_alias { T.any(BasicSocket, OpenSSL::SSL::SSLSocket) }

    OUTBOUND_HIGH_WATER_BYTES = T.let(256 * 1024, Integer)
    OUTBOUND_LOW_WATER_BYTES = T.let(64 * 1024, Integer)

    sig { returns(HTTP2::Connection) }
    attr_reader :conn

    sig { returns(RawSocket) }
    attr_reader :socket

    sig do
      params(
        socket: RawSocket,
        conn: HTTP2::Connection,
        initial_inbound_bytes: String,
        on_disconnect: T.nilable(T.proc.params(arg0: T.nilable(Exception)).void),
        header_read_timeout_ms: Integer,
        idle_timeout_ms: Integer
      ).void
    end
    def initialize(
      socket:,
      conn:,
      initial_inbound_bytes: "".b,
      on_disconnect: nil,
      header_read_timeout_ms: 0,
      idle_timeout_ms: 0
    )
      @socket = T.let(socket, RawSocket)
      @conn = T.let(conn, HTTP2::Connection)
      @initial_inbound_bytes = T.let(initial_inbound_bytes.b, String)
      @on_disconnect = T.let(on_disconnect, T.nilable(T.proc.params(arg0: T.nilable(Exception)).void))
      @header_read_timeout_ms = T.let(header_read_timeout_ms, Integer)
      @idle_timeout_ms = T.let(idle_timeout_ms, Integer)

      @mutex = T.let(Mutex.new, Mutex)
      @drain_cv = T.let(ConditionVariable.new, ConditionVariable)
      @cmd_queue = T.let([], T::Array[T.proc.void])
      @disconnect_listeners = T.let({}, T::Hash[Integer, T.proc.params(arg0: T.nilable(Exception)).void])
      @next_listener_id = T.let(0, Integer)
      @wake_pending = T.let(false, T::Boolean)
      @closed = T.let(false, T::Boolean)
      @buffered_out_bytes = T.let(0, Integer)

      # Allow RFC 9113 `te: trailers` header sent by Node.js, Python h2, and SkirRPC clients
      # (`http-2` gem 1.3.x puts `"te"` in `FORBIDDEN_HEADERS` unless `accept_invalid_headers!` is enabled).
      decompressor = @conn.instance_variable_get(:@decompressor)
      if decompressor.respond_to?(:accept_invalid_headers!)
        T.unsafe(decompressor).accept_invalid_headers!
      end

      r_pipe, w_pipe = IO.pipe
      @r_wake = T.let(r_pipe, IO)
      @w_wake = T.let(w_pipe, IO)
      @out_buffer = T.let(+"".b, String)
      @io_thread = T.let(nil, T.nilable(Thread))

      @conn.on(:frame) do |bytes|
        b = T.cast(bytes, String).b
        @out_buffer << b
        @mutex.synchronize { @buffered_out_bytes = @out_buffer.bytesize }
      end
    end

    # Starts the background I/O thread for this HTTP/2 session.
    sig { returns(H2ConnectionDriver) }
    def start
      @io_thread = Thread.new { run_io_loop }
      self
    end

    sig { returns(T::Boolean) }
    def closed?
      @mutex.synchronize { @closed }
    end

    # Schedules a block to execute on the HTTP/2 connection's I/O thread.
    sig { params(blk: T.proc.void).void }
    def enqueue(&blk)
      if Thread.current == @io_thread
        blk.call
        return
      end

      should_wake = T.let(false, T::Boolean)
      is_closed = T.let(false, T::Boolean)
      @mutex.synchronize do
        if @closed
          is_closed = true
        else
          @cmd_queue << blk
          if !@wake_pending
            @wake_pending = true
            should_wake = true
          end
        end
      end
      return if is_closed

      if should_wake
        begin
          @w_wake.write_nonblock("\0")
        rescue IO::WaitWritable, IOError, Errno::EBADF, Errno::EPIPE
          nil
        end
      end
    end

    # Executes `blk` synchronously on the I/O thread and returns its result.
    sig do
      type_parameters(:R)
        .params(blk: T.proc.returns(T.type_parameter(:R)))
        .returns(T.type_parameter(:R))
    end
    def execute_sync(&blk)
      return blk.call if Thread.current == @io_thread

      fut = FutureValue[T.type_parameter(:R)].new
      accepted = T.let(false, T::Boolean)
      should_wake = T.let(false, T::Boolean)

      @mutex.synchronize do
        if !@closed
          accepted = true
          @cmd_queue << lambda do
            begin
              fut.resolve(blk.call)
            rescue Exception => e # rubocop:disable Lint/RescueException
              fut.reject(e)
            end
          end
          if !@wake_pending
            @wake_pending = true
            should_wake = true
          end
        end
      end

      raise Skir::RpcError.new("unavailable", "HTTP/2 connection is closed") unless accepted

      if should_wake
        begin
          @w_wake.write_nonblock("\0")
        rescue IO::WaitWritable, IOError, Errno::EBADF, Errno::EPIPE
          nil
        end
      end

      fut.value
    end

    # Blocks the calling producer thread when the socket's outbound frame buffer
    # exceeds `OUTBOUND_HIGH_WATER_BYTES`, resuming once drained below
    # `OUTBOUND_LOW_WATER_BYTES`, cancelled, or closed.
    sig { params(cancel_token: T.nilable(CancelToken)).void }
    def wait_for_outbound_drain(cancel_token = nil)
      return if Thread.current == @io_thread

      unsub = T.let(nil, T.nilable(T.proc.void))
      unless cancel_token.nil?
        unsub = cancel_token.add_callback do
          @mutex.synchronize { @drain_cv.broadcast }
        end
      end

      begin
        @mutex.synchronize do
          while !@closed && @buffered_out_bytes > OUTBOUND_HIGH_WATER_BYTES
            if !cancel_token.nil? && cancel_token.cancelled?
              raise(cancel_token.reason || Skir::RpcError.new("cancelled", "Stream cancelled"))
            end
            @drain_cv.wait(@mutex, 0.05)
          end
        end
      ensure
        unsub&.call
      end
    end

    # Registers a per-stream listener notified if the underlying HTTP/2 socket disconnects
    # before the stream completes. Returns an unsubscribe `Proc`.
    sig do
      params(
        blk: T.proc.params(arg0: T.nilable(Exception)).void
      ).returns(T.proc.void)
    end
    def add_disconnect_listener(&blk)
      call_now = T.let(false, T::Boolean)
      id = T.let(0, Integer)
      @mutex.synchronize do
        if @closed
          call_now = true
        else
          @next_listener_id += 1
          id = @next_listener_id
          @disconnect_listeners[id] = blk
        end
      end
      if call_now
        blk.call(nil)
        return -> {}
      end
      lambda do
        @mutex.synchronize { @disconnect_listeners.delete(id) }
        nil
      end
    end

    # Requests immediate shutdown of the socket and I/O loop.
    sig { void }
    def close_now
      should_wake = T.let(false, T::Boolean)
      @mutex.synchronize do
        if !@closed
          @closed = true
          should_wake = true
          @drain_cv.broadcast
        end
      end
      if should_wake
        begin
          @w_wake.write_nonblock("\0")
        rescue IO::WaitWritable, IOError, Errno::EBADF, Errno::EPIPE
          nil
        end
      end
    end

    # Waits up to `timeout_secs` for the I/O thread to terminate.
    sig { params(timeout_secs: T.nilable(Numeric)).void }
    def join(timeout_secs = nil)
      t = @io_thread
      return if t.nil? || t == Thread.current

      if timeout_secs.nil?
        t.join
      else
        t.join(timeout_secs.to_f)
      end
    end

    private

    sig { void }
    def run_io_loop
      disconnect_err = T.let(nil, T.nilable(Exception))
      connected_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      last_activity_at = connected_at
      begin
        if @conn.is_a?(HTTP2::Client)
          @conn.send_connection_preface
        end
        unless @initial_inbound_bytes.empty?
          @conn.receive(@initial_inbound_bytes)
          @initial_inbound_bytes = "".b
        end

        until closed?
          drain_commands

          want_write = T.let(false, T::Boolean)
          flush_status = flush_outbound_nonblock
          break if flush_status == :eof

          want_write = true if flush_status == :wait_writable

          # Read up to 16 chunks per tick so outbound commands are never starved.
          chunks_read = 0
          more_readable = T.let(false, T::Boolean)
          eof_reached = T.let(false, T::Boolean)

          while chunks_read < 16
            res = T.unsafe(@socket).read_nonblock(16_384, exception: false)
            case res
            when String
              if res.empty?
                eof_reached = true
                break
              end
              chunks_read += 1
              last_activity_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              @conn.receive(res)
              break if closed?

              more_readable = true if chunks_read == 16
            when :wait_readable
              break
            when :wait_writable
              want_write = true
              break
            when nil
              eof_reached = true
              break
            end
          end

          drain_commands
          post_flush = flush_outbound_nonblock
          break if eof_reached || post_flush == :eof || closed?

          want_write = true if post_flush == :wait_writable || !@out_buffer.empty?

          # If the connection finished draining after a GOAWAY and has no active
          # streams or pending outbound bytes left, exit cleanly.
          if @conn.state == :closed && @conn.active_stream_count.zero? && @out_buffer.empty?
            break
          end

          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if @conn.active_stream_count.positive?
            last_activity_at = now
          end

          timeout_cap = T.let(0.25, Float)
          if @header_read_timeout_ms.positive? && @conn.state == :waiting_magic
            rem_preface = (connected_at + (@header_read_timeout_ms / 1000.0)) - now
            break if rem_preface <= 0.0

            timeout_cap = rem_preface if rem_preface < timeout_cap
          elsif @idle_timeout_ms.positive? && @conn.state != :waiting_magic && @conn.active_stream_count.zero?
            rem_idle = (last_activity_at + (@idle_timeout_ms / 1000.0)) - now
            if rem_idle <= 0.0
              begin
                @conn.goaway(:no_error) unless @conn.closed?
              rescue StandardError
                nil
              end
              flush_outbound_nonblock
              break
            end
            timeout_cap = rem_idle if rem_idle < timeout_cap
          end

          ssl_has_pending = @socket.is_a?(OpenSSL::SSL::SSLSocket) && @socket.pending.positive?
          select_timeout = (more_readable || ssl_has_pending) ? 0.0 : timeout_cap
          raw_sock_io = @socket.is_a?(OpenSSL::SSL::SSLSocket) ? @socket.to_io : @socket
          read_ios = T.let([@r_wake, raw_sock_io], T::Array[IO])
          write_ios = want_write ? T.let([raw_sock_io], T::Array[IO]) : nil
          ready = IO.select(read_ios, write_ios, nil, select_timeout)
          if ready
            readable_list = ready[0]
            if readable_list&.include?(@r_wake)
              drain_wakeup_pipe
            end
          end
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        disconnect_err = e
      ensure
        # Best-effort final flush of any pending GOAWAY / RST_STREAM bytes before closing socket.
        begin
          flush_outbound_nonblock unless @out_buffer.empty?
        rescue StandardError
          nil
        end

        leftover_cmds = T.let([], T::Array[T.proc.void])
        listeners = T.let([], T::Array[T.proc.params(arg0: T.nilable(Exception)).void])
        @mutex.synchronize do
          @closed = true
          leftover_cmds = @cmd_queue.dup
          @cmd_queue.clear
          listeners = @disconnect_listeners.values
          @disconnect_listeners.clear
          @buffered_out_bytes = 0
          @drain_cv.broadcast
        end

        leftover_cmds.each do |cmd|
          cmd.call
        rescue StandardError
          nil
        end

        close_io_quietly(@socket)
        close_io_quietly(@r_wake)
        close_io_quietly(@w_wake)

        listeners.each do |cb|
          cb.call(disconnect_err)
        rescue StandardError
          nil
        end

        @on_disconnect&.call(disconnect_err)
      end
    end

    sig { void }
    def drain_commands
      cmds = T.let([], T::Array[T.proc.void])
      @mutex.synchronize do
        unless @cmd_queue.empty?
          cmds = @cmd_queue.dup
          @cmd_queue.clear
        end
      end
      cmds.each(&:call)
    end

    sig { void }
    def drain_wakeup_pipe
      @mutex.synchronize { @wake_pending = false }
      loop do
        res = T.unsafe(@r_wake).read_nonblock(1024, exception: false)
        break unless res.is_a?(String) && !res.empty?
      end
    rescue IOError, Errno::EBADF
      nil
    end

    sig { returns(Symbol) }
    def flush_outbound_nonblock
      until @out_buffer.empty?
        res = @socket.write_nonblock(@out_buffer, exception: false)
        case res
        when Integer
          if res <= 0
            return :wait_writable
          elsif res >= @out_buffer.bytesize
            @out_buffer.clear
          else
            @out_buffer = T.must(@out_buffer.byteslice(res, @out_buffer.bytesize - res))
          end
          @mutex.synchronize do
            @buffered_out_bytes = @out_buffer.bytesize
            @drain_cv.broadcast if @buffered_out_bytes <= OUTBOUND_LOW_WATER_BYTES
          end
        when :wait_writable
          return :wait_writable
        when :wait_readable
          return :wait_readable
        end
      end
      :ok
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      :eof
    end

    sig { params(io: T.untyped).void }
    def close_io_quietly(io)
      io.close unless io.closed?
    rescue StandardError
      nil
    end
  end
end
