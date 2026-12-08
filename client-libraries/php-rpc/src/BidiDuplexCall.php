<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Headers;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\Internal\FiberQueue;

/**
 * Full-duplex bidirectional streaming call handle returned by `StreamingRpcClient::openStream()`
 * for a {@see \SkirClient\BidiStreamingMethod}.
 *
 * Supports pushing outbound requests via {@see write()} / {@see end()} concurrently while
 * consuming inbound responses via `foreach ($duplex as $reply)` or {@see receiveNext()}.
 *
 * @template Req
 * @template Resp
 * @implements \IteratorAggregate<int, Resp>
 */
final class BidiDuplexCall implements \IteratorAggregate
{
    private bool $cancelled = false;
    private bool $finished = false;
    /** @var ?\Iterator<int, Resp> */
    private ?\Iterator $manualIterator = null;

    /**
     * @internal
     * @param FiberQueue<Req> $outboundQueue
     * @param InterceptedClientStream<Resp> $stream
     */
    public function __construct(
        private readonly FiberQueue $outboundQueue,
        private readonly InterceptedClientStream $stream,
    ) {}

    /**
     * Sends a request message onto the outbound stream.
     *
     * @param Req $message
     */
    public function write(mixed $message): void
    {
        if ($this->cancelled) {
            throw new RpcError(RpcErrorCode::Cancelled, 'Stream was cancelled');
        }
        $this->outboundQueue->pushAwait($message);
    }

    /**
     * Half-closes the outbound request stream (`END_STREAM`).
     */
    public function end(): void
    {
        $this->outboundQueue->close();
    }

    /**
     * Receives the next single response message, or returns `null` when the response stream ends normally.
     *
     * @return ?Resp
     */
    public function receiveNext(): mixed
    {
        if ($this->manualIterator === null) {
            $msgs = $this->stream->messages;
            if ($msgs instanceof \IteratorAggregate) {
                /** @var \Iterator<int, Resp> $it */
                $it = $msgs->getIterator();
                $this->manualIterator = $it;
            } elseif ($msgs instanceof \Iterator) {
                $this->manualIterator = $msgs;
            } else {
                $this->manualIterator = (static function () use ($msgs): \Generator {
                    foreach ($msgs as $m) {
                        yield $m;
                    }
                })();
            }
            $this->manualIterator->rewind();
        } else {
            $this->manualIterator->next();
        }

        if (!$this->manualIterator->valid()) {
            $this->finished = true;
            return null;
        }
        return $this->manualIterator->current();
    }

    /**
     * Awaits and returns initial HTTP response {@see Headers}.
     */
    public function headers(): Headers
    {
        return $this->stream->headers->await();
    }

    /**
     * Awaits and returns trailing response {@see Headers}.
     */
    public function trailers(): Headers
    {
        return $this->stream->trailers->await();
    }

    /**
     * Cancels both directions of the call immediately (`RST_STREAM(CANCEL)`).
     */
    public function cancel(string $reason = 'Cancelled by client'): void
    {
        if ($this->cancelled || $this->finished) {
            return;
        }
        $this->cancelled = true;
        $err = new RpcError(RpcErrorCode::Cancelled, $reason);
        $this->outboundQueue->abort($err);
        $this->stream->cancel($reason);
    }

    /**
     * Iterates over inbound response messages. Breaking out of `foreach` early
     * automatically cancels the HTTP/2 stream (`RST_STREAM(CANCEL)`).
     *
     * @return \Generator<int, Resp>
     */
    public function getIterator(): \Generator
    {
        $completedNormally = false;
        try {
            foreach ($this->stream->messages as $msg) {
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
}
