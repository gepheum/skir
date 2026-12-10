# typed: strict
# frozen_string_literal: true

require "json"
require "skir"
require "sorbet-runtime"
require_relative "compression"
require_relative "status"

module SkirRpc
  CONTENT_TYPE_SKIR = T.let("application/skir", String)
  DEFAULT_MAX_MESSAGE_BYTES = T.let(4 * 1024 * 1024, Integer)
  DEFAULT_MIN_COMPRESSION_BYTES = T.let(256, Integer)

  FRAME_FLAG_COMPRESSED = T.let(0x01, Integer)
  FRAME_FLAG_END_STREAM = T.let(0x02, Integer)
  FRAME_HEADER_BYTES = T.let(5, Integer)

  # Terminal `0x02` End-Of-Stream status & trailing metadata decoded from a SkirRPC frame.
  class EndStreamEnvelope
    extend T::Sig

    sig { returns(Status::RpcStatusCode) }
    attr_reader :code

    sig { returns(Skir::Headers) }
    attr_reader :trailers

    sig { returns(T.nilable(String)) }
    attr_reader :message

    sig { returns(T.nilable(T::Array[Skir::PackedErrorDetail])) }
    attr_reader :details

    sig do
      params(
        code: Status::RpcStatusCode,
        trailers: Skir::Headers,
        message: T.nilable(String),
        details: T.nilable(T::Array[Skir::PackedErrorDetail])
      ).void
    end
    def initialize(code:, trailers:, message: nil, details: nil)
      @code = T.let(code, Status::RpcStatusCode)
      @trailers = T.let(trailers, Skir::Headers)
      @message = T.let(message, T.nilable(String))
      @details = T.let(details, T.nilable(T::Array[Skir::PackedErrorDetail]))
      freeze
    end
  end

  # Decoded Skir message frame (`flags & 0x02 == 0`).
  class MessageFrame
    extend T::Sig

    sig { returns(String) }
    attr_reader :payload

    sig { params(payload: String).void }
    def initialize(payload)
      @payload = T.let(payload.b, String)
      freeze
    end
  end

  # Decoded terminal End-Of-Stream frame (`flags & 0x02 != 0`).
  class EndStreamFrame
    extend T::Sig

    sig { returns(EndStreamEnvelope) }
    attr_reader :envelope

    sig { params(envelope: EndStreamEnvelope).void }
    def initialize(envelope)
      @envelope = T.let(envelope, EndStreamEnvelope)
      freeze
    end
  end

  DecodedFrame = T.type_alias { T.any(MessageFrame, EndStreamFrame) }

  module Framing
    extend T::Sig

    # Returns `true` if `content_type` identifies a SkirRPC framed stream (`application/skir`).
    sig { params(content_type: T.nilable(String)).returns(T::Boolean) }
    def self.framed_content_type?(content_type)
      return false if content_type.nil? || content_type.empty?

      media_type = (content_type.split(";", 2)[0] || "").strip.downcase
      media_type == CONTENT_TYPE_SKIR
    end

    # Serializes a typed Skir message to compact Skir binary payload bytes.
    sig do
      type_parameters(:T)
        .params(serializer: Skir::Serializer[T.type_parameter(:T)], value: T.type_parameter(:T))
        .returns(String)
    end
    def self.serialize_message(serializer, value)
      serializer.to_bytes(value)
    end

    # Deserializes raw uncompressed payload bytes via `serializer.from_bytes`
    # (accepting both Skir binary and UTF-8 JSON payloads transparently).
    sig do
      type_parameters(:T)
        .params(
          serializer: Skir::Serializer[T.type_parameter(:T)],
          payload: String,
          keep_unrecognized_values: T::Boolean,
          max_nesting_depth: Integer
        )
        .returns(T.type_parameter(:T))
    end
    def self.deserialize_message(serializer, payload, keep_unrecognized_values, max_nesting_depth: -1)
      serializer.from_bytes(
        payload,
        keep_unrecognized_values: keep_unrecognized_values,
        max_nesting_depth: max_nesting_depth
      )
    rescue StandardError => e
      raise Skir::RpcError.new(
        "invalid_argument",
        "Failed to decode Skir message: #{e.message}",
        cause: e
      )
    end

    # Encodes an uncompressed message payload into a 5-byte length-prefixed frame
    # (`[flags: u8][length: u32 BE][payload]`).
    sig do
      params(
        uncompressed_payload: String,
        codec: CompressionCodec,
        min_compression_bytes: Integer,
        max_send_message_bytes: Integer
      ).returns(String)
    end
    def self.encode_envelope_frame(
      uncompressed_payload,
      codec: Compression::IDENTITY_CODEC,
      min_compression_bytes: DEFAULT_MIN_COMPRESSION_BYTES,
      max_send_message_bytes: DEFAULT_MAX_MESSAGE_BYTES
    )
      raw = uncompressed_payload.b
      if raw.bytesize > max_send_message_bytes
        raise Skir::RpcError.new(
          "resource_exhausted",
          "Outbound message size (#{raw.bytesize} bytes) exceeds maximum (#{max_send_message_bytes} bytes)"
        )
      end

      flags = 0
      wire_payload = raw
      if codec.name != "identity" && raw.bytesize >= min_compression_bytes
        wire_payload = codec.compress(raw)
        flags |= FRAME_FLAG_COMPRESSED
      end
      build_raw_frame(flags, wire_payload)
    end

    # Encodes a terminal `0x02` End-Of-Stream status & trailing metadata envelope frame.
    sig do
      params(
        envelope: EndStreamEnvelope,
        codec: CompressionCodec,
        min_compression_bytes: Integer,
        max_send_message_bytes: Integer
      ).returns(String)
    end
    def self.encode_end_stream_frame(
      envelope,
      codec: Compression::IDENTITY_CODEC,
      min_compression_bytes: DEFAULT_MIN_COMPRESSION_BYTES,
      max_send_message_bytes: DEFAULT_MAX_MESSAGE_BYTES
    )
      wire_obj = T.let(
        { "code" => Status.rpc_status_code_to_wire_number(envelope.code) },
        T::Hash[String, T.untyped]
      )
      msg = envelope.message
      wire_obj["message"] = msg if !msg.nil? && !msg.empty?
      details = envelope.details
      wire_obj["details"] = Status.encode_error_details_base64(details) if !details.nil? && !details.empty?
      multi = headers_to_wire_multimap(envelope.trailers)
      wire_obj["trailers"] = multi unless multi.empty?

      uncompressed = JSON.generate(wire_obj).b
      if uncompressed.bytesize > max_send_message_bytes
        raise Skir::RpcError.new(
          "resource_exhausted",
          "End-of-stream frame (#{uncompressed.bytesize} bytes) exceeds maximum (#{max_send_message_bytes} bytes)"
        )
      end

      flags = FRAME_FLAG_END_STREAM
      wire_payload = uncompressed
      if codec.name != "identity" && uncompressed.bytesize >= min_compression_bytes
        wire_payload = codec.compress(uncompressed)
        flags |= FRAME_FLAG_COMPRESSED
      end
      build_raw_frame(flags, wire_payload)
    end

    # Decodes an uncompressed `0x02` End-Of-Stream JSON payload into an {EndStreamEnvelope}.
    sig { params(payload: String).returns(EndStreamEnvelope) }
    def self.decode_end_stream_payload(payload)
      parsed =
        begin
          JSON.parse(payload.dup.force_encoding(Encoding::UTF_8))
        rescue StandardError => e
          raise Skir::RpcError.new(
            "internal",
            "Invalid JSON in SkirRPC end-of-stream frame: #{e.message}",
            cause: e
          )
        end

      unless parsed.is_a?(Hash)
        raise Skir::RpcError.new("internal", "Malformed SkirRPC end-of-stream frame payload")
      end

      code = Status.parse_rpc_status_code(parsed["code"])
      raw_msg = parsed["message"]
      message = raw_msg.is_a?(String) ? raw_msg : nil

      details = T.let(nil, T.nilable(T::Array[Skir::PackedErrorDetail]))
      raw_details = parsed["details"]
      if raw_details.is_a?(String) && !raw_details.empty?
        begin
          details = Status.decode_error_details_base64(raw_details)
        rescue StandardError => e
          raise Skir::RpcError.new(
            "internal",
            "Malformed error details in end-of-stream frame: #{e.message}",
            cause: e
          )
        end
      end

      trailers = headers_from_wire_multimap(parsed["trailers"])
      EndStreamEnvelope.new(
        code: code,
        message: message,
        details: details,
        trailers: trailers
      )
    end

    sig { params(headers: Skir::Headers).returns(T::Hash[String, T::Array[String]]) }
    def self.headers_to_wire_multimap(headers)
      out = T.let({}, T::Hash[String, T::Array[String]])
      headers.to_multi_hash.each do |k, vals|
        next if k.start_with?(":")

        out[k] = vals unless vals.empty?
      end
      out
    end

    sig { params(raw: T.untyped).returns(Skir::Headers) }
    def self.headers_from_wire_multimap(raw)
      return Skir::Headers.empty unless raw.is_a?(Hash)

      out = Skir::Headers.builder
      raw.each do |k, v|
        next unless k.is_a?(String)

        if v.is_a?(Array)
          v.each { |item| out.append(k, item.to_s) unless item.nil? }
        elsif v.is_a?(String)
          out.append(k, v)
        end
      end
      out.build
    end

    sig { params(flags: Integer, wire_payload: String).returns(String) }
    def self.build_raw_frame(flags, wire_payload)
      b = wire_payload.b
      header = [flags, b.bytesize].pack("CN")
      (header << b).freeze
    end
  end

  # Stateful streaming decoder for 5-byte length-prefixed SkirRPC frames.
  class FrameDecoder
    extend T::Sig

    KNOWN_FLAGS = T.let(FRAME_FLAG_COMPRESSED | FRAME_FLAG_END_STREAM, Integer)

    sig do
      params(
        max_receive_message_bytes: Integer,
        codec: CompressionCodec
      ).void
    end
    def initialize(
      max_receive_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
      codec: Compression::IDENTITY_CODEC
    )
      @buffer = T.let(+"".b, String)
      @end_stream_received = T.let(false, T::Boolean)
      @max_receive_message_bytes = T.let(max_receive_message_bytes, Integer)
      @codec = T.let(codec, CompressionCodec)
    end

    sig { returns(T::Boolean) }
    def received_end_stream?
      @end_stream_received
    end

    # Updates the active inbound decompression codec once HTTP response headers arrive.
    sig { params(codec: CompressionCodec).void }
    def codec=(codec)
      @codec = codec
    end

    # Pushes an incoming `DATA` chunk and returns all complete decoded frames.
    sig { params(chunk: String).returns(T::Array[DecodedFrame]) }
    def push(chunk)
      return [] if chunk.empty?

      @buffer << chunk.b
      frames = T.let([], T::Array[DecodedFrame])

      while @buffer.bytesize >= FRAME_HEADER_BYTES
        if @end_stream_received
          raise Skir::RpcError.new(
            "internal",
            "Received unexpected trailing bytes after End-Of-Stream frame"
          )
        end

        header_pair = T.must(@buffer.byteslice(0, FRAME_HEADER_BYTES)).unpack("CN")
        flags = T.cast(header_pair[0], Integer)
        payload_len = T.cast(header_pair[1], Integer)

        if (flags & ~KNOWN_FLAGS) != 0
          raise Skir::RpcError.new(
            "internal",
            format("Unsupported SkirRPC frame flags: 0x%02x", flags)
          )
        end

        is_compressed = (flags & FRAME_FLAG_COMPRESSED) != 0
        wire_cap =
          if is_compressed
            [@max_receive_message_bytes + 4096, @max_receive_message_bytes * 2].max
          else
            @max_receive_message_bytes
          end

        if payload_len > wire_cap
          raise Skir::RpcError.new(
            "resource_exhausted",
            "Inbound frame length (#{payload_len} bytes) exceeds maximum (#{@max_receive_message_bytes} bytes)"
          )
        end

        total_frame_len = FRAME_HEADER_BYTES + payload_len
        break if @buffer.bytesize < total_frame_len

        wire_payload = T.must(@buffer.byteslice(FRAME_HEADER_BYTES, payload_len))
        @buffer = T.must(@buffer.byteslice(total_frame_len, @buffer.bytesize - total_frame_len))

        uncompressed =
          if is_compressed
            if @codec.name == "identity"
              raise Skir::RpcError.new(
                "internal",
                "Received compressed frame (flag 0x01) without negotiated skir-encoding"
              )
            end
            @codec.decompress(wire_payload, @max_receive_message_bytes)
          else
            wire_payload
          end

        if (flags & FRAME_FLAG_END_STREAM) != 0
          @end_stream_received = true
          frames << EndStreamFrame.new(Framing.decode_end_stream_payload(uncompressed))
        else
          frames << MessageFrame.new(uncompressed)
        end
      end

      frames
    end

    # Verifies at EOF that no partial trailing bytes remain in the frame buffer.
    sig { void }
    def finish
      return if @buffer.empty?

      raise Skir::RpcError.new(
        "data_loss",
        "Truncated SkirRPC frame at end of stream (#{@buffer.bytesize} trailing bytes)"
      )
    end
  end
end
