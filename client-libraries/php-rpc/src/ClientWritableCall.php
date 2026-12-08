<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Headers;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\Internal\Deferred;
use SkirRpc\Internal\FiberQueue;

/**
 * Push-based writable call handle returned by `StreamingRpcClient::openStream()` for
 * a {@see \SkirClient\RequestStreamingMethod}.
 *
 * @template Req
 * @template Resp
 */
final class ClientWritableCall
{
    private bool $cancelled = false;

    /**
     * @internal
     * @param FiberQueue<Req> $outboundQueue
     * @param Deferred<Resp> $responseDeferred
     * @param InterceptedClientStream<Resp> $stream
     */
    public function __construct(
        private readonly FiberQueue $outboundQueue,
        private readonly Deferred $responseDeferred,
        private readonly InterceptedClientStream $stream,
    ) {}

    /**
     * Sends a request message onto the stream, applying backpressure when the outbound buffer is full.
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
     * Half-closes the client request stream (`END_STREAM`), signaling no further requests will be sent.
     */
    public function end(): void
    {
        $this->outboundQueue->close();
    }

    /**
     * Awaits and returns the server's unary response object.
     *
     * @return Resp
     */
    public function response(): mixed
    {
        return $this->responseDeferred->await();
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
     * Cancels the call immediately (`RST_STREAM(CANCEL)`).
     */
    public function cancel(string $reason = 'Cancelled by client'): void
    {
        if ($this->cancelled) {
            return;
        }
        $this->cancelled = true;
        $err = new RpcError(RpcErrorCode::Cancelled, $reason);
        $this->outboundQueue->abort($err);
        $this->stream->cancel($reason);
        $this->responseDeferred->reject($err);
    }
}
