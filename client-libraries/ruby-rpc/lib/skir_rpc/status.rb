# typed: strict
# frozen_string_literal: true

require "base64"
require "skir"
require "sorbet-runtime"
require "uri"

module SkirRpc
  module Status
    extend T::Sig

    # Canonical SkirRPC status string (`"ok"` or one of the 16 `Skir::RpcErrorCode` strings).
    RpcStatusCode = T.type_alias { String }

    WIRE_NUMBER_TO_STATUS_CODE = T.let(
      %w[
        ok
        cancelled
        unknown
        invalid_argument
        deadline_exceeded
        not_found
        already_exists
        permission_denied
        resource_exhausted
        failed_precondition
        aborted
        out_of_range
        unimplemented
        internal
        unavailable
        data_loss
        unauthenticated
      ].map(&:freeze).freeze,
      T::Array[String]
    )

    STATUS_CODE_TO_WIRE_NUMBER = T.let(
      WIRE_NUMBER_TO_STATUS_CODE.each_with_index.to_h.freeze,
      T::Hash[String, Integer]
    )

    # Converts a status code string (`"ok"` or error code) to its wire integer (`0..16`).
    sig { params(code: T.any(String, Symbol)).returns(Integer) }
    def self.rpc_status_code_to_wire_number(code)
      STATUS_CODE_TO_WIRE_NUMBER.fetch(code.to_s.downcase, 2)
    end

    # Parses a raw integer or string status code from wire JSON or HTTP headers.
    sig { params(raw: T.untyped).returns(RpcStatusCode) }
    def self.parse_rpc_status_code(raw)
      return "unknown" if raw.nil? || raw == ""

      if raw.is_a?(Integer)
        if raw >= 0 && raw < WIRE_NUMBER_TO_STATUS_CODE.length
          return T.must(WIRE_NUMBER_TO_STATUS_CODE[raw])
        end

        return "unknown"
      end

      if raw.is_a?(String)
        stripped = raw.strip
        if stripped.match?(/\A[0-9]+\z/)
          idx = stripped.to_i
          if idx >= 0 && idx < WIRE_NUMBER_TO_STATUS_CODE.length
            return T.must(WIRE_NUMBER_TO_STATUS_CODE[idx])
          end

          return "unknown"
        end
        normalized = stripped.downcase
        return normalized if STATUS_CODE_TO_WIRE_NUMBER.key?(normalized)
      end

      "unknown"
    end

    # Encodes `Skir::PackedErrorDetail` entries into
    # `[count: u16 BE] ([id_len: u16 BE][id_utf8][payload_len: u32 BE][payload])*`.
    sig { params(details: T::Array[Skir::PackedErrorDetail]).returns(String) }
    def self.encode_error_details_wire(details)
      buf = +[details.length].pack("n")
      details.each do |item|
        id_bytes = item.type_id.b
        payload_bytes = item.payload.b
        buf << [id_bytes.bytesize].pack("n")
        buf << id_bytes
        buf << [payload_bytes.bytesize].pack("N")
        buf << payload_bytes
      end
      buf.freeze
    end

    # Decodes binary wire error details into an array of `Skir::PackedErrorDetail`.
    sig { params(buf: String).returns(T::Array[Skir::PackedErrorDetail]) }
    def self.decode_error_details_wire(buf)
      raw = buf.b
      return [] if raw.bytesize < 2

      count = T.cast(raw.unpack1("n"), Integer)
      offset = 2
      out = T.let([], T::Array[Skir::PackedErrorDetail])
      count.times do
        break if offset + 2 > raw.bytesize

        id_len = T.cast(T.must(raw.byteslice(offset, 2)).unpack1("n"), Integer)
        offset += 2
        break if offset + id_len + 4 > raw.bytesize

        type_id = T.must(raw.byteslice(offset, id_len)).force_encoding(Encoding::UTF_8).scrub("\uFFFD")
        offset += id_len
        payload_len = T.cast(T.must(raw.byteslice(offset, 4)).unpack1("N"), Integer)
        offset += 4
        break if offset + payload_len > raw.bytesize

        payload = T.must(raw.byteslice(offset, payload_len))
        offset += payload_len
        out << Skir::PackedErrorDetail.new(type_id: type_id, payload: payload)
      end
      out
    end

    # Encodes `Skir::PackedErrorDetail` entries as a Base64 string.
    sig { params(details: T::Array[Skir::PackedErrorDetail]).returns(String) }
    def self.encode_error_details_base64(details)
      Base64.strict_encode64(encode_error_details_wire(details))
    end

    # Decodes a Base64 string of packed error details.
    sig { params(b64: String).returns(T::Array[Skir::PackedErrorDetail]) }
    def self.decode_error_details_base64(b64)
      pad_len = (4 - (b64.length % 4)) % 4
      padded = pad_len.zero? ? b64 : "#{b64}#{'=' * pad_len}"
      decode_error_details_wire(Base64.decode64(padded))
    end

    # Translates a legacy `Skir::ServiceError` into an `Skir::RpcError`.
    sig { params(err: Skir::ServiceError).returns(Skir::RpcError) }
    def self.service_error_to_rpc_error(err)
      Skir::RpcError.new(
        Skir::RpcError.http_status_to_rpc_error_code(err.status_code),
        err.error_message,
        cause: err
      )
    end

    # Percent-encodes `%`, non-ASCII, and control characters for HTTP/2 header safety.
    sig { params(message: String).returns(String) }
    def self.encode_status_message(message)
      out = +""
      message.each_char do |ch|
        ord = ch.ord
        if (ord >= 0x20 && ord <= 0x24) || (ord >= 0x26 && ord <= 0x7E)
          out << ch
        else
          ch.b.each_byte do |b|
            out << format("%%%02X", b)
          end
        end
      end
      out
    end

    # Decodes a percent-encoded `skir-message` header value.
    sig { params(encoded: T.nilable(String)).returns(String) }
    def self.decode_status_message(encoded)
      return "" if encoded.nil? || encoded.empty?

      begin
        URI.decode_www_form_component(encoded.gsub("+", "%2B")).scrub("\uFFFD")
      rescue ArgumentError
        encoded
      end
    end
  end
end
