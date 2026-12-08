<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Framework-agnostic unary request handler interface implemented by {@see Service}
 * and adapters returned by {@see Service::withMetaTransformer()}.
 *
 * @template RequestMeta
 */
interface RequestHandler
{
    /**
     * Parses the content of a user request and invokes the appropriate method.
     *
     * If the request is a `GET` request, pass in the URL-decoded query string
     * (`rawurldecode($_SERVER['QUERY_STRING'] ?? '')`) as `$requestBody`.
     *
     * @param RequestMeta $requestMeta
     */
    public function handleRequest(string $requestBody, mixed $requestMeta = null): RawResponse;
}
