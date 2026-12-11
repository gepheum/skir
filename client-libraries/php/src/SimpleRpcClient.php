<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Simple zero-dependency HTTP/1.1 SkirRPC client built on PHP's standard HTTP stream wrapper.
 *
 * Compatible with both HTTP/1.1 ({@see Service}) and HTTP/2 (`RpcServer` in `gepheum/skir-rpc`)
 * SkirRPC services. For streaming RPCs, HTTP/2 multiplexing, message compression,
 * interceptors, trailing headers, and typed {@see RpcError} details, use
 * `StreamingRpcClient` in the `gepheum/skir-rpc` package.
 */
final readonly class SimpleRpcClient
{
    private string $serviceUrl;

    /**
     * @param string $serviceUrl Target HTTP/HTTPS endpoint URL (must not contain a query string or fragment).
     * @param Headers|HeadersBuilder|array<int|string, mixed>|(\Closure(Method<mixed, mixed>): (Headers|HeadersBuilder|array<int|string, mixed>|null))|null $headers Default HTTP headers (or per-call provider closure) sent on every outgoing RPC.
     * @param ?float $defaultTimeoutSecs Default per-call timeout in seconds if not overridden per call.
     * @param bool $keepUnrecognizedValues Whether to keep unrecognized values when deserializing responses. Defaults to `true`.
     */
    public function __construct(
        string $serviceUrl,
        private Headers|HeadersBuilder|array|\Closure|null $headers = null,
        private ?float $defaultTimeoutSecs = null,
        private bool $keepUnrecognizedValues = true,
    ) {
        $parsed = \parse_url($serviceUrl);
        if (
            $parsed === false
            || !isset($parsed['scheme'], $parsed['host'])
            || !\in_array(\strtolower($parsed['scheme']), ['http', 'https'], true)
        ) {
            throw new \InvalidArgumentException("Invalid service URL: {$serviceUrl}");
        }
        if (isset($parsed['query']) && $parsed['query'] !== '') {
            throw new \InvalidArgumentException('Service URL must not contain a query string');
        }
        if (isset($parsed['fragment']) && $parsed['fragment'] !== '') {
            throw new \InvalidArgumentException('Service URL must not contain a URL fragment');
        }
        $this->serviceUrl = $serviceUrl;
    }

    /**
     * Invokes `$method` on the remote server over HTTP/1.1 `POST`.
     *
     * @template Req
     * @template Resp
     * @param Method<Req, Resp> $method
     * @param Req $request
     * @param Headers|HeadersBuilder|array<int|string, mixed>|null $headers Additional per-call HTTP headers overriding matching client default header keys.
     * @param ?float $timeoutSecs Relative timeout in seconds for this call.
     * @param \DateTimeInterface|Timestamp|float|null $deadline Absolute deadline (`DateTimeInterface`, Skir `Timestamp`, or Unix epoch seconds as `float`).
     * @param ?\Closure(Headers): void $onHeaders Callback invoked once HTTP response headers arrive.
     * @return Resp
     * @throws RpcError
     */
    public function invokeRemote(
        Method $method,
        mixed $request,
        Headers|HeadersBuilder|array|null $headers = null,
        ?float $timeoutSecs = null,
        \DateTimeInterface|Timestamp|float|null $deadline = null,
        ?\Closure $onHeaders = null,
    ): mixed {
        $reqJson = $method->requestSerializer->toJsonCode($request, readable: false);
        $requestBody = "{$method->name}:{$method->number}::{$reqJson}";

        /** @var Method<mixed, mixed> $erasedMethod */
        $erasedMethod = $method;
        $defaultInit = $this->headers instanceof \Closure
            ? ($this->headers)($erasedMethod)
            : $this->headers;
        $mergedHeaders = Headers::from($defaultInit)->overriddenWith($headers);

        $deadlineEpochSecs = self::resolveDeadlineSecs($deadline, $timeoutSecs, $this->defaultTimeoutSecs);
        $effectiveTimeoutSecs = null;
        if ($deadlineEpochSecs !== null) {
            $remainingSecs = $deadlineEpochSecs - \microtime(true);
            if ($remainingSecs <= 0.0) {
                throw new RpcError(
                    RpcErrorCode::DeadlineExceeded,
                    "Deadline exceeded before calling {$method->name}",
                );
            }
            $effectiveTimeoutSecs = $remainingSecs;
            if (!$mergedHeaders->has('skir-timeout')) {
                $mergedHeaders = $mergedHeaders->withSet('skir-timeout', self::formatTimeoutHeader($remainingSecs));
            }
        }

        $headerLines = [];
        if (!$mergedHeaders->has('content-type')) {
            $headerLines[] = 'Content-Type: text/plain; charset=utf-8';
        }
        if (!$mergedHeaders->has('connection')) {
            $headerLines[] = 'Connection: close';
        }
        foreach ($mergedHeaders->entries() as [$k, $v]) {
            $headerLines[] = "{$k}: {$v}";
        }

        $url = $this->serviceUrl;
        $httpOpts = [
            'method' => 'POST',
            'protocol_version' => 1.1,
            'header' => \implode("\r\n", $headerLines),
            'content' => $requestBody,
            'ignore_errors' => true,
        ];
        if ($effectiveTimeoutSecs !== null) {
            $httpOpts['timeout'] = $effectiveTimeoutSecs;
        }

        $ctx = \stream_context_create(['http' => $httpOpts]);
        \error_clear_last();
        $stream = @\fopen($url, 'rb', false, $ctx);
        if ($stream === false) {
            $err = \error_get_last();
            $msg = $err !== null ? $err['message'] : 'Network error';
            if (
                ($deadlineEpochSecs !== null && \microtime(true) >= $deadlineEpochSecs)
                || \stripos($msg, 'timed out') !== false
                || \stripos($msg, 'timeout') !== false
            ) {
                throw new RpcError(
                    RpcErrorCode::DeadlineExceeded,
                    "Deadline exceeded calling {$method->name}",
                );
            }
            throw new RpcError(
                RpcErrorCode::Unavailable,
                "Network error calling {$method->name}: {$msg}",
            );
        }

        if ($effectiveTimeoutSecs !== null) {
            $wholeSecs = (int) \floor($effectiveTimeoutSecs);
            $microSecs = (int) \round(($effectiveTimeoutSecs - $wholeSecs) * 1_000_000);
            @\stream_set_timeout($stream, $wholeSecs, $microSecs);
        }

        $respBody = \stream_get_contents($stream);
        $meta = \stream_get_meta_data($stream);
        \fclose($stream);

        if ($meta['timed_out']) {
            throw new RpcError(
                RpcErrorCode::DeadlineExceeded,
                "Deadline exceeded calling {$method->name}",
            );
        }
        if ($respBody === false) {
            throw new RpcError(
                RpcErrorCode::Unavailable,
                "Network error calling {$method->name}: could not read response stream",
            );
        }

        $statusCode = 200;
        $responseHeadersBuilder = Headers::builder();
        $wrapperData = $meta['wrapper_data'] ?? null;
        if (\is_array($wrapperData)) {
            foreach ($wrapperData as $line) {
                if (!\is_string($line)) {
                    continue;
                }
                if (\preg_match('#^HTTP/\S+\s+(\d{3})#', $line, $m) === 1) {
                    $statusCode = (int) $m[1];
                    $responseHeadersBuilder->clear();
                    continue;
                }
                $colonPos = \strpos($line, ':');
                if ($colonPos !== false) {
                    $hName = \trim(\substr($line, 0, $colonPos));
                    $hVal = \trim(\substr($line, $colonPos + 1));
                    if ($hName !== '') {
                        $responseHeadersBuilder->append($hName, $hVal);
                    }
                }
            }
        }
        $responseHeaders = $responseHeadersBuilder->build();

        if ($onHeaders !== null) {
            $onHeaders($responseHeaders);
        }

        if ($statusCode >= 200 && $statusCode < 300) {
            return $method->responseSerializer->fromJsonCode(
                $respBody,
                keepUnrecognizedValues: $this->keepUnrecognizedValues,
            );
        }

        $contentType = $responseHeaders->get('content-type') ?? '';
        $detailText = '';
        if ($contentType === '' || \stripos($contentType, 'text/plain') !== false) {
            $detailText = $respBody;
        }
        $errMessage = $detailText !== '' ? $detailText : "HTTP status {$statusCode}";
        $rawDetail = $responseHeaders->get('skir-detail');
        $detail = $rawDetail !== null && $rawDetail !== '' ? \rawurldecode($rawDetail) : '';
        throw new RpcError(
            RpcErrorCode::fromHttpStatus($statusCode),
            $errMessage,
            headers: $responseHeaders,
            detail: $detail,
        );
    }

    /**
     * No-op close method for lifecycle symmetry with `StreamingRpcClient`.
     */
    public function close(): void {}

    private static function resolveDeadlineSecs(
        \DateTimeInterface|Timestamp|float|null $deadline,
        ?float $timeoutSecs,
        ?float $defaultTimeoutSecs,
    ): ?float {
        $result = null;
        if ($deadline !== null) {
            if ($deadline instanceof \DateTimeInterface) {
                $result = Timestamp::fromDateTime($deadline)->toUnixSeconds();
            } elseif ($deadline instanceof Timestamp) {
                $result = $deadline->toUnixSeconds();
            } else {
                $result = $deadline;
            }
        }
        $effectiveTimeout = $timeoutSecs ?? $defaultTimeoutSecs;
        if ($effectiveTimeout !== null) {
            $d = \microtime(true) + $effectiveTimeout;
            $result = $result === null ? $d : \min($result, $d);
        }
        return $result;
    }

    private static function formatTimeoutHeader(float $timeoutSecs): string
    {
        $clampedMs = \max(1, (int) \ceil($timeoutSecs * 1000.0));
        if ($clampedMs < 100_000_000) {
            return "{$clampedMs}m";
        }
        $seconds = (int) \ceil($clampedMs / 1000.0);
        if ($seconds < 100_000_000) {
            return "{$seconds}S";
        }
        $minutes = (int) \ceil($seconds / 60.0);
        if ($minutes < 100_000_000) {
            return "{$minutes}M";
        }
        $hours = \min(99_999_999, (int) \ceil($minutes / 60.0));
        return "{$hours}H";
    }
}
