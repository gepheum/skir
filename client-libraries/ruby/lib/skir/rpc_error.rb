# typed: strict
# frozen_string_literal: true

require "json"
require "set"
require "sorbet-runtime"
require_relative "headers"
require_relative "serializer"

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

  # Serialized typed error detail attached to an {RpcError}.
  class PackedErrorDetail
    extend T::Sig

    # Deterministic cross-language Skir type identifier (e.g.
    # `"record:errors.skir:QuotaFailure"` or `"primitive:string"`).
    sig { returns(String) }
    attr_reader :type_id

    # UTF-8 dense JSON (or Skir binary) payload bytes.
    sig { returns(String) }
    attr_reader :payload

    sig { params(type_id: String, payload: String).void }
    def initialize(type_id:, payload:)
      @type_id = T.let(type_id.dup.freeze, String)
      @payload = T.let(payload.b.freeze, String)
      freeze
    end

    sig { params(other: BasicObject).returns(T::Boolean) }
    def ==(other)
      case other
      when PackedErrorDetail
        @type_id == other.type_id && @payload == other.payload
      else
        false
      end
    end

    alias eql? ==

    sig { returns(Integer) }
    def hash
      [PackedErrorDetail, @type_id, @payload].hash
    end
  end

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

    # Initializes an {RpcError}.
    #
    # @param code [String, Symbol] One of the 16 canonical {VALID_RPC_ERROR_CODES}
    #   (accepts either `"not_found"` or `:not_found`; unknown codes normalize to `"unknown"`).
    # @param message [String, nil] Human-readable error message (defaults to `code`).
    # @param headers [HeadersInit] Optional response headers or trailing metadata.
    # @param cause [Exception, nil] Optional underlying exception cause.
    sig do
      params(
        code: T.any(String, Symbol),
        message: T.nilable(String),
        headers: HeadersInit,
        cause: T.nilable(Exception),
        packed_details: T.nilable(T::Array[PackedErrorDetail])
      ).void
    end
    def initialize(code, message = nil, headers: nil, cause: nil, packed_details: nil)
      code_str = code.to_s.downcase
      resolved_code = VALID_RPC_ERROR_CODES.include?(code_str) ? code_str : "unknown"
      resolved_msg = (message || resolved_code).dup.freeze
      super(resolved_msg)
      @code = T.let(resolved_code.dup.freeze, String)
      @error_message = T.let(resolved_msg, String)
      @headers = T.let(Headers.new(headers), Headers)
      @explicit_cause = T.let(cause, T.nilable(Exception))
      @packed_details = T.let(
        packed_details ? packed_details.dup.freeze : [].freeze,
        T::Array[PackedErrorDetail]
      )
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
        cause: @explicit_cause,
        packed_details: @packed_details
      )
    end

    # Returns a new {RpcError} with a typed Skir detail payload appended.
    sig do
      type_parameters(:T)
        .params(serializer: Serializer[T.type_parameter(:T)], value: T.type_parameter(:T))
        .returns(RpcError)
    end
    def with_detail(serializer, value)
      type_id = RpcError.get_serializer_type_id(serializer)
      payload = serializer.to_json_code(value).b
      detail = PackedErrorDetail.new(type_id: type_id, payload: payload)
      RpcError.new(
        @code,
        @error_message,
        headers: @headers,
        cause: @explicit_cause,
        packed_details: @packed_details + [detail]
      )
    end

    # Decodes the first attached detail matching `serializer`, or `nil` if none matches.
    sig do
      type_parameters(:T)
        .params(
          serializer: Serializer[T.type_parameter(:T)],
          keep_unrecognized_values: T::Boolean
        )
        .returns(T.nilable(T.type_parameter(:T)))
    end
    def get_detail(serializer, keep_unrecognized_values: true)
      target_id = RpcError.get_serializer_type_id(serializer)
      @packed_details.each do |entry|
        if entry.type_id == target_id
          return serializer.from_bytes(entry.payload, keep_unrecognized_values: keep_unrecognized_values)
        end
      end
      nil
    end

    # Decodes all attached details matching `serializer`.
    sig do
      type_parameters(:T)
        .params(
          serializer: Serializer[T.type_parameter(:T)],
          keep_unrecognized_values: T::Boolean
        )
        .returns(T::Array[T.type_parameter(:T)])
    end
    def get_details(serializer, keep_unrecognized_values: true)
      target_id = RpcError.get_serializer_type_id(serializer)
      out = T.let([], T::Array[T.type_parameter(:T)])
      @packed_details.each do |entry|
        if entry.type_id == target_id
          out << serializer.from_bytes(entry.payload, keep_unrecognized_values: keep_unrecognized_values)
        end
      end
      out
    end

    # Returns a frozen array of the raw {PackedErrorDetail} entries attached to this error.
    sig { returns(T::Array[PackedErrorDetail]) }
    def packed_details
      @packed_details
    end

    # Returns a new {RpcError} with its raw {PackedErrorDetail} entries replaced by `details`.
    sig { params(details: T::Array[PackedErrorDetail]).returns(RpcError) }
    def with_packed_details(details)
      RpcError.new(
        @code,
        @error_message,
        headers: @headers,
        cause: @explicit_cause,
        packed_details: details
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

    # Computes a deterministic cross-language type identifier matching
    # TypeScript's `getSerializerTypeId` and Python's `get_serializer_type_id`.
    sig { params(serializer: Serializer[T.untyped]).returns(String) }
    def self.get_serializer_type_id(serializer)
      desc = serializer.type_descriptor.as_json
      sig_obj = desc["type"]
      if sig_obj.is_a?(Hash)
        kind = sig_obj["kind"]
        val = sig_obj["value"]
        if kind.is_a?(String)
          return val.is_a?(String) ? "#{kind}:#{val}" : "#{kind}:#{JSON.generate(val)}"
        end
      end
      "unknown"
    end
  end
end
