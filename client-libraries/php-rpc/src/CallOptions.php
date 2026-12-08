<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Headers;
use SkirClient\HeadersBuilder;
use SkirClient\Timestamp;

/**
 * Per-call options for {@see StreamingRpcClient::invokeRemote()} and {@see StreamingRpcClient::openStream()}.
 */
final readonly class CallOptions
{
    /**
     * @param Headers|HeadersBuilder|array<int|string, mixed>|null $headers Per-call HTTP headers overriding matching client default header keys.
     * @param ?float $timeoutSecs Relative timeout in seconds for this call.
     * @param \DateTimeInterface|Timestamp|float|int|null $deadline Absolute deadline (`DateTimeInterface`, Skir `Timestamp`, or Unix epoch seconds).
     * @param ?ServerCallContext<mixed> $parentContext Upstream server call context to cascade remaining deadline budget and cooperative cancellation from.
     * @param ?CancellationToken $cancellationToken External cooperative cancellation token.
     * @param ?bool $waitForReady Overrides client `waitForReady` for this call.
     * @param ?string $requestCompression Overrides client `requestCompression` for this call (`'gzip'`, `'deflate'`, `'identity'`, etc.).
     * @param RetryPolicy|false|null $retryPolicy Overrides client unary `retryPolicy` for this call (`false` disables retries for this call).
     * @param ?\Closure(Headers): void $onHeaders Callback invoked once initial HTTP response headers arrive.
     * @param ?\Closure(Headers): void $onTrailers Callback invoked once trailing metadata arrives in the terminal End-Of-Stream frame.
     */
    public function __construct(
        public Headers|HeadersBuilder|array|null $headers = null,
        public ?float $timeoutSecs = null,
        public \DateTimeInterface|Timestamp|float|int|null $deadline = null,
        public ?ServerCallContext $parentContext = null,
        public ?CancellationToken $cancellationToken = null,
        public ?bool $waitForReady = null,
        public ?string $requestCompression = null,
        public RetryPolicy|false|null $retryPolicy = null,
        public ?\Closure $onHeaders = null,
        public ?\Closure $onTrailers = null,
    ) {}
}
