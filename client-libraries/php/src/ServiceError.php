<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * If this exception is thrown from a method implementation, the specified status
 * code and message will be returned in the HTTP response.
 *
 * If any other type of exception is thrown (except {@see RpcError}), the
 * response status code will be 500 (Internal Server Error).
 *
 * @deprecated Throw {@see RpcError} instead.
 */
final class ServiceError extends \RuntimeException
{
    public readonly int $statusCode;

    public function __construct(int $statusCode, string $message = '')
    {
        parent::__construct($message, $statusCode);
        $this->statusCode = $statusCode;
    }

    public function toRawResponse(): RawResponse
    {
        return new RawResponse($this->getMessage(), $this->statusCode, 'text/plain; charset=utf-8');
    }
}
