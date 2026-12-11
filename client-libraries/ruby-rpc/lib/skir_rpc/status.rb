# typed: strict
# frozen_string_literal: true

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

    # Decodes a percent-encoded `skir-message` or `skir-detail` header value.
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
