<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * TLS and Mutual TLS (mTLS) configuration options for {@see StreamingRpcClient}.
 *
 * Accepts either file paths or inline PEM certificate/key strings!
 */
final readonly class TlsClientOptions
{
    /**
     * @param ?string $ca Trusted CA bundle for verifying the server certificate (PEM string or file path).
     * @param ?string $cert Client TLS certificate for mTLS (PEM string or file path).
     * @param ?string $key Client private key for mTLS (PEM string or file path).
     * @param ?string $servername Optional TLS SNI / peer hostname override.
     * @param bool $verifyPeer Whether to verify the server certificate and hostname. Defaults to `true`.
     * @param ?string $passphrase Optional passphrase for an encrypted client private key.
     */
    public function __construct(
        public ?string $ca = null,
        public ?string $cert = null,
        public ?string $key = null,
        public ?string $servername = null,
        public bool $verifyPeer = true,
        public ?string $passphrase = null,
    ) {}
}
