<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Structured error thrown by SkirRPC method handlers on the server and
 * surfaced to callers on the client.
 *
 * Supports all 16 canonical {@see RpcErrorCode} status codes, response/trailing
 * {@see Headers}, and an optional UTF-8 {@see $detail} string (e.g. a
 * JSON-serialized Skir payload).
 */
final class RpcError extends \RuntimeException
{
    /**
     * Canonical SkirRPC error code (`RpcErrorCode`).
     *
     * Note: `\Throwable::getCode()` returns the canonical integer wire number (`1`..`16`)
     * so standard PHP loggers and exception handlers continue to receive an `int`.
     */
    public readonly RpcErrorCode $errorCode;

    public readonly Headers $headers;

    public readonly string $detail;

    /**
     * @param RpcErrorCode|string $code Canonical error code enum or string name (e.g. `RpcErrorCode::NotFound` or `'not_found'`).
     * @param ?string $message Optional human-readable error message (defaults to `$code->value`).
     * @param Headers|HeadersBuilder|array<int|string, mixed>|null $headers Optional response/trailing headers attached to the error.
     * @param string $detail Optional UTF-8 error detail string (defaults to `''`).
     * @param ?\Throwable $previous Optional underlying exception cause.
     */
    public function __construct(
        RpcErrorCode|string $code,
        ?string $message = null,
        Headers|HeadersBuilder|array|null $headers = null,
        string $detail = '',
        ?\Throwable $previous = null,
    ) {
        $resolved = $code instanceof RpcErrorCode
            ? $code
            : (RpcErrorCode::fromCode($code) ?? RpcErrorCode::Unknown);
        parent::__construct($message ?? $resolved->value, $resolved->wireNumber(), $previous);
        $this->errorCode = $resolved;
        $this->headers = Headers::from($headers);
        $this->detail = $detail;
    }
}
