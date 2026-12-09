import Foundation
import NIOSSL
import SkirClient

/// TLS / mTLS configuration for ``RpcServer``.
public struct TlsServerOptions: Sendable {
  /// PEM-encoded certificate chain (leaf + intermediates).
  public var certificateChainPem: String
  /// PEM-encoded private key matching the leaf certificate.
  public var privateKeyPem: String
  /// Optional PEM-encoded CA certificate bundle used to verify client certificates (mTLS).
  public var clientCaPem: String?
  /// When `true`, requires clients to present a valid certificate signed by `clientCaPem`.
  public var requireClientCert: Bool

  public init(
    certificateChainPem: String,
    privateKeyPem: String,
    clientCaPem: String? = nil,
    requireClientCert: Bool = false
  ) {
    self.certificateChainPem = certificateChainPem
    self.privateKeyPem = privateKeyPem
    self.clientCaPem = clientCaPem
    self.requireClientCert = requireClientCert
  }

  func makeNIOSSLContext() throws -> NIOSSLContext {
    let certs = try NIOSSLCertificate.fromPEMBytes(Array(certificateChainPem.utf8))
    let key = try NIOSSLPrivateKey(bytes: Array(privateKeyPem.utf8), format: .pem)
    var config = TLSConfiguration.makeServerConfiguration(
      certificateChain: certs.map { .certificate($0) },
      privateKey: .privateKey(key)
    )
    config.applicationProtocols = ["h2", "http/1.1"]
    if let clientCaPem {
      let caCerts = try NIOSSLCertificate.fromPEMBytes(Array(clientCaPem.utf8))
      config.trustRoots = .certificates(caCerts)
      config.certificateVerification =
        requireClientCert ? .noHostnameVerification : .optionalVerification
    } else if requireClientCert {
      config.certificateVerification = .noHostnameVerification
    } else {
      config.certificateVerification = .none
    }
    return try NIOSSLContext(configuration: config)
  }
}

/// TLS / mTLS configuration for ``StreamingRpcClient``.
public struct TlsClientOptions: Sendable {
  /// Optional PEM-encoded CA certificate bundle to trust (in place of system roots).
  public var caPem: String?
  /// Optional PEM-encoded client certificate chain for mutual TLS (mTLS).
  public var clientCertificatePem: String?
  /// Optional PEM-encoded client private key for mutual TLS (mTLS).
  public var clientPrivateKeyPem: String?
  /// Optional server hostname override for SNI and certificate verification.
  public var serverNameOverride: String?
  /// When `true`, disables server certificate verification (testing only!).
  public var insecureSkipVerify: Bool

  public init(
    caPem: String? = nil,
    clientCertificatePem: String? = nil,
    clientPrivateKeyPem: String? = nil,
    serverNameOverride: String? = nil,
    insecureSkipVerify: Bool = false
  ) {
    self.caPem = caPem
    self.clientCertificatePem = clientCertificatePem
    self.clientPrivateKeyPem = clientPrivateKeyPem
    self.serverNameOverride = serverNameOverride
    self.insecureSkipVerify = insecureSkipVerify
  }

  func makeNIOSSLContext() throws -> NIOSSLContext {
    var config = TLSConfiguration.makeClientConfiguration()
    config.applicationProtocols = ["h2"]
    if insecureSkipVerify {
      config.certificateVerification = .none
    } else {
      config.certificateVerification = .fullVerification
    }
    if let caPem {
      let caCerts = try NIOSSLCertificate.fromPEMBytes(Array(caPem.utf8))
      config.trustRoots = .certificates(caCerts)
    }
    if let certPem = clientCertificatePem, let keyPem = clientPrivateKeyPem {
      let certs = try NIOSSLCertificate.fromPEMBytes(Array(certPem.utf8))
      let key = try NIOSSLPrivateKey(bytes: Array(keyPem.utf8), format: .pem)
      config.certificateChain = certs.map { .certificate($0) }
      config.privateKey = .privateKey(key)
    }
    return try NIOSSLContext(configuration: config)
  }
}

/// Information about a verified peer TLS certificate (for mTLS).
public struct PeerCertificateInfo: Sendable {
  /// DER-encoded raw certificate bytes.
  public let derBytes: [UInt8]
  public init(derBytes: [UInt8]) {
    self.derBytes = derBytes
  }
}
