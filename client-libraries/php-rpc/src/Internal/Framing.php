<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\Serializer;
use SkirClient\ServiceError;
use SkirRpc\CompressionCodec;
use SkirRpc\IdentityCodec;

/**
 * 5-byte length-prefixed envelope framing (`[flags: u8][length: u32 BE][payload]`),
 * message serialization/deserialization, and End-Of-Stream envelope encoding.
 *
 * @internal
 */
final class Framing
{
    public const int DEFAULT_MAX_MESSAGE_BYTES = 4 * 1024 * 1024;
    public const int DEFAULT_MIN_COMPRESSION_BYTES = 256;

    public const int FRAME_FLAG_COMPRESSED = 0x01;
    public const int FRAME_FLAG_END_STREAM = 0x02;
    public const int KNOWN_FRAME_FLAGS = self::FRAME_FLAG_COMPRESSED | self::FRAME_FLAG_END_STREAM;

    public const string CONTENT_TYPE_SKIR = 'application/skir';

    private function __construct() {}

    public static function isFramedContentType(?string $contentType): bool
    {
        if ($contentType === null || $contentType === '') {
            return false;
        }
        $mediaType = \strtolower(\trim(\explode(';', $contentType, 2)[0]));
        return $mediaType === self::CONTENT_TYPE_SKIR;
    }

    /**
     * Serializes a typed Skir message to compact Skir binary payload bytes.
     *
     * @template T
     * @param Serializer<T> $serializer
     * @param T $value
     */
    public static function serializeMessage(Serializer $serializer, mixed $value): string
    {
        return $serializer->toBytes($value)->toBytes();
    }

    /**
     * Deserializes raw uncompressed payload bytes via `Serializer::fromBytes()`
     * (accepting both Skir `"skir"` binary and UTF-8 JSON transparently).
     *
     * @template T
     * @param Serializer<T> $serializer
     * @return T
     */
    public static function deserializeMessage(
        Serializer $serializer,
        string $payload,
        bool $keepUnrecognizedValues,
        int $maxNestingDepth = -1,
    ): mixed {
        try {
            return $serializer->fromBytes($payload, $keepUnrecognizedValues, $maxNestingDepth);
        } catch (\Throwable $e) {
            throw new RpcError(
                RpcErrorCode::InvalidArgument,
                "Failed to decode Skir message: {$e->getMessage()}",
                previous: $e,
            );
        }
    }

    /**
     * Encodes an uncompressed message payload into a 5-byte length-prefixed envelope frame.
     */
    public static function encodeEnvelopeFrame(
        string $uncompressedPayload,
        ?CompressionCodec $codec = null,
        int $minCompressionBytes = self::DEFAULT_MIN_COMPRESSION_BYTES,
        int $maxSendMessageBytes = self::DEFAULT_MAX_MESSAGE_BYTES,
    ): string {
        $uncompressedLen = \strlen($uncompressedPayload);
        if ($uncompressedLen > $maxSendMessageBytes) {
            throw new RpcError(
                RpcErrorCode::ResourceExhausted,
                "Outbound message size ({$uncompressedLen} bytes) exceeds maximum ({$maxSendMessageBytes} bytes)",
            );
        }

        $effectiveCodec = $codec ?? new IdentityCodec();
        $flags = 0;
        $wirePayload = $uncompressedPayload;

        if ($effectiveCodec->name() !== 'identity' && $uncompressedLen >= $minCompressionBytes) {
            $wirePayload = $effectiveCodec->compress($uncompressedPayload);
            $flags |= self::FRAME_FLAG_COMPRESSED;
        }

        return \pack('CN', $flags, \strlen($wirePayload)) . $wirePayload;
    }

    /**
     * Encodes a terminal `0x02` End-Of-Stream JSON envelope frame.
     */
    public static function encodeEndStreamFrame(
        EndStreamEnvelope $envelope,
        ?CompressionCodec $codec = null,
        int $minCompressionBytes = self::DEFAULT_MIN_COMPRESSION_BYTES,
        int $maxSendMessageBytes = self::DEFAULT_MAX_MESSAGE_BYTES,
    ): string {
        $wireObj = [
            'code' => $envelope->errorCode === null ? 0 : $envelope->errorCode->wireNumber(),
        ];
        if ($envelope->message !== null && $envelope->message !== '') {
            $wireObj['message'] = $envelope->message;
        }
        if ($envelope->detail !== '') {
            $wireObj['detail'] = $envelope->detail;
        }
        $multi = HeaderUtils::headersToWireMultiMap($envelope->trailers);
        if ($multi !== []) {
            $wireObj['trailers'] = $multi;
        }

        $uncompressed = \json_encode(
            $wireObj,
            \JSON_UNESCAPED_UNICODE | \JSON_UNESCAPED_SLASHES | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR,
        );
        $uncompressedLen = \strlen($uncompressed);
        if ($uncompressedLen > $maxSendMessageBytes) {
            throw new RpcError(
                RpcErrorCode::ResourceExhausted,
                "End-of-stream frame ({$uncompressedLen} bytes) exceeds maximum ({$maxSendMessageBytes} bytes)",
            );
        }

        $effectiveCodec = $codec ?? new IdentityCodec();
        $flags = self::FRAME_FLAG_END_STREAM;
        $wirePayload = $uncompressed;

        if ($effectiveCodec->name() !== 'identity' && $uncompressedLen >= $minCompressionBytes) {
            $wirePayload = $effectiveCodec->compress($uncompressed);
            $flags |= self::FRAME_FLAG_COMPRESSED;
        }

        return \pack('CN', $flags, \strlen($wirePayload)) . $wirePayload;
    }

    public static function decodeEndStreamPayload(string $payload): EndStreamEnvelope
    {
        try {
            $parsed = \json_decode($payload, true, 512, \JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new RpcError(
                RpcErrorCode::Internal,
                "Invalid JSON in SkirRPC end-of-stream frame: {$e->getMessage()}",
                previous: $e,
            );
        }
        if (!\is_array($parsed) || \array_is_list($parsed)) {
            throw new RpcError(RpcErrorCode::Internal, 'Malformed SkirRPC end-of-stream frame payload');
        }

        $errorCode = self::parseWireStatus($parsed['code'] ?? null);
        $message = isset($parsed['message']) && \is_string($parsed['message']) ? $parsed['message'] : null;
        $detail = isset($parsed['detail']) && \is_string($parsed['detail']) ? $parsed['detail'] : '';
        $trailers = HeaderUtils::headersFromWireMultiMap($parsed['trailers'] ?? null);

        return new EndStreamEnvelope(
            errorCode: $errorCode,
            message: $message,
            detail: $detail,
            trailers: $trailers,
        );
    }

    /**
     * Parses wire status (`0` => `null` OK; `1..16` or string name => {@see RpcErrorCode}).
     */
    public static function parseWireStatus(mixed $raw): ?RpcErrorCode
    {
        if ($raw === 0 || $raw === '0') {
            return null;
        }
        if (\is_int($raw)) {
            return RpcErrorCode::fromWireNumber($raw) ?? RpcErrorCode::Unknown;
        }
        if (\is_string($raw)) {
            $trimmed = \strtolower(\trim($raw));
            if ($trimmed === 'ok' || $trimmed === '0') {
                return null;
            }
            if (\preg_match('/^[0-9]+$/', $trimmed) === 1) {
                $num = (int) $trimmed;
                return $num === 0 ? null : (RpcErrorCode::fromWireNumber($num) ?? RpcErrorCode::Unknown);
            }
            return RpcErrorCode::fromCode($trimmed) ?? RpcErrorCode::Unknown;
        }
        return RpcErrorCode::Unknown;
    }

    public static function serviceErrorToRpcError(ServiceError $err): RpcError
    {
        return new RpcError(
            RpcErrorCode::fromHttpStatus($err->statusCode),
            $err->getMessage(),
            previous: $err,
        );
    }
}
