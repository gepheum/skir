<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Exception that can be thrown inside a SkirRPC method handler to return a specific HTTP error status code.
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
        return RawResponse::serverError($this->getMessage(), $this->statusCode);
    }
}
