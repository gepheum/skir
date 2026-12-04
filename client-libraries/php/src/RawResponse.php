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

    public static function okJson(string $data): self
    {
        return new self($data, 200, 'application/json');
    }

    public static function okHtml(string $data): self
    {
        return new self($data, 200, 'text/html; charset=utf-8');
    }

    public static function badRequest(string $data): self
    {
        return new self($data, 400, 'text/plain; charset=utf-8');
    }

    public static function notFound(string $data): self
    {
        return new self($data, 404, 'text/plain; charset=utf-8');
    }

    public static function serverError(string $data, int $statusCode = 500): self
    {
        return new self($data, $statusCode, 'text/plain; charset=utf-8');
    }
}
