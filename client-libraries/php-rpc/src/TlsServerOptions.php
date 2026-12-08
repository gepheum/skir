<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * TLS and Mutual TLS (mTLS) configuration options for {@see RpcServer}.
 *
 * Accepts either file paths or inline PEM certificate/key strings!
 */
final readonly class TlsServerOptions
{
    /**
     * @param string $cert Server TLS certificate (PEM string or path to a `.pem`/`.crt` file).
     * @param string $key Server private key (PEM string or path to a `.pem`/`.key` file).
     * @param ?string $ca Optional trusted CA bundle for verifying client certificates (PEM string or file path).
     * @param bool $requireClientCert When `true`, requires and verifies client TLS certificates (mTLS).
     * @param ?string $passphrase Optional passphrase for an encrypted private key.
     */
    public function __construct(
        public string $cert,
        public string $key,
        public ?string $ca = null,
        public bool $requireClientCert = false,
        public ?string $passphrase = null,
    ) {}
}
