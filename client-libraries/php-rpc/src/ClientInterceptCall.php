<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\AnyMethod;
use SkirClient\Headers;

/**
 * Immutable outgoing call metadata passed to {@see ClientInterceptor}.
 */
final readonly class ClientInterceptCall
{
    /**
     * @param AnyMethod<mixed, mixed> $method
     */
    public function __construct(
        public AnyMethod $method,
        public Headers $headers,
        public ?int $deadlineEpochMs,
    ) {}

    /**
     * Returns a copy of this call with `$name` set to `$value` in {@see $headers}.
     */
    public function withHeader(string $name, string $value): self
    {
        return new self(
            method: $this->method,
            headers: $this->headers->withSet($name, $value),
            deadlineEpochMs: $this->deadlineEpochMs,
        );
    }

    /**
     * Returns a copy of this call with {@see $headers} replaced by `$headers`.
     */
    public function withHeaders(Headers $headers): self
    {
        return new self(
            method: $this->method,
            headers: $headers,
            deadlineEpochMs: $this->deadlineEpochMs,
        );
    }
}
