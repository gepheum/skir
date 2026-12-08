<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\Method;
use SkirClient\ResponseStreamingMethod;
use SkirRpc\Internal\EventLoop;
use SkirRpc\Internal\FiberQueue;

/**
 * Adapts an imperative push-based callback (`$writer->write($msg)`) into a
 * streaming handler compatible with {@see RpcServer::addMethod()} for
 * response-streaming and bidirectional-streaming methods.
 *
 * Useful when pushing messages from callbacks instead of a `yield` generator.
 * When `$handler` returns, `$writer->close()` is called automatically; if it
 * throws an exception, the stream aborts with that error.
 *
 * Example:
 * ```php
 * $server->addMethod(
 *     $watchUsers,
 *     usingStreamWriter(function (WatchRequest $req, ServerStreamWriter $writer, ServerCallContext $ctx): void {
 *         $writer->write($event);
 *     }),
 * );
 * ```
 *
 * @template Input
 * @template Resp
 * @template AuthMeta
 * @param callable(Input, ServerStreamWriter<Resp>, ServerCallContext<AuthMeta>): void $handler
 * @param int $highWaterMark Outbound message buffer high-water mark before `$writer->write()` applies backpressure. Defaults to `16`.
 * @return \Closure(Input, ServerCallContext<AuthMeta>): iterable<int, Resp>
 */
function usingStreamWriter(callable $handler, int $highWaterMark = 16): \Closure
{
    $closure = $handler instanceof \Closure ? $handler : \Closure::fromCallable($handler);
    return static function (mixed $input, ServerCallContext $context) use ($closure, $highWaterMark): iterable {
        /** @var FiberQueue<Resp> $queue */
        $queue = new FiberQueue($highWaterMark);
        $writer = new ServerStreamWriter($queue, $context);
        EventLoop::current()->spawn(static function () use ($closure, $input, $writer, $context, $queue): void {
            try {
                $closure($input, $writer, $context);
                $queue->close();
            } catch (\Throwable $e) {
                $queue->abort($e);
            }
        });
        return $queue;
    };
}

/**
 * Returns the built-in `skir.health.Check` (`-1`) unary method descriptor.
 *
 * @return Method<string, string>
 */
function healthCheckMethod(): Method
{
    return Health::checkMethod();
}

/**
 * Returns the built-in `skir.health.Watch` (`-2`) response-streaming method descriptor.
 *
 * @return ResponseStreamingMethod<string, string>
 */
function healthWatchMethod(): ResponseStreamingMethod
{
    return Health::watchMethod();
}
