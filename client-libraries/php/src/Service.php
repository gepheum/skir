<?php

declare(strict_types=1);

namespace SkirClient;

use SkirClient\Internal\DepthUtils;
use SkirClient\Internal\JsonFormatter;
use SkirClient\Internal\TransformedRequestHandler;

/**
 * Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an
 * existing HTTP/1.1 server, router, or serverless handler (Laravel, Symfony,
 * Slim, PSR-15 middleware, FPM/CGI scripts, etc.).
 * For a standalone HTTP/2 + streaming server, see `RpcServer` in `gepheum/skir-rpc`.
 *
 * Usage: call {@see addMethod()} to register methods, then mount the service on
 * your HTTP framework by calling {@see handleRequest()} with the raw request
 * body (or URL-decoded query string for `GET` requests) and returning the
 * {@see RawResponse} status code, content-type, and body.
 *
 * ## Handling Request Metadata
 *
 * The `RequestMeta` template parameter specifies what metadata (authentication,
 * headers, framework request object, etc.) your method implementations receive.
 * There are two approaches:
 *
 * ### Approach 1: Use the framework's request type directly
 *
 * Set `RequestMeta` to your framework's request type (e.g., PSR-7 `ServerRequestInterface`
 * or Symfony/Laravel `Request`). All method implementations receive the full framework
 * request object:
 *
 * ```php
 * /** @var Service<ServerRequestInterface> $service *\/
 * $service = new Service();
 * $service->addMethod($myMethod, function (MyRequest $req, ServerRequestInterface $httpReq): MyResponse {
 *     $isAdmin = $httpReq->getAttribute('role') === 'admin';
 *     // ...
 * });
 * $raw = $service->handleRequest($body, $psrRequest);
 * ```
 *
 * ### Approach 2: Use a simplified custom type
 *
 * Set `RequestMeta` to a minimal value object or array containing only what your
 * service needs. Use {@see withMetaTransformer()} to extract this data from the
 * framework request when mounting the service:
 *
 * ```php
 * /** @var Service<AuthContext> $service *\/
 * $service = new Service();
 * $service->addMethod($myMethod, function (MyRequest $req, AuthContext $auth): MyResponse {
 *     // Implementation is framework-agnostic and easy to unit test
 *     if (!$auth->isAdmin) {
 *         throw new RpcError(RpcErrorCode::PermissionDenied, 'Forbidden');
 *     }
 *     // ...
 * });
 *
 * $handler = $service->withMetaTransformer(
 *     fn (ServerRequestInterface $req): AuthContext => new AuthContext(
 *         isAdmin: $req->getAttribute('role') === 'admin',
 *     ),
 * );
 * $raw = $handler->handleRequest($body, $psrRequest);
 * ```
 *
 * This approach decouples your service from the HTTP framework, making it easier
 * to test and clearer about what request data it actually uses.
 *
 * ## Embedded `Service` (`gepheum/skir-client`) vs Standalone `RpcServer` (`gepheum/skir-rpc`)
 *
 * Both `Service` and `RpcServer` (from the `gepheum/skir-rpc` package) register the same
 * generated {@see Method} descriptors, route by stable method numbers, and expose
 * built-in `?list` reflection and the interactive `?studio` Skir Studio web UI.
 * `RpcServer` is an unconditional wire superset of `Service`: existing
 * {@see SimpleRpcClient} / {@see ServiceClient} callers (`GET` and `POST`) continue to
 * work unchanged against an `RpcServer`, and {@see ServiceError} thrown inside
 * `RpcServer` handlers is automatically translated.
 *
 * When to use which:
 * - **Use `Service` (`gepheum/skir-client`)** when you want a framework-agnostic
 *   dispatcher (`handleRequest($reqBody, $reqMeta) -> RawResponse`) that embeds
 *   into an existing PHP HTTP app, router, or serverless/FPM handler (Laravel,
 *   Symfony, Slim, PSR-7/PSR-15, WordPress, AWS Lambda / Bref) and you only need
 *   unary JSON RPCs with zero networking dependencies.
 * - **Use `RpcServer` (`gepheum/skir-rpc`)** when you want an opinionated, standalone
 *   HTTP/2 + HTTP/1.1 server (`$server->listen($port)`) offering gRPC feature parity:
 *   unary, response-streaming, request-streaming, and bidirectional-streaming RPCs
 *   (for `StreamingRpcClient` and browser `WebStreamingRpcClient`), length-prefixed
 *   framing, message compression (`gzip`/`deflate`), deadlines & cooperative
 *   cancellation, interceptors, initial/trailing headers, structured {@see RpcError}
 *   details, TLS/mTLS, built-in health checking (`Check`/`Watch`/`/healthz`), and
 *   graceful `GOAWAY` connection draining.
 *
 * @template RequestMeta = mixed
 * @implements RequestHandler<RequestMeta>
 */
final class Service implements RequestHandler
{
    /**
     * Whether to keep unrecognized values when deserializing requests.
     *
     * **WARNING:** Only enable this for data from trusted sources. Malicious
     * actors could inject fields with IDs not yet defined in your schema. If you
     * preserve this data and later define those IDs in a future schema version,
     * the injected data could be deserialized as valid fields, leading to
     * security vulnerabilities or data corruption.
     *
     * Defaults to `false`.
     */
    public bool $keepUnrecognizedValues = false;

    /**
     * Maximum allowed container nesting depth when deserializing incoming
     * request payloads.
     *
     * Setting a non-negative limit protects the server from denial-of-service
     * attacks (such as stack overflow or excessive recursion) caused by
     * maliciously crafted, deeply nested JSON payloads. Requests exceeding this
     * limit are rejected with HTTP 400 before recursive parsing occurs.
     *
     * Negative values disable the check. Defaults to `128`.
     */
    public int $maxNestingDepth = 128;

    /**
     * Whether the message of an unknown error (i.e. not an {@see RpcError} or
     * {@see ServiceError}) can be sent to the client in the response body, which
     * can help with debugging.
     *
     * By default, unknown errors are masked and the client receives a generic
     * `'server error'` message with status 500 to prevent leaking sensitive
     * internal details. Pass `true` or a predicate `fn (MethodErrorInfo $info): bool`
     * to control exposure per error.
     *
     * Defaults to `false`.
     *
     * @var bool|\Closure(MethodErrorInfo<RequestMeta, mixed>): bool
     */
    public bool|\Closure $canSendUnknownErrorMessage = false;

    /**
     * Optional callback invoked whenever an exception is thrown during method execution.
     *
     * @var ?\Closure(MethodErrorInfo<RequestMeta, mixed>): void
     */
    public ?\Closure $errorLogger = null;

    /**
     * URL to the JavaScript bundle for the Skir Studio web UI served at `?studio`.
     *
     * Only used when {@see $exposeSchema} is `true` (the default).
     */
    public string $studioAppJsUrl = 'https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js';

    /**
     * Whether to expose the service's method signatures and schema via the
     * `?list` endpoint and the `?studio` (or empty query) Skir Studio web UI.
     *
     * Set to `false` in production if you do not want clients to inspect your
     * service's schema or access Skir Studio. When `false`, requests to `?list`,
     * `?studio`, or an empty query return HTTP 404.
     *
     * Defaults to `true`.
     */
    public bool $exposeSchema = true;

    /**
     * @var list<array{
     *   method: Method<mixed, mixed>,
     *   handler: \Closure(mixed, RequestMeta): mixed
     * }>
     */
    private array $methods = [];

    /**
     * @param bool $keepUnrecognizedValues **WARNING:** Only enable this for data from trusted sources. Malicious actors could inject fields with IDs not yet defined in your schema. Defaults to `false`.
     * @param int $maxNestingDepth Maximum allowed container nesting depth when deserializing incoming request payloads. Negative values disable the check. Defaults to `128`.
     * @param bool|\Closure(MethodErrorInfo<RequestMeta, mixed>): bool $canSendUnknownErrorMessage Whether unexpected error messages may be sent to clients. Defaults to `false`.
     * @param ?\Closure(MethodErrorInfo<RequestMeta, mixed>): void $errorLogger Callback invoked when an error is thrown during method execution.
     * @param string $studioAppJsUrl URL to the Skir Studio JavaScript bundle. Only used when `$exposeSchema` is `true` (the default).
     * @param bool $exposeSchema Whether to expose the service's method signatures and schema via `?list` and `?studio` (or empty query). When `false`, those requests return HTTP 404. Defaults to `true`.
     */
    public function __construct(
        bool $keepUnrecognizedValues = false,
        bool|\Closure $canSendUnknownErrorMessage = false,
        ?\Closure $errorLogger = null,
        string $studioAppJsUrl = 'https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js',
        int $maxNestingDepth = 128,
        bool $exposeSchema = true,
    ) {
        $this->keepUnrecognizedValues = $keepUnrecognizedValues;
        $this->maxNestingDepth = $maxNestingDepth;
        $this->canSendUnknownErrorMessage = $canSendUnknownErrorMessage;
        $this->errorLogger = $errorLogger;
        $this->studioAppJsUrl = $studioAppJsUrl;
        $this->exposeSchema = $exposeSchema;
    }

    /**
     * Registers a unary RPC method implementation.
     *
     * @template Req
     * @template Resp
     * @param Method<Req, Resp> $method
     * @param (callable(Req): Resp)|(callable(Req, RequestMeta): Resp) $handler
     * @return $this
     */
    public function addMethod(Method $method, callable $handler): self
    {
        foreach ($this->methods as $entry) {
            if ($entry['method']->number === $method->number) {
                throw new \InvalidArgumentException("Method with number {$method->number} already registered");
            }
        }
        $closure = $handler instanceof \Closure ? $handler : \Closure::fromCallable($handler);
        $ref = new \ReflectionFunction($closure);
        $arity = $ref->getNumberOfParameters();
        $wrapped = static function (mixed $req, mixed $meta) use ($closure, $arity): mixed {
            if ($arity <= 1) {
                return $closure($req);
            }
            return $closure($req, $meta);
        };
        /** @var Method<mixed, mixed> $erasedMethod */
        $erasedMethod = $method;
        $this->methods[] = [
            'method' => $erasedMethod,
            'handler' => $wrapped,
        ];
        return $this;
    }

    /**
     * Parses the content of a user request and invokes the appropriate registered method.
     *
     * @param RequestMeta $requestMeta
     */
    public function handleRequest(string $requestBody, mixed $requestMeta = null): RawResponse
    {
        return $this->doHandleRequest($requestBody, $requestMeta, static fn(mixed $m): mixed => $m);
    }

    /**
     * Creates a {@see RequestHandler} that extracts simplified request metadata from
     * framework-specific request objects before passing it to this service.
     *
     * @template OriginalRequestMeta
     * @param \Closure(OriginalRequestMeta): RequestMeta $transformFn
     * @return RequestHandler<OriginalRequestMeta>
     */
    public function withMetaTransformer(\Closure $transformFn): RequestHandler
    {
        return new TransformedRequestHandler($this, $transformFn);
    }

    /**
     * @internal
     * @template OriginalRequestMeta
     * @param OriginalRequestMeta $originalMeta
     * @param \Closure(OriginalRequestMeta): RequestMeta $transformFn
     */
    public function handleTransformedRequest(string $requestBody, mixed $originalMeta, \Closure $transformFn): RawResponse
    {
        return $this->doHandleRequest($requestBody, $originalMeta, $transformFn);
    }

    /**
     * @template OriginalRequestMeta
     * @param OriginalRequestMeta $originalReqMeta
     * @param \Closure(OriginalRequestMeta): RequestMeta $transformMeta
     */
    private function doHandleRequest(string $requestBody, mixed $originalReqMeta, \Closure $transformMeta): RawResponse
    {
        $trimmed = \trim($requestBody);
        if ($trimmed === '' || $trimmed === 'studio') {
            if (!$this->exposeSchema) {
                return self::notFound('not found');
            }
            return $this->serveStudio();
        }
        if ($trimmed === 'list') {
            if (!$this->exposeSchema) {
                return self::notFound('not found');
            }
            return $this->serveList();
        }

        $methodName = '';
        $methodNum = null;
        $readable = false;
        $reqJson = null;
        $reqCode = null;
        $isJsonCode = false;

        if (\str_starts_with($trimmed, '{')) {
            if ($this->maxNestingDepth >= 0) {
                try {
                    DepthUtils::expectJsonDepthWithinLimit($requestBody, $this->maxNestingDepth + 1);
                } catch (\Throwable $e) {
                    return self::badRequest("bad request: {$e->getMessage()}");
                }
            }
            try {
                $parsed = \json_decode($requestBody, false, 512, \JSON_BIGINT_AS_STRING | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR);
            } catch (\JsonException) {
                return self::badRequest('bad request: invalid JSON');
            }
            if (!($parsed instanceof \stdClass)) {
                return self::badRequest('bad request: expected JSON object');
            }
            if (!\property_exists($parsed, 'method')) {
                return self::badRequest("bad request: missing 'method' field in JSON");
            }
            if (!\property_exists($parsed, 'request')) {
                return self::badRequest("bad request: missing 'request' field in JSON");
            }
            $reqJson = $parsed->request;
            $readable = true;
            $mVal = $parsed->method;
            if (\is_string($mVal)) {
                $methodName = $mVal;
            } elseif (\is_int($mVal)) {
                $methodNum = $mVal;
                $methodName = '?';
            } else {
                return self::badRequest("bad request: 'method' field must be a string or an integer");
            }
        } else {
            $parts = \explode(':', $requestBody, 4);
            if (\count($parts) < 4) {
                return self::badRequest('bad request: invalid request format');
            }
            [$methodName, $numStr, $fmtStr, $reqCode] = $parts;
            if ($numStr !== '') {
                $methodNum = self::tryParseExactInt($numStr);
                if ($methodNum === null) {
                    return self::badRequest("bad request: can't parse method number");
                }
            }
            $readable = $fmtStr === 'readable';
            $isJsonCode = true;
        }

        $foundEntry = null;
        if ($methodNum === null) {
            $matches = [];
            foreach ($this->methods as $entry) {
                if ($entry['method']->name === $methodName) {
                    $matches[] = $entry;
                }
            }
            if ($matches === []) {
                // Fallback: allow numeric methodName when number slot was omitted
                $parsedNameNum = self::tryParseExactInt($methodName);
                if ($parsedNameNum !== null) {
                    foreach ($this->methods as $entry) {
                        if ($entry['method']->number === $parsedNameNum) {
                            $foundEntry = $entry;
                            break;
                        }
                    }
                }
                if ($foundEntry === null) {
                    return self::badRequest("bad request: method not found: {$methodName}");
                }
            } elseif (\count($matches) > 1) {
                return self::badRequest("bad request: method name '{$methodName}' is ambiguous; use method number instead");
            } else {
                $foundEntry = $matches[0];
            }
        } else {
            foreach ($this->methods as $entry) {
                if ($entry['method']->number === $methodNum) {
                    $foundEntry = $entry;
                    break;
                }
            }
            if ($foundEntry === null) {
                return self::badRequest("bad request: method not found: {$methodName}; number: {$methodNum}");
            }
        }

        $method = $foundEntry['method'];
        try {
            if ($isJsonCode) {
                $reqObj = $method->requestSerializer->fromJsonCode($reqCode, $this->keepUnrecognizedValues, $this->maxNestingDepth);
            } else {
                $reqObj = $method->requestSerializer->fromJson($reqJson, $this->keepUnrecognizedValues);
            }
        } catch (\Throwable $e) {
            return self::badRequest("bad request: can't parse JSON: {$e->getMessage()}");
        }

        $hasTransformedMeta = false;
        $transformedMeta = null;
        try {
            $transformedMeta = $transformMeta($originalReqMeta);
            $hasTransformedMeta = true;
            $respObj = ($foundEntry['handler'])($reqObj, $transformedMeta);
        } catch (\Throwable $e) {
            /** @var MethodErrorInfo<RequestMeta, mixed> $errorInfo */
            $errorInfo = new MethodErrorInfo(
                error: $e,
                method: $method,
                request: $reqObj,
                requestMeta: $hasTransformedMeta ? $transformedMeta : null,
            );
            if ($this->errorLogger !== null) {
                ($this->errorLogger)($errorInfo);
            }
            if ($e instanceof ServiceError) {
                return $e->toRawResponse();
            }
            if ($e instanceof RpcError) {
                return self::serverError($e->getMessage(), $e->errorCode->httpStatus());
            }
            $canSend = \is_bool($this->canSendUnknownErrorMessage)
                ? $this->canSendUnknownErrorMessage
                : ($this->canSendUnknownErrorMessage)($errorInfo);
            $msg = $canSend
                ? ('server error: ' . $e->getMessage())
                : 'server error';
            return self::serverError($msg, 500);
        }

        try {
            $respJson = $method->responseSerializer->toJsonCode($respObj, $readable);
        } catch (\Throwable $e) {
            return self::serverError("server error: can't serialize response to JSON: {$e->getMessage()}", 500);
        }

        return self::okJson($respJson);
    }

    private function serveStudio(): RawResponse
    {
        $url = \htmlspecialchars($this->studioAppJsUrl, \ENT_QUOTES, 'UTF-8');
        $html = "<!DOCTYPE html>\n\n<html>\n  <head>\n    <meta charset=\"utf-8\" />\n"
            . "    <title>RPC Studio</title>\n"
            . "    <link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>\">\n"
            . "    <script src=\"{$url}\"></script>\n"
            . "  </head>\n  <body style=\"margin: 0; padding: 0;\">\n"
            . "    <skir-studio-app></skir-studio-app>\n  </body>\n</html>\n";
        return self::okHtml($html);
    }

    private function serveList(): RawResponse
    {
        $methodList = [];
        foreach ($this->methods as $entry) {
            $m = $entry['method'];
            $item = [
                'method' => $m->name,
                'number' => $m->number,
                'request' => $m->requestSerializer->typeDescriptor()->asJson(),
                'response' => $m->responseSerializer->typeDescriptor()->asJson(),
            ];
            if ($m->doc !== '') {
                $item['doc'] = $m->doc;
            }
            $methodList[] = $item;
        }
        $json = JsonFormatter::format(['methods' => $methodList], pretty: true);
        return self::okJson($json);
    }

    private static function okJson(string $data): RawResponse
    {
        return new RawResponse($data, 200, 'application/json');
    }

    private static function okHtml(string $data): RawResponse
    {
        return new RawResponse($data, 200, 'text/html; charset=utf-8');
    }

    private static function badRequest(string $data): RawResponse
    {
        return new RawResponse($data, 400, 'text/plain; charset=utf-8');
    }

    private static function notFound(string $data): RawResponse
    {
        return new RawResponse($data, 404, 'text/plain; charset=utf-8');
    }

    private static function serverError(string $data, int $statusCode = 500): RawResponse
    {
        return new RawResponse($data, $statusCode, 'text/plain; charset=utf-8');
    }

    private static function tryParseExactInt(string $s): ?int
    {
        if (\preg_match('/^-?\d+$/', $s) !== 1) {
            return null;
        }
        $val = \filter_var($s, \FILTER_VALIDATE_INT);
        return $val === false ? null : $val;
    }
}
