<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * Call descriptor passed to a {@see ServerInterceptor}.
 *
 * @template AuthMeta = mixed
 */
final readonly class ServerInterceptorCall
{
    /**
     * @param ServerCallContext<AuthMeta> $context
     * @param iterable<int, mixed> $requests
     */
    public function __construct(
        public ServerCallContext $context,
        public iterable $requests,
    ) {}
}
