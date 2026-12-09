package skirrpc

import (
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"os"
)

// TlsServerOptions configures TLS and optional mutual TLS (mTLS) on [RpcServer].
type TlsServerOptions struct {
	// CertPEM and KeyPEM provide the server certificate and private key in PEM format.
	CertPEM []byte
	KeyPEM  []byte

	// CertFile and KeyFile specify paths to PEM files if CertPEM/KeyPEM are not set.
	CertFile string
	KeyFile  string

	// CAPEM or CAFile specifies the root CA bundle used to verify client
	// certificates when RequireClientCert is true (mTLS).
	CAPEM  []byte
	CAFile string

	// RequireClientCert enables mutual TLS (mTLS) by requiring and verifying
	// client certificates against the configured CA pool.
	RequireClientCert bool

	// TLSConfig optionally supplies a base *tls.Config. When provided,
	// NextProtos will still include "h2" and "http/1.1" if not already set.
	TLSConfig *tls.Config
}

func buildServerTLSConfig(opts *TlsServerOptions) (*tls.Config, error) {
	if opts == nil {
		return nil, nil
	}
	var cfg *tls.Config
	if opts.TLSConfig != nil {
		cfg = opts.TLSConfig.Clone()
	} else {
		cfg = &tls.Config{
			MinVersion: tls.VersionTLS12,
		}
	}

	if len(opts.CertPEM) > 0 && len(opts.KeyPEM) > 0 {
		cert, err := tls.X509KeyPair(opts.CertPEM, opts.KeyPEM)
		if err != nil {
			return nil, fmt.Errorf("skirrpc: invalid server TLS key pair: %w", err)
		}
		cfg.Certificates = append(cfg.Certificates, cert)
	} else if opts.CertFile != "" && opts.KeyFile != "" {
		cert, err := tls.LoadX509KeyPair(opts.CertFile, opts.KeyFile)
		if err != nil {
			return nil, fmt.Errorf("skirrpc: failed to load server TLS key pair: %w", err)
		}
		cfg.Certificates = append(cfg.Certificates, cert)
	}

	var caPEM []byte
	if len(opts.CAPEM) > 0 {
		caPEM = opts.CAPEM
	} else if opts.CAFile != "" {
		b, err := os.ReadFile(opts.CAFile)
		if err != nil {
			return nil, fmt.Errorf("skirrpc: failed to read client CA file: %w", err)
		}
		caPEM = b
	}
	if len(caPEM) > 0 {
		pool := cfg.ClientCAs
		if pool == nil {
			pool = x509.NewCertPool()
		}
		if !pool.AppendCertsFromPEM(caPEM) {
			return nil, fmt.Errorf("skirrpc: failed to parse client CA PEM")
		}
		cfg.ClientCAs = pool
	}
	if opts.RequireClientCert {
		cfg.ClientAuth = tls.RequireAndVerifyClientCert
	}

	if len(cfg.NextProtos) == 0 {
		cfg.NextProtos = []string{"h2", "http/1.1"}
	}
	return cfg, nil
}

// TlsClientOptions configures TLS and optional mutual TLS (mTLS) on [StreamingRpcClient].
type TlsClientOptions struct {
	// CAPEM or CAFile specifies the trusted server root CA bundle in PEM format.
	CAPEM  []byte
	CAFile string

	// CertPEM/KeyPEM or CertFile/KeyFile provide the client certificate and
	// private key for mutual TLS (mTLS).
	CertPEM  []byte
	KeyPEM   []byte
	CertFile string
	KeyFile  string

	// ServerName overrides the TLS SNI / certificate hostname verification name.
	ServerName string

	// InsecureSkipVerify disables server certificate verification (testing only).
	InsecureSkipVerify bool

	// TLSConfig optionally supplies a base *tls.Config.
	TLSConfig *tls.Config
}

func buildClientTLSConfig(opts *TlsClientOptions) (*tls.Config, error) {
	if opts == nil {
		return &tls.Config{
			MinVersion: tls.VersionTLS12,
			NextProtos: []string{"h2"},
		}, nil
	}
	var cfg *tls.Config
	if opts.TLSConfig != nil {
		cfg = opts.TLSConfig.Clone()
	} else {
		cfg = &tls.Config{
			MinVersion: tls.VersionTLS12,
		}
	}

	var caPEM []byte
	if len(opts.CAPEM) > 0 {
		caPEM = opts.CAPEM
	} else if opts.CAFile != "" {
		b, err := os.ReadFile(opts.CAFile)
		if err != nil {
			return nil, fmt.Errorf("skirrpc: failed to read server CA file: %w", err)
		}
		caPEM = b
	}
	if len(caPEM) > 0 {
		pool := cfg.RootCAs
		if pool == nil {
			pool = x509.NewCertPool()
		}
		if !pool.AppendCertsFromPEM(caPEM) {
			return nil, fmt.Errorf("skirrpc: failed to parse server CA PEM")
		}
		cfg.RootCAs = pool
	}

	if len(opts.CertPEM) > 0 && len(opts.KeyPEM) > 0 {
		cert, err := tls.X509KeyPair(opts.CertPEM, opts.KeyPEM)
		if err != nil {
			return nil, fmt.Errorf("skirrpc: invalid client TLS key pair: %w", err)
		}
		cfg.Certificates = append(cfg.Certificates, cert)
	} else if opts.CertFile != "" && opts.KeyFile != "" {
		cert, err := tls.LoadX509KeyPair(opts.CertFile, opts.KeyFile)
		if err != nil {
			return nil, fmt.Errorf("skirrpc: failed to load client TLS key pair: %w", err)
		}
		cfg.Certificates = append(cfg.Certificates, cert)
	}

	if opts.ServerName != "" {
		cfg.ServerName = opts.ServerName
	}
	if opts.InsecureSkipVerify {
		cfg.InsecureSkipVerify = true
	}
	if len(cfg.NextProtos) == 0 {
		cfg.NextProtos = []string{"h2"}
	}
	return cfg, nil
}
