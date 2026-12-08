<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Headers;
use SkirRpc\Internal\Deferred;

/**
 * Active response stream handle returned inside a {@see ClientInterceptor} chain.
 *
 * @template Resp = mixed
 */
final readonly class InterceptedClientStream
{
    /**
     * @internal
     * @param iterable<int, Resp> $messages
     * @param Deferred<Headers> $headers
     * @param Deferred<Headers> $trailers
     * @param \Closure(string): void $cancelFn
     */
    public function __construct(
        public iterable $messages,
        private Deferred $headers,
        private Deferred $trailers,
        private \Closure $cancelFn,
    ) {}

    /**
     * Awaits and returns the initial HTTP response {@see Headers}.
     */
    public function headers(): Headers
    {
        return $this->headers->await();
    }

    /**
     * Awaits and returns the trailing response {@see Headers} delivered in the terminal End-Of-Stream frame.
     */
    public function trailers(): Headers
    {
        return $this->trailers->await();
    }

    public function cancel(string $reason = 'Cancelled by client'): void
    {
        ($this->cancelFn)($reason);
    }

    /**
     * Returns a copy of this stream with a transformed response `$messages` iterable.
     *
     * @template MappedResp
     * @param iterable<int, MappedResp> $messages
     * @return self<MappedResp>
     */
    public function withMessages(iterable $messages): self
    {
        return new self(
            messages: $messages,
            headers: $this->headers,
            trailers: $this->trailers,
            cancelFn: $this->cancelFn,
        );
    }
}
