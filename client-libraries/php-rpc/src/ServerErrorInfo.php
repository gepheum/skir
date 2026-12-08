<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\AnyMethod;

/**
 * Diagnostic information passed to `RpcServer::$errorLogger` and `RpcServer::$canSendUnknownErrorMessage`.
 *
 * @template AuthMeta = mixed
 */
final readonly class ServerErrorInfo
{
    /**
     * @param AnyMethod<mixed, mixed> $method
     * @param ServerCallContext<AuthMeta> $context
     */
    public function __construct(
        public \Throwable $error,
        public AnyMethod $method,
        public ServerCallContext $context,
    ) {}
}
