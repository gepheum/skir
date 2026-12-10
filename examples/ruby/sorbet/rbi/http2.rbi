# typed: strict

module HTTP2
  CONNECTION_PREFACE_MAGIC = T.let("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", String)
  DEFAULT_FLOW_WINDOW = T.let(65_535, Integer)
  DEFAULT_MAX_CONCURRENT_STREAMS = T.let(100, Integer)

  module Error
    class Error < StandardError; end
    class HandshakeError < Error; end
    class ProtocolError < Error; end
    class CompressionError < ProtocolError; end
    class FlowControlError < ProtocolError; end
    class InternalError < ProtocolError; end
    class StreamClosed < Error; end
    class ConnectionClosed < Error; end
    class StreamLimitExceeded < Error; end
    class FrameSizeError < Error; end
  end

  class Settings
    sig { returns(Integer) }
    def settings_header_table_size; end

    sig { returns(Integer) }
    def settings_enable_push; end

    sig { returns(Integer) }
    def settings_max_concurrent_streams; end

    sig { returns(Integer) }
    def settings_initial_window_size; end

    sig { returns(Integer) }
    def settings_max_frame_size; end

    sig { returns(Integer) }
    def settings_max_header_list_size; end

    sig { params(key: Symbol).returns(Integer) }
    def [](key); end
  end

  module Emitter
    sig { params(event: Symbol, block: T.proc.params(arg0: T.untyped).returns(T.untyped)).void }
    def on(event, &block); end

    sig { params(event: Symbol, block: T.proc.params(arg0: T.untyped).returns(T.untyped)).void }
    def once(event, &block); end
  end

  class Stream
    include Emitter

    sig { returns(Integer) }
    def id; end

    sig { returns(Symbol) }
    def state; end

    sig { returns(T.nilable(Symbol)) }
    def closed; end

    sig { returns(T::Boolean) }
    def closed?; end

    sig { returns(Integer) }
    def local_window; end

    sig { returns(Integer) }
    def remote_window; end

    sig do
      params(
        headers: T.any(T::Array[[String, String]], T::Hash[String, String]),
        end_headers: T::Boolean,
        end_stream: T::Boolean
      ).void
    end
    def headers(headers, end_headers: true, end_stream: false); end

    sig { params(payload: String, end_stream: T::Boolean).void }
    def data(payload, end_stream: true); end

    sig { params(error: Symbol).void }
    def close(error = :stream_closed); end

    sig { void }
    def cancel; end

    sig { void }
    def refuse; end

    sig { params(increment: Integer).void }
    def window_update(increment); end
  end

  class Connection
    include Emitter

    sig { params(settings: T::Hash[Symbol, Integer]).void }
    def initialize(settings = {}); end

    sig { returns(Symbol) }
    def state; end

    sig { returns(Integer) }
    def local_window; end

    sig { returns(Integer) }
    def remote_window; end

    sig { returns(Settings) }
    def local_settings; end

    sig { returns(Settings) }
    def remote_settings; end

    sig { returns(Integer) }
    def active_stream_count; end

    sig { returns(T::Boolean) }
    def closed?; end

    sig { returns(T::Boolean) }
    def closing?; end

    sig { returns(Stream) }
    def new_stream; end

    sig { params(payload: String, blk: T.nilable(T.proc.params(arg0: T.untyped).void)).void }
    def ping(payload, &blk); end

    sig { params(error: Symbol, payload: T.nilable(String)).void }
    def goaway(error = :no_error, payload = nil); end

    sig { params(increment: Integer).void }
    def window_update(increment); end

    sig { params(payload: T.any(T::Hash[Symbol, Integer], T::Array[[Symbol, Integer]])).void }
    def settings(payload); end

    sig { params(data: String).void }
    def receive(data); end

    sig { params(data: String).void }
    def <<(data); end
  end

  class Server < Connection
    sig { params(settings: T::Hash[Symbol, Integer]).void }
    def initialize(settings = {}); end
  end

  class Client < Connection
    sig { params(settings: T::Hash[Symbol, Integer]).void }
    def initialize(settings = {}); end

    sig { void }
    def send_connection_preface; end
  end
end
