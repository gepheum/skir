<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Headers;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

/**
 * Handle for a response-streaming (or iterable bidirectional-streaming) RPC call.
 *
 * Iterate directly with `foreach ($call as $message)`. Breaking out of the `foreach`
 * loop early (or calling {@see cancel()}) immediately transmits an HTTP/2 `RST_STREAM(CANCEL)`
 * frame so the server aborts work right away.
 *
 * @template Resp
 * @implements \IteratorAggregate<int, Resp>
 */
final class ServerStreamingCall implements \IteratorAggregate
{
    /** @var ?InterceptedClientStream<Resp> */
    private ?InterceptedClientStream $started = null;
    private bool $cancelled = false;
    private string $cancelReason = 'Cancelled by client';
    private bool $iterating = false;
    private bool $finished = false;

    /**
     * @internal
     * @param \Closure(): InterceptedClientStream<Resp> $startFn
     */
    public function __construct(
        private readonly \Closure $startFn,
    ) {}

    /**
     * Awaits and returns the initial HTTP response {@see Headers}.
     */
    public function headers(): Headers
    {
        return $this->ensureStarted()->headers->await();
    }

    /**
     * Awaits and returns the trailing response {@see Headers} delivered in the terminal End-Of-Stream frame.
     */
    public function trailers(): Headers
    {
        return $this->ensureStarted()->trailers->await();
    }

    /**
     * Cancels the in-flight stream immediately (`RST_STREAM(CANCEL)`).
     */
    public function cancel(string $reason = 'Cancelled by client'): void
    {
        if ($this->cancelled || $this->finished) {
            return;
        }
        $this->cancelled = true;
        $this->cancelReason = $reason;
        if ($this->started !== null) {
            $this->started->cancel($reason);
        }
    }

    /**
     * Iterates over streamed response messages. Exiting the `foreach` loop early
     * automatically cancels the HTTP/2 stream (`RST_STREAM(CANCEL)`).
     *
     * @return \Generator<int, Resp>
     */
    public function getIterator(): \Generator
    {
        if ($this->iterating) {
            throw new \LogicException('ServerStreamingCall can only be iterated once');
        }
        $this->iterating = true;
        if ($this->cancelled) {
            throw new RpcError(RpcErrorCode::Cancelled, $this->cancelReason);
        }

        $completedNormally = false;
        try {
            $stream = $this->ensureStarted();
            foreach ($stream->messages as $msg) {
                yield $msg;
            }
            $completedNormally = true;
            $this->finished = true;
        } finally {
            if (!$completedNormally) {
                $this->cancel('Consumer exited foreach loop early');
            }
        }
    }

    /**
     * @return InterceptedClientStream<Resp>
     */
    private function ensureStarted(): InterceptedClientStream
    {
        if ($this->started === null) {
            if ($this->cancelled) {
                throw new RpcError(RpcErrorCode::Cancelled, $this->cancelReason);
            }
            $this->started = ($this->startFn)();
            if ($this->cancelled) {
                $this->started->cancel($this->cancelReason);
            }
        }
        return $this->started;
    }
}
