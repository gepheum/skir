<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Legacy HTTP/1.1 client for invoking remote SkirRPC methods, retained for backward compatibility.
 *
 * @deprecated Use {@see SimpleRpcClient} instead.
 */
final readonly class ServiceClient
{
    private SimpleRpcClient $delegate;

    /**
     * @param string $serviceUrl Target HTTP/HTTPS endpoint URL (must not contain a query string or fragment).
     * @param Headers|HeadersBuilder|array<int|string, mixed>|(\Closure(Method<mixed, mixed>): (Headers|HeadersBuilder|array<int|string, mixed>|null))|null $headers Default HTTP headers sent on every outgoing RPC.
     * @param ?float $defaultTimeoutSecs Default per-call timeout in seconds.
     * @param bool $keepUnrecognizedValues Whether to keep unrecognized values when deserializing responses. Defaults to `true`.
     */
    public function __construct(
        string $serviceUrl,
        Headers|HeadersBuilder|array|\Closure|null $headers = null,
        ?float $defaultTimeoutSecs = null,
        bool $keepUnrecognizedValues = true,
    ) {
        $this->delegate = new SimpleRpcClient(
            serviceUrl: $serviceUrl,
            headers: $headers,
            defaultTimeoutSecs: $defaultTimeoutSecs,
            keepUnrecognizedValues: $keepUnrecognizedValues,
        );
    }

    /**
     * @template Req
     * @template Resp
     * @param Method<Req, Resp> $method
     * @param Req $request
     * @param Headers|HeadersBuilder|array<int|string, mixed>|null $headers
     * @param ?\Closure(Headers): void $onHeaders
     * @return Resp
     */
    public function invokeRemote(
        Method $method,
        mixed $request,
        Headers|HeadersBuilder|array|null $headers = [],
        ?float $timeoutSecs = null,
        \DateTimeInterface|Timestamp|float|null $deadline = null,
        ?\Closure $onHeaders = null,
    ): mixed {
        return $this->delegate->invokeRemote(
            method: $method,
            request: $request,
            headers: $headers,
            timeoutSecs: $timeoutSecs,
            deadline: $deadline,
            onHeaders: $onHeaders,
        );
    }

    public function close(): void
    {
        $this->delegate->close();
    }
}
