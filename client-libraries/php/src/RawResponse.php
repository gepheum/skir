<?php

declare(strict_types=1);

namespace SkirClient;

final readonly class RawResponse
{
    public function __construct(
        public string $data,
        public int $statusCode,
        public string $contentType,
    ) {}
}
