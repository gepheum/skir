<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * Resolved endpoint record returned by a custom `$dnsResolver` resolver in {@see StreamingRpcClient}.
 */
final readonly class DnsRecord
{
    /**
     * @param string $address Resolved IPv4/IPv6 address or hostname.
     * @param int $family Address family (`4` or `6`).
     * @param ?int $port Optional per-record port override (e.g. from SRV records or service discovery).
     */
    public function __construct(
        public string $address,
        public int $family = 4,
        public ?int $port = null,
    ) {}
}
