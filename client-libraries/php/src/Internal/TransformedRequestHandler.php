<?php

declare(strict_types=1);

namespace SkirClient\Internal;

use SkirClient\RawResponse;
use SkirClient\RequestHandler;
use SkirClient\Service;

/**
 * @internal
 * @template OriginalRequestMeta
 * @template RequestMeta
 * @implements RequestHandler<OriginalRequestMeta>
 */
final readonly class TransformedRequestHandler implements RequestHandler
{
    /**
     * @param Service<RequestMeta> $service
     * @param \Closure(OriginalRequestMeta): RequestMeta $transformFn
     */
    public function __construct(
        private Service $service,
        private \Closure $transformFn,
    ) {}

    public function handleRequest(string $requestBody, mixed $requestMeta = null): RawResponse
    {
        return $this->service->handleTransformedRequest($requestBody, $requestMeta, $this->transformFn);
    }
}
