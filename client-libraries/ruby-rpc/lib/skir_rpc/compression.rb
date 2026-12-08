# typed: strict
# frozen_string_literal: true

require "skir"
require "sorbet-runtime"
require "zlib"

module SkirRpc
  # Pluggable per-message compression codec negotiated via `skir-encoding` and
  # `skir-accept-encoding` headers.
  module CompressionCodec
    extend T::Sig
    extend T::Helpers
    include Kernel
    interface!

    # Wire encoding name (e.g. `"gzip"`, `"deflate"`, `"zstd"`).
    sig { abstract.returns(String) }
    def name; end

    # Compresses an uncompressed binary frame payload.
    sig { abstract.params(payload: String).returns(String) }
    def compress(payload); end

    # Decompresses a compressed binary frame payload, raising
    # `Skir::RpcError.new("resource_exhausted", ...)` if the uncompressed size
    # exceeds `max_output_bytes`.
    sig { abstract.params(payload: String, max_output_bytes: Integer).returns(String) }
    def decompress(payload, max_output_bytes); end
  end

  # Convenience wrapper for defining a {CompressionCodec} from blocks/lambdas.
  class CustomCompressionCodec
    extend T::Sig
    include CompressionCodec

    sig { override.returns(String) }
    attr_reader :name

    sig do
      params(
        name: String,
        compress: T.proc.params(arg0: String).returns(String),
        decompress: T.proc.params(arg0: String, arg1: Integer).returns(String)
      ).void
    end
    def initialize(name:, compress:, decompress:)
      @name = T.let(name.strip.downcase.freeze, String)
      @compress_fn = T.let(compress, T.proc.params(arg0: String).returns(String))
      @decompress_fn = T.let(decompress, T.proc.params(arg0: String, arg1: Integer).returns(String))
      freeze
    end

    sig { override.params(payload: String).returns(String) }
    def compress(payload)
      @compress_fn.call(payload.b).b
    end

    sig { override.params(payload: String, max_output_bytes: Integer).returns(String) }
    def decompress(payload, max_output_bytes)
      out = @decompress_fn.call(payload.b, max_output_bytes).b
      if out.bytesize > max_output_bytes
        raise Skir::RpcError.new(
          "resource_exhausted",
          "Decompressed '#{@name}' message exceeds maximum size (#{max_output_bytes} bytes)"
        )
      end
      out
    end
  end

  # Pass-through `"identity"` (uncompressed) codec.
  class IdentityCodec
    extend T::Sig
    include CompressionCodec

    sig { override.returns(String) }
    def name
      "identity"
    end

    sig { override.params(payload: String).returns(String) }
    def compress(payload)
      payload.b
    end

    sig { override.params(payload: String, max_output_bytes: Integer).returns(String) }
    def decompress(payload, max_output_bytes)
      b = payload.b
      if b.bytesize > max_output_bytes
        raise Skir::RpcError.new(
          "resource_exhausted",
          "Message size (#{b.bytesize} bytes) exceeds maximum (#{max_output_bytes} bytes)"
        )
      end
      b
    end
  end

  # Built-in `"gzip"` codec with streaming decompression-bomb protection.
  class GzipCodec
    extend T::Sig
    include CompressionCodec

    sig { override.returns(String) }
    def name
      "gzip"
    end

    sig { override.params(payload: String).returns(String) }
    def compress(payload)
      Zlib.gzip(payload.b)
    end

    sig { override.params(payload: String, max_output_bytes: Integer).returns(String) }
    def decompress(payload, max_output_bytes)
      Compression.decompress_zlib_bounded(payload.b, max_output_bytes, window_bits: 15 + 16, codec_name: "gzip")
    end
  end

  # Built-in `"deflate"` codec with streaming decompression-bomb protection.
  class DeflateCodec
    extend T::Sig
    include CompressionCodec

    sig { override.returns(String) }
    def name
      "deflate"
    end

    sig { override.params(payload: String).returns(String) }
    def compress(payload)
      Zlib::Deflate.deflate(payload.b)
    end

    sig { override.params(payload: String, max_output_bytes: Integer).returns(String) }
    def decompress(payload, max_output_bytes)
      raw = payload.b
      begin
        Compression.decompress_zlib_bounded(raw, max_output_bytes, window_bits: 15, codec_name: "deflate")
      rescue Skir::RpcError => e
        raise if e.code == "resource_exhausted"

        Compression.decompress_zlib_bounded(raw, max_output_bytes, window_bits: -15, codec_name: "deflate")
      end
    end
  end

  module Compression
    extend T::Sig

    IDENTITY_CODEC = T.let(IdentityCodec.new.freeze, IdentityCodec)
    GZIP_CODEC = T.let(GzipCodec.new.freeze, GzipCodec)
    DEFLATE_CODEC = T.let(DeflateCodec.new.freeze, DeflateCodec)

    # Decompresses `payload` incrementally via `Zlib::Inflate`, aborting immediately
    # with `resource_exhausted` if output exceeds `max_output_bytes`.
    sig do
      params(
        payload: String,
        max_output_bytes: Integer,
        window_bits: Integer,
        codec_name: String
      ).returns(String)
    end
    def self.decompress_zlib_bounded(payload, max_output_bytes, window_bits:, codec_name:)
      zstream = Zlib::Inflate.new(window_bits)
      out = +"".b
      begin
        zstream.inflate(payload) do |chunk|
          if out.bytesize + chunk.bytesize > max_output_bytes
            raise Skir::RpcError.new(
              "resource_exhausted",
              "Decompressed '#{codec_name}' message exceeds maximum size (#{max_output_bytes} bytes)"
            )
          end
          out << chunk
        end
        tail = zstream.finish
        if !tail.empty?
          if out.bytesize + tail.bytesize > max_output_bytes
            raise Skir::RpcError.new(
              "resource_exhausted",
              "Decompressed '#{codec_name}' message exceeds maximum size (#{max_output_bytes} bytes)"
            )
          end
          out << tail
        end
        out
      rescue Skir::RpcError
        raise
      rescue Zlib::Error => e
        raise Skir::RpcError.new(
          "internal",
          "Failed to decompress '#{codec_name}' frame: #{e.message}",
          cause: e
        )
      ensure
        zstream.close unless zstream.closed?
      end
    end
  end

  # Registry of built-in (`identity`, `gzip`, `deflate`) and custom compression codecs.
  class CompressionRegistry
    extend T::Sig

    sig { params(extra_codecs: T.nilable(T::Array[CompressionCodec])).void }
    def initialize(extra_codecs = nil)
      @codecs = T.let(
        {
          "identity" => Compression::IDENTITY_CODEC,
          "gzip" => Compression::GZIP_CODEC,
          "deflate" => Compression::DEFLATE_CODEC
        },
        T::Hash[String, CompressionCodec]
      )
      extra_codecs&.each do |codec|
        @codecs[codec.name.strip.downcase] = codec
      end
    end

    sig { params(name: T.nilable(String)).returns(T.nilable(CompressionCodec)) }
    def get(name)
      return Compression::IDENTITY_CODEC if name.nil? || name.strip.empty?

      @codecs[name.strip.downcase]
    end

    sig { returns(String) }
    def accept_encoding_header_value
      @codecs.keys.reject { |k| k == "identity" }.join(", ")
    end

    sig { params(accept_encoding: T.nilable(String)).returns(T.nilable(CompressionCodec)) }
    def negotiate(accept_encoding)
      return nil if accept_encoding.nil? || accept_encoding.empty?

      accept_encoding.split(",").each do |raw_token|
        token = (raw_token.split(";", 2)[0] || "").strip.downcase
        next if token.empty? || token == "identity"

        found = @codecs[token]
        return found unless found.nil?
      end
      nil
    end
  end
end
