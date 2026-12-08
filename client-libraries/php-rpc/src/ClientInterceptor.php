<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * Unified client interceptor interface supporting all 4 RPC cardinalities.
 *
 * Closures with signature
 * `fn (ClientInterceptCall $call, iterable $requests, \Closure $next): InterceptedClientStream`
 * may also be passed directly to {@see StreamingRpcClient::use()}.
 */
interface ClientInterceptor
{
    /**
     * @param iterable<int, mixed> $requests
     * @param \Closure(ClientInterceptCall, iterable<int, mixed>): InterceptedClientStream<mixed> $next
     * @return InterceptedClientStream<mixed>
     */
    public function intercept(ClientInterceptCall $call, iterable $requests, \Closure $next): InterceptedClientStream;
}
