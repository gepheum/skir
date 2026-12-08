<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Information about an error thrown during the execution of a method on the
 * server side.
 *
 * @template RequestMeta
 * @template Req
 */
final readonly class MethodErrorInfo
{
    /**
     * @param \Throwable $error The exception thrown during the execution of the method.
     * @param Method<Req, mixed> $method The unary method descriptor being executed.
     * @param Req $request The deserialized request object passed to the handler.
     * @param ?RequestMeta $requestMeta Metadata passed to `handleRequest()` (or `null` if metadata transformation failed).
     */
    public function __construct(
        public \Throwable $error,
        public Method $method,
        public mixed $request,
        public mixed $requestMeta,
    ) {}
}
