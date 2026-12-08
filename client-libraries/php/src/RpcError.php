<?php

declare(strict_types=1);

namespace SkirClient;

use SkirClient\Internal\JsonFormatter;

/**
 * Structured error thrown by SkirRPC method handlers on the server and
 * surfaced to callers on the client.
 *
 * Supports all 16 canonical {@see RpcErrorCode} status codes, response/trailing
 * {@see Headers}, and zero or more typed Skir detail payloads attached via
 * {@see withDetail()} and decoded via {@see getDetail()} / {@see getDetails()}.
 */
final class RpcError extends \RuntimeException
{
    /**
     * Canonical SkirRPC error code (`RpcErrorCode`).
     *
     * Note: declared without a native type because PHP's built-in `\Exception::$code`
     * is untyped and non-readonly; see {@see $errorCode} for a native `readonly` alias.
     *
     * @var RpcErrorCode
     */
    public $code;

    /** Native readonly alias for {@see $code}. */
    public readonly RpcErrorCode $errorCode;

    public readonly Headers $headers;

    /** @var list<PackedErrorDetail> */
    private array $details = [];

    /**
     * @param RpcErrorCode|string $code Canonical error code enum or string name (e.g. `RpcErrorCode::NotFound` or `'not_found'`).
     * @param ?string $message Optional human-readable error message (defaults to `$code->value`).
     * @param Headers|HeadersBuilder|array<int|string, mixed>|null $headers Optional response/trailing headers attached to the error.
     * @param ?\Throwable $previous Optional underlying exception cause.
     */
    public function __construct(
        RpcErrorCode|string $code,
        ?string $message = null,
        Headers|HeadersBuilder|array|null $headers = null,
        ?\Throwable $previous = null,
    ) {
        $resolved = $code instanceof RpcErrorCode
            ? $code
            : (RpcErrorCode::fromCode($code) ?? RpcErrorCode::Unknown);
        parent::__construct($message ?? $resolved->value, 0, $previous);
        $this->code = $resolved;
        $this->errorCode = $resolved;
        $this->headers = Headers::from($headers);
    }

    /**
     * Attaches a typed Skir detail payload to this error and returns `$this`.
     *
     * @template T
     * @param Serializer<T> $serializer
     * @param T $value
     * @return $this
     */
    public function withDetail(Serializer $serializer, mixed $value): self
    {
        $this->details[] = new PackedErrorDetail(
            typeId: self::getSerializerTypeId($serializer),
            payload: $serializer->toJsonCode($value, readable: false),
        );
        return $this;
    }

    /**
     * Decodes the first attached detail matching `$serializer`, or `null` if none match.
     *
     * @template T
     * @param Serializer<T> $serializer
     * @return ?T
     */
    public function getDetail(Serializer $serializer, bool $keepUnrecognizedValues = true): mixed
    {
        $targetId = self::getSerializerTypeId($serializer);
        foreach ($this->details as $entry) {
            if ($entry->typeId === $targetId) {
                return $serializer->fromBytes($entry->payload, $keepUnrecognizedValues);
            }
        }
        return null;
    }

    /**
     * Decodes all attached details matching `$serializer`.
     *
     * @template T
     * @param Serializer<T> $serializer
     * @return list<T>
     */
    public function getDetails(Serializer $serializer, bool $keepUnrecognizedValues = true): array
    {
        $targetId = self::getSerializerTypeId($serializer);
        $out = [];
        foreach ($this->details as $entry) {
            if ($entry->typeId === $targetId) {
                $out[] = $serializer->fromBytes($entry->payload, $keepUnrecognizedValues);
            }
        }
        return $out;
    }

    /**
     * Returns the raw packed error detail entries attached to this error.
     *
     * @return list<PackedErrorDetail>
     */
    public function packedDetails(): array
    {
        return $this->details;
    }

    /**
     * Replaces or attaches raw packed error details decoded from the wire and returns `$this`.
     *
     * @param list<PackedErrorDetail> $details
     * @return $this
     */
    public function withPackedDetails(array $details): self
    {
        $this->details = $details;
        return $this;
    }

    /**
     * Computes a deterministic cross-language type identifier for any Skir {@see Serializer}.
     *
     * @param Serializer<mixed> $serializer
     */
    public static function getSerializerTypeId(Serializer $serializer): string
    {
        $desc = $serializer->typeDescriptor()->asJson();
        $sig = $desc['type'] ?? null;
        if (\is_array($sig) && isset($sig['kind']) && \is_string($sig['kind'])) {
            $val = $sig['value'] ?? null;
            if (\is_string($val)) {
                return $sig['kind'] . ':' . $val;
            }
            return $sig['kind'] . ':' . JsonFormatter::format($val, pretty: false);
        }
        return 'unknown';
    }
}
