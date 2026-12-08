# typed: strict
# frozen_string_literal: true

require "base64"
require "net/http"
require "openssl"
require "socket"
require "sorbet-runtime"
require "timeout"
require "uri"
require_relative "headers"
require_relative "method"
require_relative "rpc_error"

module Skir
  # Simple HTTP/1.1 SkirRPC unary client built on the Ruby standard library (`Net::HTTP`).
  #
  # Compatible with both HTTP/1.1 ({Service}) and HTTP/2 (`SkirRpc::RpcServer` in
  # the `skir-rpc` gem) SkirRPC services. For streaming RPCs, HTTP/2
  # multiplexing, `dns:///` load balancing, message compression, interceptors,
  # trailing headers, and typed {RpcError} details, use
  # `SkirRpc::StreamingRpcClient` (in the `skir-rpc` gem).
  class SimpleRpcClient
    extend T::Sig

    # Dynamic header provider callback receiving the unary {Method} descriptor.
    HeaderProvider = T.type_alias do
      T.proc.params(arg0: Method[T.untyped, T.untyped]).returns(HeadersInit)
    end

    # Accepted deadline types: Ruby `Time` (which is also Skir's timestamp type)
    # or Unix epoch seconds `Numeric` (`Float` / `Integer`).
    DeadlineInput = T.type_alias { T.any(Time, Numeric) }

    # Initializes a {SimpleRpcClient}.
    #
    # @param url [String] Base `http://` or `https://` URL of the SkirRPC service
    #   (must not contain a query string or fragment).
    # @param headers [HeadersInit, HeaderProvider] Default HTTP headers (or
    #   callable receiving the {Method}, e.g. for OAuth bearer token refresh)
    #   sent on every outgoing RPC.
    # @param default_timeout_secs [Numeric, nil] Default per-call timeout in
    #   seconds if neither `timeout_secs` nor `deadline` is supplied on the call.
    # @param keep_unrecognized_values [Boolean] Whether to retain unrecognized
    #   schema fields/variants when deserializing responses. Defaults to `true`.
    # @param ssl_context [OpenSSL::SSL::SSLContext, nil] Optional custom
    #   `OpenSSL::SSL::SSLContext` for `https://` requests.
    sig do
      params(
        url: String,
        headers: T.any(HeadersInit, HeaderProvider),
        default_timeout_secs: T.nilable(Numeric),
        keep_unrecognized_values: T::Boolean,
        ssl_context: T.nilable(OpenSSL::SSL::SSLContext)
      ).void
    end
    def initialize(
      url,
      headers: nil,
      default_timeout_secs: nil,
      keep_unrecognized_values: true,
      ssl_context: nil
    )
      parsed = URI.parse(url)
      query = parsed.query
      fragment = parsed.fragment
      if (!query.nil? && !query.empty?) || (!fragment.nil? && !fragment.empty?)
        raise ArgumentError, "Service URL must not contain a query string or fragment"
      end

      scheme = parsed.scheme
      raise ArgumentError, "Service URL must start with http:// or https://" unless scheme == "http" || scheme == "https"

      host = parsed.host
      raise ArgumentError, "Service URL must specify a host" if host.nil? || host.empty?

      @uri = T.let(parsed, URI::Generic)
      @host = T.let(host.dup.freeze, String)
      @port = T.let(parsed.port || (scheme == "https" ? 443 : 80), Integer)
      @use_ssl = T.let(scheme == "https", T::Boolean)
      path = parsed.path
      @path = T.let((path.nil? || path.empty? ? "/" : path).dup.freeze, String)
      @default_headers = T.let(headers, T.any(HeadersInit, HeaderProvider))
      @default_timeout_secs = T.let(default_timeout_secs&.to_f, T.nilable(Float))
      @keep_unrecognized_values = T.let(keep_unrecognized_values, T::Boolean)
      @ssl_context = T.let(ssl_context, T.nilable(OpenSSL::SSL::SSLContext))
      freeze
    end

    # Block helper opening a {SimpleRpcClient} and calling {#close} on exit.
    sig do
      type_parameters(:R)
        .params(
          url: String,
          headers: T.any(HeadersInit, HeaderProvider),
          default_timeout_secs: T.nilable(Numeric),
          keep_unrecognized_values: T::Boolean,
          ssl_context: T.nilable(OpenSSL::SSL::SSLContext),
          blk: T.proc.params(arg0: SimpleRpcClient).returns(T.type_parameter(:R))
        )
        .returns(T.type_parameter(:R))
    end
    def self.open(
      url,
      headers: nil,
      default_timeout_secs: nil,
      keep_unrecognized_values: true,
      ssl_context: nil,
      &blk
    )
      client = new(
        url,
        headers: headers,
        default_timeout_secs: default_timeout_secs,
        keep_unrecognized_values: keep_unrecognized_values,
        ssl_context: ssl_context
      )
      begin
        blk.call(client)
      ensure
        client.close
      end
    end

    # Invokes `method` on the remote server over HTTP/1.1 `POST`.
    #
    # @param method [Method] Generated unary {Method} descriptor.
    # @param request [Object] Request payload to serialize and send.
    # @param headers [HeadersInit] Additional per-call HTTP headers overriding
    #   matching client default header keys.
    # @param timeout_secs [Numeric, nil] Relative timeout in seconds for this call.
    # @param deadline [Time, Numeric, nil] Absolute deadline (`Time` or Unix epoch seconds).
    # @param on_headers [Proc, nil] Optional callback invoked once HTTP response headers arrive.
    # @return [Object] Deserialized response object.
    # @raise [RpcError] On non-2xx HTTP status, timeout/deadline expiry, or network failure.
    sig do
      type_parameters(:Req, :Res)
        .params(
          method: Method[T.type_parameter(:Req), T.type_parameter(:Res)],
          request: T.type_parameter(:Req),
          positional_headers: HeadersInit,
          headers: HeadersInit,
          timeout_secs: T.nilable(Numeric),
          deadline: T.nilable(DeadlineInput),
          on_headers: T.nilable(T.proc.params(arg0: Headers).void)
        )
        .returns(T.type_parameter(:Res))
    end
    def invoke_remote(
      method,
      request,
      positional_headers = nil,
      headers: nil,
      timeout_secs: nil,
      deadline: nil,
      on_headers: nil
    )
      ensure_unary_method!(method)

      effective_headers = headers.nil? ? positional_headers : headers
      effective_timeout = resolve_timeout_secs(
        method_name: method.name,
        timeout_secs: timeout_secs,
        deadline: deadline
      )

      request_json = method.request_serializer.to_json_code(request)
      body = "#{method.name}:#{method.number}::#{request_json}"
      merged_headers = resolve_headers(method, effective_headers)
      if effective_timeout && !merged_headers.has?("skir-timeout")
        merged_headers = merged_headers.with_set("skir-timeout", format_timeout_header(effective_timeout * 1000.0))
      end

      http = Net::HTTP.new(@host, @port)
      http.use_ssl = @use_ssl
      apply_ssl_context(http, @ssl_context) if @use_ssl && @ssl_context
      if effective_timeout
        http.open_timeout = effective_timeout
        http.read_timeout = effective_timeout
        T.unsafe(http).write_timeout = effective_timeout if http.respond_to?(:write_timeout=)
      end

      req = Net::HTTP::Post.new(@path)
      req["Content-Type"] = "text/plain; charset=utf-8"
      req["Content-Length"] = body.bytesize.to_s
      req.body = body

      merged_headers.multi_items.each do |k, v|
        next if k == "content-type" || k == "content-length"

        req.add_field(k, v)
      end

      begin
        response = http.request(req)
      rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, Timeout::Error => e
        raise RpcError.new(
          "deadline_exceeded",
          "Deadline exceeded calling #{method.name}",
          cause: e
        )
      rescue SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, EOFError => e
        raise RpcError.new(
          "unavailable",
          "Network error calling #{method.name}: #{e.message}",
          cause: e
        )
      end

      status_code = response.code.to_i
      resp_headers = extract_response_headers(response)
      on_headers&.call(resp_headers)

      content_type = resp_headers.get("content-type") || ""
      response_data = (response.body || "").dup.force_encoding(Encoding::UTF_8).scrub("")

      if status_code >= 200 && status_code < 300
        method.response_serializer.from_json_code(
          response_data,
          keep_unrecognized_values: @keep_unrecognized_values
        )
      else
        raw_status = resp_headers.get("skir-status") || resp_headers.get("x-skir-rpc-code")
        code = parse_header_error_code(raw_status) || RpcError.http_status_to_rpc_error_code(status_code)

        raw_msg = resp_headers.get("skir-message")
        message =
          if !raw_msg.nil? && !raw_msg.empty?
            decode_status_message(raw_msg)
          elsif content_type.match?(/\Atext\/plain\b/i) && !response_data.empty?
            "HTTP status #{status_code}: #{response_data}"
          else
            "HTTP status #{status_code}"
          end

        err = RpcError.new(code, message, headers: resp_headers)
        raw_details = resp_headers.get("skir-error-details-bin") || resp_headers.get("skir-status-details-bin")
        if !raw_details.nil? && !raw_details.empty?
          details = decode_error_details_base64(raw_details)
          err = err.with_packed_details(details) unless details.empty?
        end
        raise err
      end
    end

    # No-op close method for lifecycle symmetry with `SkirRpc::StreamingRpcClient`.
    sig { void }
    def close; end

    private

    sig { params(method: T.untyped).void }
    def ensure_unary_method!(method)
      if !method.is_a?(Method) || method.request_stream || method.response_stream
        method_name = method.respond_to?(:name) ? T.unsafe(method).name : method.inspect
        raise TypeError,
              "SimpleRpcClient only supports unary Skir::Method descriptors, got streaming method '#{method_name}'. " \
              "Use SkirRpc::StreamingRpcClient from 'skir-rpc' for streaming methods."
      end
    end

    sig do
      params(
        method: Method[T.untyped, T.untyped],
        per_call_headers: HeadersInit
      ).returns(Headers)
    end
    def resolve_headers(method, per_call_headers)
      base = Headers.new
      default_hdrs = @default_headers
      if default_hdrs.is_a?(Proc)
        provided = default_hdrs.call(method)
        base = base.overridden_with(provided)
      elsif !default_hdrs.nil?
        base = base.overridden_with(default_hdrs)
      end
      base.overridden_with(per_call_headers)
    end

    sig do
      params(
        method_name: String,
        timeout_secs: T.nilable(Numeric),
        deadline: T.nilable(DeadlineInput)
      ).returns(T.nilable(Float))
    end
    def resolve_timeout_secs(method_name:, timeout_secs:, deadline:)
      candidates = T.let([], T::Array[Float])
      if !timeout_secs.nil?
        candidates << timeout_secs.to_f
      elsif !@default_timeout_secs.nil? && deadline.nil?
        candidates << @default_timeout_secs
      end

      unless deadline.nil?
        deadline_epoch = deadline.is_a?(Time) ? deadline.to_f : deadline.to_f
        candidates << (deadline_epoch - Time.now.to_f)
      end

      return nil if candidates.empty?

      remaining = T.must(candidates.min)
      if remaining <= 0.0
        raise RpcError.new(
          "deadline_exceeded",
          "Deadline exceeded before calling #{method_name}"
        )
      end
      remaining
    end

    sig { params(timeout_ms: Float).returns(String) }
    def format_timeout_header(timeout_ms)
      clamped_ms = [1, timeout_ms.ceil].max
      return "#{clamped_ms}m" if clamped_ms < 100_000_000

      seconds = (clamped_ms / 1000.0).ceil
      return "#{seconds}S" if seconds < 100_000_000

      minutes = (seconds / 60.0).ceil
      return "#{minutes}M" if minutes < 100_000_000

      hours = [99_999_999, (minutes / 60.0).ceil].min
      "#{hours}H"
    end

    WIRE_NUMBER_TO_ERROR_CODE = T.let(
      {
        1 => "cancelled",
        2 => "unknown",
        3 => "invalid_argument",
        4 => "deadline_exceeded",
        5 => "not_found",
        6 => "already_exists",
        7 => "permission_denied",
        8 => "resource_exhausted",
        9 => "failed_precondition",
        10 => "aborted",
        11 => "out_of_range",
        12 => "unimplemented",
        13 => "internal",
        14 => "unavailable",
        15 => "data_loss",
        16 => "unauthenticated"
      }.transform_values(&:freeze).freeze,
      T::Hash[Integer, String]
    )
    private_constant :WIRE_NUMBER_TO_ERROR_CODE

    sig { params(raw: T.nilable(String)).returns(T.nilable(RpcErrorCode)) }
    def parse_header_error_code(raw)
      return nil if raw.nil?

      stripped = raw.strip
      return nil if stripped.empty?

      if stripped.match?(/\A[0-9]+\z/)
        return WIRE_NUMBER_TO_ERROR_CODE[stripped.to_i]
      end

      normalized = stripped.downcase
      VALID_RPC_ERROR_CODES.include?(normalized) ? normalized : nil
    end

    sig { params(encoded: String).returns(String) }
    def decode_status_message(encoded)
      URI.decode_www_form_component(encoded.gsub("+", "%2B")).scrub("\uFFFD")
    rescue ArgumentError
      encoded
    end

    sig { params(b64: String).returns(T::Array[PackedErrorDetail]) }
    def decode_error_details_base64(b64)
      cleaned = b64.strip
      pad_len = (4 - (cleaned.length % 4)) % 4
      padded = pad_len.zero? ? cleaned : "#{cleaned}#{'=' * pad_len}"
      raw = Base64.decode64(padded).b
      return [] if raw.bytesize < 2

      count = T.cast(raw.unpack1("n"), Integer)
      offset = 2
      out = T.let([], T::Array[PackedErrorDetail])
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
        out << PackedErrorDetail.new(type_id: type_id, payload: payload)
      end
      out
    end

    sig { params(response: Net::HTTPResponse).returns(Headers) }
    def extract_response_headers(response)
      out = Headers.builder
      response.each_header do |key, _|
        fields = response.get_fields(key)
        fields&.each { |val| out.append(key, val) }
      end
      out.build
    end

    sig { params(http: Net::HTTP, ssl_ctx: OpenSSL::SSL::SSLContext).void }
    def apply_ssl_context(http, ssl_ctx)
      unsafe_http = T.unsafe(http)
      unsafe_ctx = T.unsafe(ssl_ctx)
      http.ca_file = unsafe_ctx.ca_file if ssl_ctx.respond_to?(:ca_file) && unsafe_ctx.ca_file
      http.ca_path = unsafe_ctx.ca_path if ssl_ctx.respond_to?(:ca_path) && unsafe_ctx.ca_path
      http.cert = ssl_ctx.cert if ssl_ctx.cert
      http.cert_store = ssl_ctx.cert_store if ssl_ctx.cert_store
      http.ciphers = unsafe_ctx.ciphers if ssl_ctx.respond_to?(:ciphers) && unsafe_ctx.ciphers
      if ssl_ctx.respond_to?(:extra_chain_cert) && unsafe_ctx.extra_chain_cert
        unsafe_http.extra_chain_cert = unsafe_ctx.extra_chain_cert
      end
      http.key = ssl_ctx.key if ssl_ctx.key
      http.ssl_timeout = unsafe_ctx.ssl_timeout if ssl_ctx.respond_to?(:ssl_timeout) && unsafe_ctx.ssl_timeout
      http.verify_callback = ssl_ctx.verify_callback if ssl_ctx.verify_callback
      http.verify_depth = ssl_ctx.verify_depth if ssl_ctx.verify_depth
      http.verify_mode = ssl_ctx.verify_mode if ssl_ctx.verify_mode
      if ssl_ctx.respond_to?(:verify_hostname) && !unsafe_ctx.verify_hostname.nil?
        unsafe_http.verify_hostname = unsafe_ctx.verify_hostname
      end
    end
  end

  # Alias for {SimpleRpcClient}, retained for backward compatibility.
  #
  # @deprecated Use {SimpleRpcClient} instead.
  ServiceClient = SimpleRpcClient
end
