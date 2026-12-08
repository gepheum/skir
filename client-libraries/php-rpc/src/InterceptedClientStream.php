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
     * @param iterable<int, Resp> $messages
     * @param Deferred<Headers> $headers
     * @param Deferred<Headers> $trailers
     * @param \Closure(string): void $cancelFn
     */
    public function __construct(
        public iterable $messages,
        public Deferred $headers,
        public Deferred $trailers,
        private \Closure $cancelFn,
    ) {}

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
