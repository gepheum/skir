<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * SkirRPC server dispatcher.
 *
 * @template RequestMeta
 */
final class Service
{
    public bool $keepUnrecognizedValues = false;
    public bool $canSendUnknownErrorMessage = false;
    public string $studioAppJsUrl = 'https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js';

    /**
     * @var list<array{
     *   method: Method<mixed, mixed>,
     *   handler: \Closure(mixed, RequestMeta): mixed
     * }>
     */
    private array $methods = [];

    /**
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
     * @param RequestMeta $requestMeta
     */
    public function handleRequest(string $requestBody, mixed $requestMeta = null): RawResponse
    {
        $trimmed = \trim($requestBody);
        if ($trimmed === '' || $trimmed === 'studio') {
            return $this->serveStudio();
        }
        if ($trimmed === 'list') {
            return $this->serveList();
        }

        $methodName = '';
        $methodNum = null;
        $readable = false;
        $reqJson = null;

        if (\str_starts_with($trimmed, '{')) {
            try {
                $parsed = \json_decode($requestBody, false, 512, \JSON_BIGINT_AS_STRING | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR);
            } catch (\JsonException) {
                return RawResponse::badRequest('bad request: invalid JSON');
            }
            if (!($parsed instanceof \stdClass)) {
                return RawResponse::badRequest('bad request: expected JSON object');
            }
            if (!\property_exists($parsed, 'request')) {
                return RawResponse::badRequest("bad request: missing 'request' field in JSON object");
            }
            if (!\property_exists($parsed, 'method')) {
                return RawResponse::badRequest("bad request: missing 'method' field in JSON object");
            }
            $reqJson = $parsed->request;
            $readable = true;
            $mVal = $parsed->method;
            if (\is_string($mVal)) {
                $methodName = $mVal;
            } elseif (\is_int($mVal)) {
                $methodNum = $mVal;
                $methodName = '?' . (string) $mVal;
            } else {
                return RawResponse::badRequest("bad request: 'method' field must be a string or an integer");
            }
        } else {
            $parts = \explode(':', $requestBody, 4);
            if (\count($parts) < 4) {
                return RawResponse::badRequest('bad request: invalid request format');
            }
            [$methodName, $numStr, $fmtStr, $reqCode] = $parts;
            if ($numStr === '') {
                $methodNum = self::tryParseExactInt($methodName);
            } else {
                $methodNum = self::tryParseExactInt($numStr);
                if ($methodNum === null) {
                    return RawResponse::badRequest('bad request: method number is not an integer');
                }
            }
            $readable = $fmtStr === 'readable';
            try {
                $reqJson = \json_decode($reqCode, false, 512, \JSON_BIGINT_AS_STRING | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR);
            } catch (\JsonException) {
                return RawResponse::badRequest("bad request: can't parse request JSON");
            }
        }

        $foundEntry = null;
        if ($methodNum !== null) {
            foreach ($this->methods as $entry) {
                if ($entry['method']->number === $methodNum) {
                    $foundEntry = $entry;
                    break;
                }
            }
        } else {
            foreach ($this->methods as $entry) {
                if ($entry['method']->name === $methodName) {
                    $foundEntry = $entry;
                    break;
                }
            }
        }

        if ($foundEntry === null) {
            return RawResponse::notFound("method not found: {$methodName}");
        }

        $method = $foundEntry['method'];
        try {
            $reqObj = $method->requestSerializer->fromJson($reqJson, $this->keepUnrecognizedValues);
        } catch (\Throwable) {
            return RawResponse::badRequest("bad request: can't deserialize request");
        }

        try {
            $respObj = ($foundEntry['handler'])($reqObj, $requestMeta);
        } catch (ServiceError $e) {
            return $e->toRawResponse();
        } catch (\Throwable $e) {
            $msg = $this->canSendUnknownErrorMessage
                ? ('server error: ' . $e->getMessage())
                : 'server error';
            return RawResponse::serverError($msg, 500);
        }

        $respJson = $method->responseSerializer->toJsonCode($respObj, $readable);
        return RawResponse::okJson($respJson);
    }

    private function serveStudio(): RawResponse
    {
        $url = \htmlspecialchars($this->studioAppJsUrl, \ENT_QUOTES, 'UTF-8');
        $html = '<!DOCTYPE html><html><head><meta charset="utf-8" /><title>RPC Studio</title>'
            . '<script src="' . $url . '"></script></head>'
            . '<body style="margin: 0; padding: 0;"><skir-studio-app></skir-studio-app></body></html>';
        return RawResponse::okHtml($html);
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
        return RawResponse::okJson($json);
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
