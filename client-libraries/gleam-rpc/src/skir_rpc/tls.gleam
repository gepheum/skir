import gleam/option.{type Option, None}

/// TLS / mTLS configuration for `RpcServer`.
///
/// When configured, `RpcServer` negotiates ALPN `["h2", "http/1.1"]` on a
/// single port. Set `require_client_cert: True` and provide `ca_pem` to enable
/// mutual TLS (mTLS), exposing the verified peer certificate DER bytes on
/// `ServerCallContext.peer_cert_der`.
pub type TlsServerOptions {
  TlsServerOptions(
    /// Server certificate (or certificate chain) in PEM format.
    cert_pem: String,
    /// Server private key in PEM format.
    key_pem: String,
    /// Optional CA certificate bundle in PEM format for verifying client certs.
    ca_pem: Option(String),
    /// When `True`, requires clients to present a valid certificate signed by
    /// `ca_pem` (mTLS). Defaults to `False`.
    require_client_cert: Bool,
  )
}

/// TLS / mTLS configuration for `StreamingRpcClient`.
pub type TlsClientOptions {
  TlsClientOptions(
    /// Optional CA certificate bundle in PEM format to trust when verifying the
    /// server certificate. When `None`, the system root CAs are used.
    ca_pem: Option(String),
    /// Optional client certificate in PEM format for mTLS.
    cert_pem: Option(String),
    /// Optional client private key in PEM format for mTLS.
    key_pem: Option(String),
    /// Optional TLS SNI server name override.
    server_name: Option(String),
    /// Whether to verify the server certificate against trusted CAs.
    /// Defaults to `True`.
    reject_unauthorized: Bool,
  )
}

/// Returns default `TlsClientOptions` (`reject_unauthorized: True`).
pub fn default_client_options() -> TlsClientOptions {
  TlsClientOptions(
    ca_pem: None,
    cert_pem: None,
    key_pem: None,
    server_name: None,
    reject_unauthorized: True,
  )
}
