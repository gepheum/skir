# typed: strict
# frozen_string_literal: true

require "set"
require "sorbet-runtime"
require_relative "headers"

module Skir
  # Canonical error status codes for SkirRPC, aligned 1:1 with the 16 non-OK
  # gRPC status codes (`1` through `16`).
  RpcErrorCode = T.type_alias { String }

  # Frozen set of the 16 canonical lowercase SkirRPC error codes.
  VALID_RPC_ERROR_CODES = T.let(
    Set.new(
      %w[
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
      ].map(&:freeze)
    ).freeze,
    T::Set[String]
  )

  # Structured error raised by SkirRPC method handlers on the server and
  # surfaced to callers on the client.
  #
  # Subclasses `RuntimeError` so existing callers rescuing `RuntimeError` remain
  # 100% compatible.
  class RpcError < RuntimeError
    extend T::Sig

    ERROR_CODE_TO_HTTP_STATUS = T.let(
      {
        "cancelled" => 499,
        "unknown" => 500,
        "invalid_argument" => 400,
        "deadline_exceeded" => 504,
        "not_found" => 404,
        "already_exists" => 409,
        "permission_denied" => 403,
        "resource_exhausted" => 429,
        "failed_precondition" => 400,
        "aborted" => 409,
        "out_of_range" => 400,
        "unimplemented" => 501,
        "internal" => 500,
        "unavailable" => 503,
        "data_loss" => 500,
        "unauthenticated" => 401
      }.freeze,
      T::Hash[String, Integer]
    )

    # Canonical {RpcErrorCode} status string (one of {VALID_RPC_ERROR_CODES}).
    sig { returns(RpcErrorCode) }
    attr_reader :code

    # Response headers or trailers associated with this error.
    sig { returns(Headers) }
    attr_reader :headers

    # Optional UTF-8 error detail string (e.g. JSON-serialized Skir payload). Defaults to `""`.
    sig { returns(String) }
    attr_reader :detail

    # Initializes an {RpcError}.
    #
    # @param code [String, Symbol] One of the 16 canonical {VALID_RPC_ERROR_CODES}
    #   (accepts either `"not_found"` or `:not_found`; unknown codes normalize to `"unknown"`).
    # @param message [String, nil] Human-readable error message (defaults to `code`).
    # @param headers [HeadersInit] Optional response headers or trailing metadata.
    # @param detail [String] Optional UTF-8 error detail string (defaults to `""`).
    # @param cause [Exception, nil] Optional underlying exception cause.
    sig do
      params(
        code: T.any(String, Symbol),
        message: T.nilable(String),
        headers: HeadersInit,
        detail: String,
        cause: T.nilable(Exception)
      ).void
    end
    def initialize(code, message = nil, headers: nil, detail: "", cause: nil)
      code_str = code.to_s.downcase
      resolved_code = VALID_RPC_ERROR_CODES.include?(code_str) ? code_str : "unknown"
      resolved_msg = (message || resolved_code).dup.freeze
      super(resolved_msg)
      @code = T.let(resolved_code.dup.freeze, String)
      @error_message = T.let(resolved_msg, String)
      @headers = T.let(Headers.new(headers), Headers)
      @detail = T.let(detail.dup.freeze, String)
      @explicit_cause = T.let(cause, T.nilable(Exception))
    end

    # Human-readable error message.
    sig { returns(String) }
    def message
      @error_message
    end

    # Underlying exception cause if provided explicitly or captured via `raise`.
    sig { returns(T.nilable(Exception)) }
    def cause
      @explicit_cause || super
    end

    # Returns the HTTP status code corresponding to {#code}.
    sig { returns(Integer) }
    def http_status
      RpcError.rpc_error_code_to_http_status(@code)
    end

    # Returns a new {RpcError} with `extra_headers` merged into {#headers}.
    sig { params(extra_headers: HeadersInit).returns(RpcError) }
    def with_headers(extra_headers)
      RpcError.new(
        @code,
        @error_message,
        headers: @headers.merged_with(extra_headers),
        detail: @detail,
        cause: @explicit_cause
      )
    end

    # Returns a new {RpcError} with its {#detail} replaced by `detail`.
    sig { params(detail: String).returns(RpcError) }
    def with_detail(detail)
      RpcError.new(
        @code,
        @error_message,
        headers: @headers,
        detail: detail,
        cause: @explicit_cause
      )
    end

    sig { returns(String) }
    def inspect
      "#<Skir::RpcError code=#{@code.inspect} message=#{@error_message.inspect}>"
    end

    # Maps an HTTP status code to a canonical {RpcErrorCode}.
    sig { params(http_status: Integer).returns(RpcErrorCode) }
    def self.http_status_to_rpc_error_code(http_status)
      case http_status
      when 400, 422
        "invalid_argument"
      when 401
        "unauthenticated"
      when 403
        "permission_denied"
      when 404
        "not_found"
      when 409
        "already_exists"
      when 412
        "failed_precondition"
      when 416
        "out_of_range"
      when 429
        "resource_exhausted"
      when 499
        "cancelled"
      when 501
        "unimplemented"
      when 502, 503
        "unavailable"
      when 408, 504
        "deadline_exceeded"
      else
        http_status >= 400 && http_status < 500 ? "failed_precondition" : "internal"
      end
    end

    # Maps a canonical {RpcErrorCode} to an HTTP status code.
    sig { params(code: T.any(String, Symbol)).returns(Integer) }
    def self.rpc_error_code_to_http_status(code)
      ERROR_CODE_TO_HTTP_STATUS.fetch(code.to_s.downcase, 500)
    end
  end
end
