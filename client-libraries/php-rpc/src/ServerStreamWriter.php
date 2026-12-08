<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\Internal\FiberQueue;

/**
 * Push-based response stream writer passed to {@see usingStreamWriter()} handlers.
 *
 * @template Resp
 */
final readonly class ServerStreamWriter
{
    /**
     * @internal
     * @param FiberQueue<Resp> $queue
     * @param ServerCallContext<mixed> $context
     */
    public function __construct(
        private FiberQueue $queue,
        private ServerCallContext $context,
    ) {}

    /**
     * Pushes a response message onto the outbound stream, suspending the current
     * `\Fiber` when the outbound buffer hits its high-water mark.
     *
     * @param Resp $message
     */
    public function write(mixed $message): void
    {
        $this->queue->pushAwait(
            $message,
            function (): ?\Throwable {
                if (!$this->context->isCancelled()) {
                    return null;
                }
                return $this->context->cancelReason()
                    ?? new RpcError(RpcErrorCode::Cancelled, 'Stream cancelled by client');
            },
        );
    }

    /**
     * Explicitly closes the outbound response stream.
     */
    public function close(): void
    {
        $this->queue->close();
    }
}
