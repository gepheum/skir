# typed: strict
# frozen_string_literal: true

require "openssl"
require "sorbet-runtime"

module SkirRpc
  # Server-side TLS and mutual-TLS (mTLS) configuration options for {RpcServer}.
  class TlsServerOptions
    extend T::Sig

    # PEM string, file path, or `OpenSSL::X509::Certificate` for the server certificate.
    sig { returns(T.any(String, OpenSSL::X509::Certificate)) }
    attr_reader :cert

    # PEM string, file path, or `OpenSSL::PKey::PKey` for the server private key.
    sig { returns(T.any(String, OpenSSL::PKey::PKey)) }
    attr_reader :key

    # Optional CA certificate PEM string, file path, or array of PEMs for verifying client certs.
    sig { returns(T.nilable(T.any(String, T::Array[String]))) }
    attr_reader :ca

    # When `true`, requires and verifies client TLS certificates (mTLS). Defaults to `false`.
    sig { returns(T::Boolean) }
    attr_reader :require_client_cert

    sig do
      params(
        cert: T.any(String, OpenSSL::X509::Certificate),
        key: T.any(String, OpenSSL::PKey::PKey),
        ca: T.nilable(T.any(String, T::Array[String])),
        require_client_cert: T::Boolean
      ).void
    end
    def initialize(cert:, key:, ca: nil, require_client_cert: false)
      @cert = T.let(cert, T.any(String, OpenSSL::X509::Certificate))
      @key = T.let(key, T.any(String, OpenSSL::PKey::PKey))
      @ca = T.let(ca, T.nilable(T.any(String, T::Array[String])))
      @require_client_cert = T.let(require_client_cert, T::Boolean)
      freeze
    end

    sig { params(input: T.any(TlsServerOptions, T::Hash[Symbol, T.untyped])).returns(TlsServerOptions) }
    def self.coerce(input)
      return input if input.is_a?(TlsServerOptions)

      new(
        cert: input.fetch(:cert),
        key: input.fetch(:key),
        ca: input[:ca],
        require_client_cert: input[:require_client_cert] ? true : false
      )
    end

    # Builds an `OpenSSL::SSL::SSLContext` advertising ALPN `["h2", "http/1.1"]`.
    sig { returns(OpenSSL::SSL::SSLContext) }
    def to_ssl_context
      ctx = OpenSSL::SSL::SSLContext.new
      certs = TlsHelpers.load_certificates(@cert)
      raise ArgumentError, "No X.509 certificate found in TlsServerOptions#cert" if certs.empty?

      ctx.cert = T.must(certs.first)
      if certs.length > 1 && ctx.respond_to?(:extra_chain_cert=)
        T.unsafe(ctx).extra_chain_cert = certs[1..]
      end
      ctx.key = TlsHelpers.load_private_key(@key)

      ca_val = @ca
      if !ca_val.nil?
        store = OpenSSL::X509::Store.new
        Array(ca_val).each do |entry|
          TlsHelpers.load_certificates(entry).each { |c| store.add_cert(c) }
        end
        ctx.cert_store = store
      end

      if @require_client_cert
        ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
      else
        ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      end

      if ctx.respond_to?(:alpn_select_cb=)
        T.unsafe(ctx).alpn_select_cb = lambda do |protocols|
          if protocols.include?("h2")
            "h2"
          elsif protocols.include?("http/1.1")
            "http/1.1"
          else
            protocols.first
          end
        end
      end

      ctx
    end
  end

  # Client-side TLS and mutual-TLS (mTLS) configuration options for {StreamingRpcClient}.
  class TlsClientOptions
    extend T::Sig

    # Optional trusted server CA certificate PEM string, file path, or array of PEMs.
    sig { returns(T.nilable(T.any(String, T::Array[String]))) }
    attr_reader :ca

    # Optional client certificate PEM string, file path, or `OpenSSL::X509::Certificate` for mTLS.
    sig { returns(T.nilable(T.any(String, OpenSSL::X509::Certificate))) }
    attr_reader :cert

    # Optional client private key PEM string, file path, or `OpenSSL::PKey::PKey` for mTLS.
    sig { returns(T.nilable(T.any(String, OpenSSL::PKey::PKey))) }
    attr_reader :key

    # Optional SNI / hostname verification override.
    sig { returns(T.nilable(String)) }
    attr_reader :servername

    # Whether to verify the server certificate against trusted CAs. Defaults to `true`.
    sig { returns(T::Boolean) }
    attr_reader :reject_unauthorized

    sig do
      params(
        ca: T.nilable(T.any(String, T::Array[String])),
        cert: T.nilable(T.any(String, OpenSSL::X509::Certificate)),
        key: T.nilable(T.any(String, OpenSSL::PKey::PKey)),
        servername: T.nilable(String),
        reject_unauthorized: T::Boolean
      ).void
    end
    def initialize(
      ca: nil,
      cert: nil,
      key: nil,
      servername: nil,
      reject_unauthorized: true
    )
      @ca = T.let(ca, T.nilable(T.any(String, T::Array[String])))
      @cert = T.let(cert, T.nilable(T.any(String, OpenSSL::X509::Certificate)))
      @key = T.let(key, T.nilable(T.any(String, OpenSSL::PKey::PKey)))
      @servername = T.let(servername, T.nilable(String))
      @reject_unauthorized = T.let(reject_unauthorized, T::Boolean)
      freeze
    end

    sig { params(input: T.any(TlsClientOptions, T::Hash[Symbol, T.untyped])).returns(TlsClientOptions) }
    def self.coerce(input)
      return input if input.is_a?(TlsClientOptions)

      reject_val =
        if input.key?(:reject_unauthorized)
          input[:reject_unauthorized] ? true : false
        elsif input.key?(:verify_peer)
          input[:verify_peer] ? true : false
        else
          true
        end

      new(
        ca: input[:ca],
        cert: input[:cert],
        key: input[:key],
        servername: input[:servername],
        reject_unauthorized: reject_val
      )
    end

    # Builds an `OpenSSL::SSL::SSLContext` advertising ALPN `["h2"]`.
    sig { params(alpn_protocols: T::Array[String]).returns(OpenSSL::SSL::SSLContext) }
    def to_ssl_context(alpn_protocols: ["h2"])
      ctx = OpenSSL::SSL::SSLContext.new
      if @reject_unauthorized
        ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
        store = OpenSSL::X509::Store.new
        ca_val = @ca
        if !ca_val.nil?
          Array(ca_val).each do |entry|
            TlsHelpers.load_certificates(entry).each { |c| store.add_cert(c) }
          end
        else
          store.set_default_paths
        end
        ctx.cert_store = store
      else
        ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      end

      cert_val = @cert
      key_val = @key
      if !cert_val.nil? && !key_val.nil?
        certs = TlsHelpers.load_certificates(cert_val)
        ctx.cert = T.must(certs.first) unless certs.empty?
        if certs.length > 1 && ctx.respond_to?(:extra_chain_cert=)
          T.unsafe(ctx).extra_chain_cert = certs[1..]
        end
        ctx.key = TlsHelpers.load_private_key(key_val)
      end

      if ctx.respond_to?(:alpn_protocols=)
        T.unsafe(ctx).alpn_protocols = alpn_protocols
      end

      ctx
    end
  end

  module TlsHelpers
    extend T::Sig

    CERT_PEM_RE = T.let(/-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----/m, Regexp)

    sig { params(source: T.any(String, OpenSSL::X509::Certificate)).returns(T::Array[OpenSSL::X509::Certificate]) }
    def self.load_certificates(source)
      return [source] if source.is_a?(OpenSSL::X509::Certificate)

      pem_text = source.include?("-----BEGIN") ? source : File.read(source)
      matches = pem_text.scan(CERT_PEM_RE)
      return [OpenSSL::X509::Certificate.new(pem_text)] if matches.empty?

      matches.map { |pem| OpenSSL::X509::Certificate.new(T.cast(pem, String)) }
    end

    sig { params(source: T.any(String, OpenSSL::PKey::PKey)).returns(OpenSSL::PKey::PKey) }
    def self.load_private_key(source)
      return source if source.is_a?(OpenSSL::PKey::PKey)

      pem_text = source.include?("-----BEGIN") ? source : File.read(source)
      OpenSSL::PKey.read(pem_text)
    end
  end
end
