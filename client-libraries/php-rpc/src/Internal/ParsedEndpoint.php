<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Parsed target URL components for an HTTP/2 endpoint subchannel.
 *
 * @internal
 */
final readonly class ParsedEndpoint
{
    public function __construct(
        public string $scheme,
        public string $host,
        public int $port,
        public string $authority,
        public string $basePath,
        public string $origin,
    ) {}

    public function isHttps(): bool
    {
        return $this->scheme === 'https';
    }

    public static function parse(string $url, ?string $authorityOverride = null): self
    {
        $parsed = \parse_url($url);
        if ($parsed === false || !isset($parsed['scheme'], $parsed['host'])) {
            throw new \InvalidArgumentException("Invalid StreamingRpcClient target URL: {$url}");
        }
        $scheme = \strtolower($parsed['scheme']);
        if ($scheme !== 'http' && $scheme !== 'https') {
            throw new \InvalidArgumentException("Unsupported URL scheme '{$scheme}' in {$url}; expected http or https");
        }
        if (isset($parsed['query']) && $parsed['query'] !== '') {
            throw new \InvalidArgumentException("Target URL must not contain a query string: {$url}");
        }

        $rawHost = $parsed['host'];
        $cleanHost = \trim($rawHost, '[]');
        $defaultPort = $scheme === 'https' ? 443 : 80;
        $port = $parsed['port'] ?? $defaultPort;

        $bracketHost = \str_contains($cleanHost, ':') ? "[{$cleanHost}]" : $cleanHost;
        $defaultAuthority = ($port === $defaultPort) ? $bracketHost : "{$bracketHost}:{$port}";
        $authority = $authorityOverride ?? $defaultAuthority;

        $rawPath = $parsed['path'] ?? '/';
        $basePath = ($rawPath === '' || $rawPath === '/') ? '/' : ('/' . \trim($rawPath, '/'));
        $origin = "{$scheme}://{$bracketHost}:{$port}";

        return new self(
            scheme: $scheme,
            host: $cleanHost,
            port: $port,
            authority: $authority,
            basePath: $basePath,
            origin: $origin,
        );
    }
}
