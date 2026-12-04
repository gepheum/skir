<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * HTTP client for invoking remote SkirRPC methods.
 */
final readonly class ServiceClient
{
    private string $serviceUrl;

    public function __construct(string $serviceUrl)
    {
        $parsed = \parse_url($serviceUrl);
        if ($parsed === false || !isset($parsed['scheme'], $parsed['host'])) {
            throw new \InvalidArgumentException("Invalid service URL: {$serviceUrl}");
        }
        if (isset($parsed['query']) && $parsed['query'] !== '') {
            throw new \InvalidArgumentException('Service URL must not contain a query string');
        }
        $this->serviceUrl = $serviceUrl;
    }

    /**
     * @template Req
     * @template Resp
     * @param Method<Req, Resp> $method
     * @param Req $request
     * @param array<string, string> $headers
     * @return Resp
     */
    public function invokeRemote(
        Method $method,
        mixed $request,
        array $headers = [],
        ?float $timeoutSecs = null,
    ): mixed {
        $reqJson = $method->requestSerializer->toJsonCode($request, readable: false);
        $body = "{$method->name}:{$method->number}::{$reqJson}";

        $headerLines = ['Content-Type: text/plain; charset=utf-8'];
        foreach ($headers as $k => $v) {
            $headerLines[] = "{$k}: {$v}";
        }

        $httpOpts = [
            'method' => 'POST',
            'header' => \implode("\r\n", $headerLines),
            'content' => $body,
            'ignore_errors' => true,
        ];
        if ($timeoutSecs !== null) {
            $httpOpts['timeout'] = $timeoutSecs;
        }

        $ctx = \stream_context_create(['http' => $httpOpts]);
        $stream = @\fopen($this->serviceUrl, 'rb', false, $ctx);
        if ($stream === false) {
            $err = \error_get_last();
            $msg = $err !== null ? $err['message'] : 'Network error';
            throw new \RuntimeException("RPC request failed: {$msg}");
        }
        $meta = \stream_get_meta_data($stream);
        $respBody = \stream_get_contents($stream);
        \fclose($stream);
        if ($respBody === false) {
            throw new \RuntimeException('RPC request failed: could not read response stream');
        }

        $statusCode = 200;
        $wrapperData = $meta['wrapper_data'] ?? null;
        if (\is_array($wrapperData)) {
            foreach ($wrapperData as $hdr) {
                if (\is_string($hdr) && \preg_match('#^HTTP/\S+\s+(\d{3})#', $hdr, $m) === 1) {
                    $statusCode = (int) $m[1];
                }
            }
        }

        if ($statusCode >= 200 && $statusCode < 300) {
            return $method->responseSerializer->fromJsonCode($respBody, keepUnrecognizedValues: true);
        }

        throw new \RuntimeException("HTTP status {$statusCode}: {$respBody}");
    }
}
