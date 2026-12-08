<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\Headers;
use SkirClient\HeadersBuilder;

/**
 * Header sanitization and wire conversion helpers for HTTP/1.1, HTTP/2, and `0x02` End-Of-Stream trailers.
 *
 * @internal
 */
final class HeaderUtils
{
    private const array RESERVED_PROTOCOL_HEADERS = [
        'content-type' => true,
        'content-length' => true,
        'content-encoding' => true,
        'transfer-encoding' => true,
        'connection' => true,
        'keep-alive' => true,
        'upgrade' => true,
        'host' => true,
        'te' => true,
        'skir-status' => true,
        'skir-message' => true,
        'skir-error-details-bin' => true,
        'skir-status-details-bin' => true,
        'skir-encoding' => true,
        'skir-accept-encoding' => true,
        'skir-timeout' => true,
    ];

    private function __construct() {}

    public static function isReservedHeader(string $lowerKey): bool
    {
        return isset(self::RESERVED_PROTOCOL_HEADERS[$lowerKey]) || \str_starts_with($lowerKey, ':');
    }

    public static function isValidHeaderName(string $lowerKey): bool
    {
        return \preg_match('/^[a-z0-9._-]+$/', $lowerKey) === 1;
    }

    /**
     * Converts incoming `[name, value]` pairs into user-facing {@see Headers}, excluding pseudo-headers and reserved SkirRPC headers.
     *
     * @param list<array{0: string, 1: string}> $pairs
     */
    public static function userHeadersFromPairs(array $pairs): Headers
    {
        $out = Headers::builder();
        foreach ($pairs as [$rawKey, $val]) {
            $k = \strtolower(\trim($rawKey));
            if (self::isReservedHeader($k) || !self::isValidHeaderName($k)) {
                continue;
            }
            $out->append($k, $val);
        }
        return $out->build();
    }

    /**
     * Appends user-supplied {@see Headers} or {@see HeadersBuilder} into outgoing `[name, value]` pairs, filtering reserved protocol headers.
     *
     * @return list<array{0: string, 1: string}>
     */
    public static function userHeadersToOutgoingPairs(Headers|HeadersBuilder $headers): array
    {
        $out = [];
        foreach ($headers->entries() as [$k, $v]) {
            if (self::isReservedHeader($k) || !self::isValidHeaderName($k)) {
                continue;
            }
            if (\str_contains($v, "\r") || \str_contains($v, "\n")) {
                continue;
            }
            $out[] = [$k, $v];
        }
        return $out;
    }

    /**
     * Serializes user {@see Headers} or {@see HeadersBuilder} to a `[lowercaseKey => list<string>]` map for the `0x02` End-Of-Stream JSON envelope.
     *
     * @return array<string, list<string>>
     */
    public static function headersToWireMultiMap(Headers|HeadersBuilder $headers): array
    {
        $out = [];
        foreach ($headers->toMultiMap() as $k => $vals) {
            if (self::isReservedHeader($k) || !self::isValidHeaderName($k) || $vals === []) {
                continue;
            }
            $out[$k] = $vals;
        }
        return $out;
    }

    /**
     * Parses a `Record<string, list<string>>` from a `0x02` End-Of-Stream JSON envelope into {@see Headers}.
     *
     * @param mixed $rawMap
     */
    public static function headersFromWireMultiMap(mixed $rawMap): Headers
    {
        if (!\is_array($rawMap)) {
            return Headers::empty();
        }
        $out = Headers::builder();
        foreach ($rawMap as $rawKey => $vals) {
            if (!\is_string($rawKey) || !\is_array($vals)) {
                continue;
            }
            $k = \strtolower(\trim($rawKey));
            if (self::isReservedHeader($k) || !self::isValidHeaderName($k)) {
                continue;
            }
            foreach ($vals as $v) {
                if (\is_string($v)) {
                    $out->append($k, $v);
                }
            }
        }
        return $out->build();
    }

    /**
     * Percent-encodes non-ASCII / control characters for `skir-message` header safety.
     */
    public static function encodeStatusMessage(string $message): string
    {
        return (string) \preg_replace_callback(
            '/[^\x20-\x24\x26-\x7e]|%/',
            static fn(array $m): string => \strtoupper(\rawurlencode($m[0])),
            $message,
        );
    }

    /**
     * Decodes a percent-encoded `skir-message` header back into UTF-8.
     */
    public static function decodeStatusMessage(?string $encoded): string
    {
        if ($encoded === null || $encoded === '') {
            return '';
        }
        return \rawurldecode($encoded);
    }
}
