<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * Unified server interceptor interface supporting all 4 RPC cardinalities
 * (unary, response-streaming, request-streaming, and bidirectional-streaming).
 *
 * Closures with signature `fn (ServerInterceptorCall $call, \Closure $next): iterable`
 * may also be passed directly to {@see RpcServer::use()}.
 *
 * @template AuthMeta = mixed
 */
interface ServerInterceptor
{
    /**
     * @param ServerInterceptorCall<AuthMeta> $call
     * @param \Closure(iterable<int, mixed>): iterable<int, mixed> $next
     * @return iterable<int, mixed>
     */
    public function intercept(ServerInterceptorCall $call, \Closure $next): iterable;
}
