<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\PackedErrorDetail;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\Serializer;
use SkirClient\ServiceError;
use SkirRpc\CompressionCodec;
use SkirRpc\IdentityCodec;

/**
 * 5-byte length-prefixed envelope framing (`[flags: u8][length: u32 BE][payload]`),
 * message serialization/deserialization, and binary error details wire encoding.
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
        if ($envelope->details !== []) {
            $wireObj['details'] = self::encodeErrorDetailsBase64($envelope->details);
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

        $details = [];
        if (isset($parsed['details']) && \is_string($parsed['details']) && $parsed['details'] !== '') {
            $details = self::decodeErrorDetailsBase64($parsed['details']);
        }

        $trailers = HeaderUtils::headersFromWireMultiMap($parsed['trailers'] ?? null);

        return new EndStreamEnvelope(
            errorCode: $errorCode,
            message: $message,
            details: $details,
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

    /**
     * Wire layout: `[count: u16 BE] ( [typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload] )*`
     *
     * @param list<PackedErrorDetail> $details
     */
    public static function encodeErrorDetailsWire(array $details): string
    {
        $out = \pack('n', \count($details));
        foreach ($details as $d) {
            $out .= \pack('n', \strlen($d->typeId))
                . $d->typeId
                . \pack('N', \strlen($d->payload))
                . $d->payload;
        }
        return $out;
    }

    /**
     * @return list<PackedErrorDetail>
     */
    public static function decodeErrorDetailsWire(string $buf): array
    {
        $total = \strlen($buf);
        if ($total < 2) {
            return [];
        }
        /** @var array{1: int} $cntUnpacked */
        $cntUnpacked = \unpack('n', \substr($buf, 0, 2));
        $count = $cntUnpacked[1];
        $offset = 2;
        $out = [];

        for ($i = 0; $i < $count; $i++) {
            if ($offset + 2 > $total) {
                break;
            }
            /** @var array{1: int} $idLenUnpacked */
            $idLenUnpacked = \unpack('n', \substr($buf, $offset, 2));
            $idLen = $idLenUnpacked[1];
            $offset += 2;

            if ($offset + $idLen + 4 > $total) {
                break;
            }
            $typeId = \substr($buf, $offset, $idLen);
            $offset += $idLen;

            /** @var array{1: int} $pLenUnpacked */
            $pLenUnpacked = \unpack('N', \substr($buf, $offset, 4));
            $payloadLen = $pLenUnpacked[1];
            $offset += 4;

            if ($payloadLen < 0 || $offset + $payloadLen > $total) {
                break;
            }
            $payload = \substr($buf, $offset, $payloadLen);
            $offset += $payloadLen;

            $out[] = new PackedErrorDetail($typeId, $payload);
        }

        return $out;
    }

    /**
     * @param list<PackedErrorDetail> $details
     */
    public static function encodeErrorDetailsBase64(array $details): string
    {
        return \base64_encode(self::encodeErrorDetailsWire($details));
    }

    /**
     * @return list<PackedErrorDetail>
     */
    public static function decodeErrorDetailsBase64(string $b64): array
    {
        $raw = \base64_decode($b64, true);
        if ($raw === false) {
            throw new RpcError(RpcErrorCode::Internal, 'Invalid Base64 in error details');
        }
        return self::decodeErrorDetailsWire($raw);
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
