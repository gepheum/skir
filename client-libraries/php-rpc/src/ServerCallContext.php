<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\AnyMethod;
use SkirClient\Headers;
use SkirClient\HeadersBuilder;
use SkirRpc\Internal\Timeout;

/**
 * Server-side per-call context passed to every method handler and server interceptor.
 *
 * @template AuthMeta = mixed
 */
final class ServerCallContext
{
    public readonly HeadersBuilder $responseHeaders;
    public readonly HeadersBuilder $responseTrailers;

    /** @var AuthMeta */
    public mixed $auth;

    private bool $cancelled = false;
    private ?\Throwable $cancelReason = null;

    /** @var list<\Closure(): void> */
    private array $cancelCallbacks = [];

    /**
     * @param AnyMethod<mixed, mixed> $method The RPC method descriptor being invoked.
     * @param Headers $requestHeaders Incoming HTTP request headers.
     * @param ?int $deadlineEpochMs Absolute deadline in Unix epoch milliseconds, if a timeout was set.
     * @param string $peer Remote peer address (`ip:port`).
     * @param string $authority Target `:authority` / `Host` header.
     * @param 'framed'|'simple' $protocol Wire protocol over which this call arrived.
     * @param ?array<string, mixed> $tlsPeerCertificate Verified peer TLS certificate array (from `openssl_x509_parse`) when running with TLS/mTLS, or `null`.
     * @param \Closure(): void $flushHeadersFn Callback invoked by {@see flushResponseHeaders()}.
     * @param AuthMeta $initialAuth
     */
    public function __construct(
        public readonly AnyMethod $method,
        public readonly Headers $requestHeaders,
        public readonly ?int $deadlineEpochMs,
        public readonly string $peer,
        public readonly string $authority,
        public readonly string $protocol,
        public readonly ?array $tlsPeerCertificate,
        private readonly \Closure $flushHeadersFn,
        mixed $initialAuth = null,
    ) {
        $this->responseHeaders = Headers::builder();
        $this->responseTrailers = Headers::builder();
        $this->auth = $initialAuth;
    }

    /**
     * Explicitly flushes initial HTTP response headers before yielding/returning the first message.
     */
    public function flushResponseHeaders(): void
    {
        ($this->flushHeadersFn)();
    }

    /**
     * Returns `true` if the client cancelled the stream (`RST_STREAM` / TCP disconnect) or the call deadline expired.
     */
    public function isCancelled(): bool
    {
        return $this->cancelled;
    }

    /**
     * Returns the cancellation cause if {@see isCancelled()} is `true`.
     */
    public function cancelReason(): ?\Throwable
    {
        return $this->cancelReason;
    }

    /**
     * Registers a callback invoked immediately upon client stream cancellation or deadline expiry.
     *
     * @param \Closure(): void $callback
     */
    public function addCancelCallback(\Closure $callback): void
    {
        if ($this->cancelled) {
            $callback();
            return;
        }
        $this->cancelCallbacks[] = $callback;
    }

    /**
     * Milliseconds remaining before {@see $deadlineEpochMs}, or `null` if unbounded.
     */
    public function remainingTimeMs(): ?int
    {
        if ($this->deadlineEpochMs === null) {
            return null;
        }
        return \max(0, $this->deadlineEpochMs - Timeout::nowEpochMillis());
    }

    /**
     * Seconds remaining before {@see $deadlineEpochMs}, or `null` if unbounded.
     */
    public function remainingTimeSecs(): ?float
    {
        $ms = $this->remainingTimeMs();
        return $ms === null ? null : ($ms / 1000.0);
    }

    /**
     * @internal Marks this call context cancelled and notifies all registered callbacks once.
     */
    public function triggerCancel(?\Throwable $reason = null): void
    {
        if ($this->cancelled) {
            return;
        }
        $this->cancelled = true;
        $this->cancelReason = $reason;
        $cbs = $this->cancelCallbacks;
        $this->cancelCallbacks = [];
        foreach ($cbs as $cb) {
            $cb();
        }
    }
}
