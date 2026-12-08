use std::io::BufReader;
use std::path::Path;
use std::sync::Arc;

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, ServerName, UnixTime};
use rustls::server::WebPkiClientVerifier;
use rustls::{DigitallySignedStruct, Error as RustlsError, RootCertStore, SignatureScheme};

/// Server-side TLS and mutual-TLS (mTLS) configuration for [`RpcServer`][crate::RpcServer].
///
/// Configures ALPN protocols `["h2", "http/1.1"]` so both HTTP/2 (`StreamingRpcClient`)
/// and HTTP/1.1 (`SimpleRpcClient`, `WebStreamingRpcClient`, Skir Studio) work
/// seamlessly over TLS on the same port.
#[derive(Debug, Clone)]
pub struct TlsServerOptions {
    /// PEM-encoded server certificate chain.
    pub cert_pem: Vec<u8>,
    /// PEM-encoded server private key.
    pub key_pem: Vec<u8>,
    /// Optional PEM-encoded CA certificate(s) used to verify client certificates.
    pub client_ca_pem: Option<Vec<u8>>,
    /// When `true`, requires clients to present a valid certificate signed by
    /// `client_ca_pem` (mTLS). Verified peer certificates are exposed in DER
    /// format via [`ServerCallContext::tls_peer_certificates`][crate::ServerCallContext::tls_peer_certificates].
    pub require_client_cert: bool,
}

impl TlsServerOptions {
    /// Creates [`TlsServerOptions`] from PEM-encoded certificate chain and
    /// private key bytes.
    pub fn new(cert_pem: impl Into<Vec<u8>>, key_pem: impl Into<Vec<u8>>) -> Self {
        Self {
            cert_pem: cert_pem.into(),
            key_pem: key_pem.into(),
            client_ca_pem: None,
            require_client_cert: false,
        }
    }

    /// Loads server certificate chain and private key PEM files from disk.
    pub fn from_files(
        cert_path: impl AsRef<Path>,
        key_path: impl AsRef<Path>,
    ) -> std::io::Result<Self> {
        let cert_pem = std::fs::read(cert_path)?;
        let key_pem = std::fs::read(key_path)?;
        Ok(Self::new(cert_pem, key_pem))
    }

    /// Configures PEM-encoded trusted client CA certificate(s) for mTLS.
    pub fn with_client_ca_pem(mut self, ca_pem: impl Into<Vec<u8>>) -> Self {
        self.client_ca_pem = Some(ca_pem.into());
        self
    }

    /// Configures whether a verified client certificate is mandatory (`true` = mTLS).
    pub fn with_require_client_cert(mut self, require: bool) -> Self {
        self.require_client_cert = require;
        self
    }

    #[allow(deprecated)]
    pub(crate) fn build_server_config(&self) -> Result<Arc<rustls::ServerConfig>, String> {
        let certs = parse_pem_certs(&self.cert_pem)?;
        let key = parse_pem_private_key(&self.key_pem)?;

        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let builder = rustls::ServerConfig::builder_with_provider(Arc::clone(&provider))
            .with_safe_default_protocol_versions()
            .map_err(|e| format!("TLS protocol config error: {e}"))?;

        let builder = if self.require_client_cert || self.client_ca_pem.is_some() {
            let mut client_roots = RootCertStore::empty();
            if let Some(ca_pem) = &self.client_ca_pem {
                for cert in parse_pem_certs(ca_pem)? {
                    client_roots
                        .add(cert)
                        .map_err(|e| format!("Invalid client CA certificate: {e}"))?;
                }
            } else if self.require_client_cert {
                return Err(
                    "TlsServerOptions::require_client_cert is true, but client_ca_pem was not provided"
                        .to_owned(),
                );
            }
            let verifier_builder =
                WebPkiClientVerifier::builder_with_provider(Arc::new(client_roots), provider);
            let verifier = if self.require_client_cert {
                verifier_builder
                    .build()
                    .map_err(|e| format!("Failed to build mTLS client verifier: {e}"))?
            } else {
                verifier_builder
                    .allow_unauthenticated()
                    .build()
                    .map_err(|e| format!("Failed to build optional client verifier: {e}"))?
            };
            builder.with_client_cert_verifier(verifier)
        } else {
            builder.with_no_client_auth()
        };

        let mut config = builder
            .with_single_cert(certs, key)
            .map_err(|e| format!("Invalid server TLS certificate/key pair: {e}"))?;
        config.alpn_protocols = vec![b"h2".to_vec(), b"http/1.1".to_vec()];
        Ok(Arc::new(config))
    }
}

/// Client-side TLS and mutual-TLS (mTLS) configuration for
/// [`StreamingRpcClient`][crate::StreamingRpcClient].
#[derive(Debug, Clone, Default)]
pub struct TlsClientOptions {
    /// Optional PEM-encoded trusted root/CA certificate(s). When omitted, uses
    /// standard Mozilla root certificates (`webpki-roots`).
    pub ca_pem: Option<Vec<u8>>,
    /// Optional PEM-encoded client certificate chain for mutual TLS (mTLS).
    pub cert_pem: Option<Vec<u8>>,
    /// Optional PEM-encoded client private key for mutual TLS (mTLS).
    pub key_pem: Option<Vec<u8>>,
    /// Optional TLS SNI / server-name override when verifying the server's
    /// certificate (for example, when connecting by IP address or `dns:///`).
    pub server_name: Option<String>,
    /// Disables server certificate verification. Only use in local development
    /// or testing with self-signed certificates. Defaults to `false`.
    pub danger_accept_invalid_certs: bool,
}

impl TlsClientOptions {
    /// Creates default [`TlsClientOptions`] trusting standard WebPKI roots.
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets custom PEM-encoded trusted CA certificate(s).
    pub fn with_ca_pem(mut self, ca_pem: impl Into<Vec<u8>>) -> Self {
        self.ca_pem = Some(ca_pem.into());
        self
    }

    /// Configures client certificate chain and private key PEM bytes for mTLS.
    pub fn with_client_identity(
        mut self,
        cert_pem: impl Into<Vec<u8>>,
        key_pem: impl Into<Vec<u8>>,
    ) -> Self {
        self.cert_pem = Some(cert_pem.into());
        self.key_pem = Some(key_pem.into());
        self
    }

    /// Overrides the TLS SNI / certificate hostname used during verification.
    pub fn with_server_name(mut self, server_name: impl Into<String>) -> Self {
        self.server_name = Some(server_name.into());
        self
    }

    /// Configures whether invalid/self-signed server certificates are accepted
    /// without verification. Defaults to `false`.
    pub fn with_danger_accept_invalid_certs(mut self, accept: bool) -> Self {
        self.danger_accept_invalid_certs = accept;
        self
    }

    #[allow(deprecated)]
    pub(crate) fn build_client_config(&self) -> Result<Arc<rustls::ClientConfig>, String> {
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let builder = rustls::ClientConfig::builder_with_provider(Arc::clone(&provider))
            .with_safe_default_protocol_versions()
            .map_err(|e| format!("TLS protocol config error: {e}"))?;

        let mut roots = RootCertStore::empty();
        if let Some(ca_pem) = &self.ca_pem {
            for cert in parse_pem_certs(ca_pem)? {
                roots
                    .add(cert)
                    .map_err(|e| format!("Invalid CA certificate: {e}"))?;
            }
        } else {
            roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        }

        let mut config = match (&self.cert_pem, &self.key_pem) {
            (Some(cert_pem), Some(key_pem)) => {
                let certs = parse_pem_certs(cert_pem)?;
                let key = parse_pem_private_key(key_pem)?;
                builder
                    .with_root_certificates(roots)
                    .with_client_auth_cert(certs, key)
                    .map_err(|e| format!("Invalid client mTLS certificate/key: {e}"))?
            }
            (None, None) => builder.with_root_certificates(roots).with_no_client_auth(),
            _ => {
                return Err(
                    "TlsClientOptions requires both cert_pem and key_pem when configuring mTLS"
                        .to_owned(),
                );
            }
        };

        if self.danger_accept_invalid_certs {
            config
                .dangerous()
                .set_certificate_verifier(Arc::new(NoCertificateVerification(provider)));
        }
        config.alpn_protocols = vec![b"h2".to_vec()];
        Ok(Arc::new(config))
    }
}

fn parse_pem_certs(pem_bytes: &[u8]) -> Result<Vec<CertificateDer<'static>>, String> {
    let mut reader = BufReader::new(pem_bytes);
    let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut reader)
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("Failed to parse PEM certificates: {e}"))?;
    if certs.is_empty() {
        return Err("No certificates found in PEM input".to_owned());
    }
    Ok(certs)
}

fn parse_pem_private_key(pem_bytes: &[u8]) -> Result<PrivateKeyDer<'static>, String> {
    let mut reader = BufReader::new(pem_bytes);
    rustls_pemfile::private_key(&mut reader)
        .map_err(|e| format!("Failed to parse PEM private key: {e}"))?
        .ok_or_else(|| "No private key found in PEM input".to_owned())
}

#[derive(Debug)]
struct NoCertificateVerification(Arc<rustls::crypto::CryptoProvider>);

impl ServerCertVerifier for NoCertificateVerification {
    fn verify_server_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, RustlsError> {
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.0.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, RustlsError> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.0.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}
