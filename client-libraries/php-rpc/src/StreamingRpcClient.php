<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\AnyMethod;
use SkirClient\BidiStreamingMethod;
use SkirClient\Headers;
use SkirClient\HeadersBuilder;
use SkirClient\Method;
use SkirClient\RequestStreamingMethod;
use SkirClient\ResponseStreamingMethod;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\Internal\CompressionRegistry;
use SkirRpc\Internal\Deferred;
use SkirRpc\Internal\EndpointSubchannel;
use SkirRpc\Internal\EndStreamEnvelope;
use SkirRpc\Internal\EventLoop;
use SkirRpc\Internal\FiberQueue;
use SkirRpc\Internal\FrameDecoder;
use SkirRpc\Internal\Framing;
use SkirRpc\Internal\H2Connection;
use SkirRpc\Internal\H2Constants;
use SkirRpc\Internal\H2Stream;
use SkirRpc\Internal\HeaderUtils;
use SkirRpc\Internal\ParsedEndpoint;
use SkirRpc\Internal\Timeout;
use SkirRpc\Internal\TlsPemManager;

/**
 * Multiplexed pure-PHP HTTP/2 SkirRPC client supporting all 4 RPC modes
 * (unary, response-streaming, request-streaming, and full-duplex bidirectional
 * streaming), session pooling (`maxSessionsPerEndpoint`), `dns:///` & `dns+https:///`
 * load balancing (`round_robin` & `pick_first`), `waitForReady`, `PING` keepalives,
 * deadlines & cascading `parentContext` cancellation, unary `RetryPolicy`,
 * `gzip`/`deflate`/custom compression, TLS/mTLS, and interceptors.
 *
 * Compatible with HTTP/2 SkirRPC services ({@see RpcServer}).
 */
final class StreamingRpcClient
{
    private readonly bool $isDnsTarget;
    private readonly ?ParsedEndpoint $dnsTemplate;
    private readonly CompressionRegistry $compressionRegistry;
    private readonly TlsPemManager $pemManager;
    private readonly string $lbPolicy;
    private readonly int $maxSessionsPerEndpoint;

    /** @var list<\Closure(ClientInterceptCall, iterable<int, mixed>, \Closure(ClientInterceptCall, iterable<int, mixed>): InterceptedClientStream<mixed>): InterceptedClientStream<mixed>> */
    private array $interceptors = [];

    /** @var array<string, EndpointSubchannel> */
    private array $subchannelsByOrigin = [];

    /** @var list<EndpointSubchannel>|null */
    private ?array $subchannels = null;

    private ?int $dnsRefreshTimerId = null;
    private int $rrCursor = 0;
    private bool $closed = false;

    /**
     * @param string|list<string> $target Single endpoint URL (`'http://...'` / `'https://...'`), non-empty list of endpoint URLs, or `'dns:///host:port/path'` / `'dns+https:///host:port/path'`.
     * @param Headers|HeadersBuilder|array<int|string, mixed>|(\Closure(AnyMethod<mixed, mixed>): (Headers|HeadersBuilder|array<int|string, mixed>|null))|null $headers Default HTTP headers (or per-call provider closure) attached to every outgoing RPC.
     * @param list<ClientInterceptor|\Closure(ClientInterceptCall, iterable<int, mixed>, \Closure(ClientInterceptCall, iterable<int, mixed>): InterceptedClientStream<mixed>): InterceptedClientStream<mixed>> $interceptors Client interceptors executed in registration order around every RPC.
     * @param string $requestCompression Request payload compression (`'gzip'`, `'deflate'`, `'identity'`, or custom codec name). Defaults to `'identity'`.
     * @param int $minCompressionBytes Minimum bytes before compressing a request message. Defaults to `256`.
     * @param list<CompressionCodec> $compressionCodecs Custom compression codecs registered alongside `'gzip'` and `'deflate'`.
     * @param bool $keepUnrecognizedValues Whether to keep unrecognized values when deserializing responses. Defaults to `true`.
     * @param ?float $defaultTimeoutSecs Default per-call timeout in seconds if not overridden in {@see CallOptions}.
     * @param int $maxReceiveMessageBytes Maximum inbound uncompressed response message size in bytes. Defaults to 4 MiB.
     * @param int $maxSendMessageBytes Maximum outbound uncompressed request message size in bytes. Defaults to 4 MiB.
     * @param int $streamHighWaterMark Inbound stream message buffer high-water mark before pausing HTTP/2 flow-control window updates. Defaults to `16`.
     * @param ?TlsClientOptions $tls TLS / mTLS options when connecting to `https://` or `dns+https://` endpoints.
     * @param 'round_robin'|'pick_first'|string $loadBalancingPolicy Load-balancing policy when multiple endpoints or `dns:///` are configured. Defaults to `'round_robin'`.
     * @param int $maxSessionsPerEndpoint Maximum HTTP/2 sessions opened to a single endpoint when active streams reach `SETTINGS_MAX_CONCURRENT_STREAMS`. Defaults to `4`.
     * @param float $dnsRefreshIntervalSecs Periodic background DNS re-resolution interval in seconds for `dns:///` targets (`0.0` disables periodic refresh). Defaults to `30.0`.
     * @param ?\Closure(string): list<DnsRecord|array{address: string, family?: int, port?: int}> $dnsResolver Optional custom DNS / service-discovery resolver function for `dns:///` targets.
     * @param bool $waitForReady When `true`, RPC calls made while the server is temporarily unreachable wait and retry connection establishment with backoff until connected, deadline expiry, or cancellation. Defaults to `false`.
     * @param ?RetryPolicy $retryPolicy Default unary retry policy. Disabled unless configured.
     * @param ?float $keepaliveIntervalSecs Interval in seconds between HTTP/2 `PING` keepalive frames on sessions. Disabled if `null`.
     * @param float $keepaliveTimeoutSecs Timeout in seconds waiting for an HTTP/2 `PING` ACK before closing a dead session. Defaults to `5.0`.
     */
    public function __construct(
        string|array $target,
        private readonly Headers|HeadersBuilder|array|\Closure|null $headers = null,
        array $interceptors = [],
        private readonly string $requestCompression = 'identity',
        private readonly int $minCompressionBytes = Framing::DEFAULT_MIN_COMPRESSION_BYTES,
        array $compressionCodecs = [],
        private readonly bool $keepUnrecognizedValues = true,
        private readonly ?float $defaultTimeoutSecs = null,
        private readonly int $maxReceiveMessageBytes = Framing::DEFAULT_MAX_MESSAGE_BYTES,
        private readonly int $maxSendMessageBytes = Framing::DEFAULT_MAX_MESSAGE_BYTES,
        private readonly int $streamHighWaterMark = 16,
        private readonly ?TlsClientOptions $tls = null,
        string $loadBalancingPolicy = 'round_robin',
        int $maxSessionsPerEndpoint = 4,
        private readonly float $dnsRefreshIntervalSecs = 30.0,
        private readonly ?\Closure $dnsResolver = null,
        private readonly bool $waitForReady = false,
        private readonly ?RetryPolicy $retryPolicy = null,
        private readonly ?float $keepaliveIntervalSecs = null,
        private readonly float $keepaliveTimeoutSecs = 5.0,
    ) {
        if ($loadBalancingPolicy !== 'round_robin' && $loadBalancingPolicy !== 'pick_first') {
            throw new \InvalidArgumentException("Unsupported loadBalancingPolicy '{$loadBalancingPolicy}'");
        }
        $this->lbPolicy = $loadBalancingPolicy;
        $this->maxSessionsPerEndpoint = \max(1, $maxSessionsPerEndpoint);
        $this->compressionRegistry = new CompressionRegistry($compressionCodecs);
        $this->pemManager = new TlsPemManager();

        foreach ($interceptors as $interceptor) {
            $this->use($interceptor);
        }

        if (\is_string($target) && (
            \str_starts_with($target, 'dns://')
            || \str_starts_with($target, 'dns+https://')
            || \str_starts_with($target, 'dnss://')
        )) {
            $this->isDnsTarget = true;
            $isHttps = \str_starts_with($target, 'dns+https://') || \str_starts_with($target, 'dnss://');
            $normalized = (string) \preg_replace(
                '/^(?:dns\+https|dnss|dns):\/\/\/?/',
                $isHttps ? 'https://' : 'http://',
                $target,
            );
            $this->dnsTemplate = ParsedEndpoint::parse($normalized);
        } elseif (\is_string($target)) {
            $this->isDnsTarget = false;
            $this->dnsTemplate = null;
            $ep = ParsedEndpoint::parse($target);
            $sc = new EndpointSubchannel($ep);
            $this->subchannelsByOrigin[$ep->origin] = $sc;
            $this->subchannels = [$sc];
        } else {
            $this->isDnsTarget = false;
            $this->dnsTemplate = null;
            if ($target === []) {
                throw new \InvalidArgumentException('StreamingRpcClient endpoints list must not be empty');
            }
            $list = [];
            foreach ($target as $u) {
                $ep = ParsedEndpoint::parse($u);
                $sc = $this->subchannelsByOrigin[$ep->origin] ?? null;
                if ($sc === null) {
                    $sc = new EndpointSubchannel($ep);
                    $this->subchannelsByOrigin[$ep->origin] = $sc;
                }
                $list[] = $sc;
            }
            $this->subchannels = $list;
        }
    }

    /**
     * Number of currently open and non-draining HTTP/2 sessions across all endpoints.
     */
    public function activeSessionCount(): int
    {
        $count = 0;
        foreach ($this->subchannelsByOrigin as $sc) {
            foreach ($sc->sessions as $session) {
                if (!$session->isDraining()) {
                    $count++;
                }
            }
        }
        return $count;
    }

    /**
     * Appends a client interceptor to this client.
     *
     * @param ClientInterceptor|\Closure(ClientInterceptCall, iterable<int, mixed>, \Closure(ClientInterceptCall, iterable<int, mixed>): InterceptedClientStream<mixed>): InterceptedClientStream<mixed> $interceptor
     * @return $this
     */
    public function use(ClientInterceptor|\Closure $interceptor): self
    {
        if ($interceptor instanceof ClientInterceptor) {
            $this->interceptors[] = static fn(ClientInterceptCall $call, iterable $reqs, \Closure $next): InterceptedClientStream => $interceptor->intercept($call, $reqs, $next);
        } else {
            $this->interceptors[] = $interceptor;
        }
        return $this;
    }

    /**
     * Pre-establishes HTTP/2 session(s) to the configured endpoint(s).
     */
    public function connect(): void
    {
        $entries = $this->ensureSubchannels();
        if ($this->lbPolicy === 'pick_first') {
            $this->acquireSessionOnSubchannel($entries[0], null, null, $this->waitForReady);
            return;
        }
        foreach ($entries as $sc) {
            $this->acquireSessionOnSubchannel($sc, null, null, $this->waitForReady);
        }
    }

    /**
     * Triggers an immediate DNS re-resolution when configured with a `dns:///` target.
     */
    public function refreshDns(): void
    {
        if (!$this->isDnsTarget || $this->closed) {
            return;
        }
        $this->performDnsRefresh();
    }

    /**
     * Closes all pooled HTTP/2 sessions, cancels background DNS/keepalive timers, and frees resources.
     */
    public function close(): void
    {
        if ($this->closed) {
            return;
        }
        $this->closed = true;

        if ($this->dnsRefreshTimerId !== null) {
            EventLoop::current()->cancelTimer($this->dnsRefreshTimerId);
            $this->dnsRefreshTimerId = null;
        }

        foreach ($this->subchannelsByOrigin as $sc) {
            $sc->closeAll();
        }
        $this->subchannelsByOrigin = [];
        $this->subchannels = [];
        $this->pemManager->cleanup();
    }

    /**
     * Invokes the built-in `skir.health.Check` (`-1`) unary RPC.
     */
    public function checkHealth(string $service = '', ?CallOptions $options = null): ServingStatus
    {
        /** @var string $raw */
        $raw = $this->invokeRemote(Health::checkMethod(), $service, $options);
        return ServingStatus::tryFrom($raw) ?? ServingStatus::Unknown;
    }

    /**
     * Subscribes to real-time health status changes via `skir.health.Watch` (`-2`).
     *
     * @return ServerStreamingCall<ServingStatus>
     */
    public function watchHealth(string $service = '', ?CallOptions $options = null): ServerStreamingCall
    {
        return new ServerStreamingCall(function () use ($service, $options): InterceptedClientStream {
            $rawStream = $this->startPipeline(Health::watchMethod(), [$service], $options);
            $mapped = (static function () use ($rawStream): \Generator {
                foreach ($rawStream->messages as $raw) {
                    $str = \is_string($raw) ? $raw : '';
                    yield ServingStatus::tryFrom($str) ?? ServingStatus::Unknown;
                }
            })();
            return $rawStream->withMessages($mapped);
        });
    }

    /**
     * Invokes an RPC method across all 4 cardinalities:
     * - `Method<Req, Resp>`: takes `Req $requestOrRequests`, returns `Resp`
     * - `ResponseStreamingMethod<Req, Resp>`: takes `Req $requestOrRequests`, returns `ServerStreamingCall<Resp>`
     * - `RequestStreamingMethod<Req, Resp>`: takes `iterable<Req> $requestOrRequests`, returns `Resp`
     * - `BidiStreamingMethod<Req, Resp>`: takes `iterable<Req> $requestOrRequests`, returns `ServerStreamingCall<Resp>`
     *
     * @template Req
     * @template Resp
     * @param AnyMethod<Req, Resp> $method
     * @param ($method is RequestStreamingMethod<Req, Resp> ? iterable<int, Req> : ($method is BidiStreamingMethod<Req, Resp> ? iterable<int, Req> : Req)) $requestOrRequests
     * @return ($method is ResponseStreamingMethod<Req, Resp> ? ServerStreamingCall<Resp> : ($method is BidiStreamingMethod<Req, Resp> ? ServerStreamingCall<Resp> : Resp))
     */
    public function invokeRemote(
        AnyMethod $method,
        mixed $requestOrRequests,
        ?CallOptions $options = null,
    ): mixed {
        /** @var AnyMethod<mixed, mixed> $erasedMethod */
        $erasedMethod = $method;

        if ($method->requestStream && $method->responseStream) {
            if (!\is_iterable($requestOrRequests)) {
                throw new \InvalidArgumentException("Bidi-streaming method {$method->name} expects an iterable of requests");
            }
            /** @var iterable<int, mixed> $reqs */
            $reqs = $requestOrRequests;
            return new ServerStreamingCall(fn(): InterceptedClientStream => $this->startPipeline($erasedMethod, $reqs, $options));
        }

        if ($method->responseStream) {
            return new ServerStreamingCall(fn(): InterceptedClientStream => $this->startPipeline($erasedMethod, [$requestOrRequests], $options));
        }

        if ($method->requestStream) {
            if (!\is_iterable($requestOrRequests)) {
                throw new \InvalidArgumentException("Request-streaming method {$method->name} expects an iterable of requests");
            }
            /** @var iterable<int, mixed> $reqs */
            $reqs = $requestOrRequests;
            $stream = $this->startPipeline($erasedMethod, $reqs, $options);
            return self::collectSingleResponse($stream, $method->name);
        }

        // Unary RPC (with optional RetryPolicy)
        return $this->invokeUnaryWithRetry($erasedMethod, $requestOrRequests, $options);
    }

    /**
     * Opens an imperative push-based stream (`write`, `end`) for a request-streaming
     * ({@see ClientWritableCall}) or bidirectional-streaming ({@see BidiDuplexCall}) method.
     *
     * @template Req
     * @template Resp
     * @param RequestStreamingMethod<Req, Resp>|BidiStreamingMethod<Req, Resp> $method
     * @return ($method is BidiStreamingMethod<Req, Resp> ? BidiDuplexCall<Req, Resp> : ClientWritableCall<Req, Resp>)
     */
    public function openStream(
        RequestStreamingMethod|BidiStreamingMethod $method,
        ?CallOptions $options = null,
    ): ClientWritableCall|BidiDuplexCall {
        $erasedMethod = $this->eraseAnyMethod($method);

        /** @var FiberQueue<Req> $outboundQueue */
        $outboundQueue = new FiberQueue($this->streamHighWaterMark);

        if ($method instanceof BidiStreamingMethod) {
            /** @var InterceptedClientStream<Resp> $stream */
            $stream = $this->startPipeline($erasedMethod, $outboundQueue, $options);
            return new BidiDuplexCall($outboundQueue, $stream);
        }

        /** @var Deferred<Resp> $responseDeferred */
        $responseDeferred = new Deferred();
        /** @var InterceptedClientStream<Resp> $stream */
        $stream = $this->startPipeline($erasedMethod, $outboundQueue, $options);

        EventLoop::current()->spawn(static function () use ($stream, $method, $responseDeferred): void {
            try {
                /** @var Resp $res */
                $res = self::collectSingleResponse($stream, $method->name);
                $responseDeferred->resolve($res);
            } catch (\Throwable $e) {
                $responseDeferred->reject($e);
            }
        });

        return new ClientWritableCall($outboundQueue, $responseDeferred, $stream);
    }

    /**
     * @param AnyMethod<mixed, mixed> $method
     */
    private function invokeUnaryWithRetry(AnyMethod $method, mixed $request, ?CallOptions $options): mixed
    {
        $optRetry = $options?->retryPolicy;
        $policy = $optRetry === false ? null : ($optRetry ?? $this->retryPolicy);
        $maxAttempts = $policy !== null ? \max(1, $policy->maxAttempts) : 1;

        $effectiveDeadlineMs = Timeout::resolveEffectiveDeadlineMs(
            timeoutSecs: $options->timeoutSecs ?? (($options === null || $options->deadline === null) ? $this->defaultTimeoutSecs : null),
            deadline: $options?->deadline,
            parentDeadlineEpochMs: $options?->parentContext?->deadlineEpochMs,
        );

        $attemptOptions = $effectiveDeadlineMs !== null
            ? new CallOptions(
                headers: $options?->headers,
                timeoutSecs: null,
                deadline: $effectiveDeadlineMs,
                parentContext: $options?->parentContext,
                cancellationToken: $options?->cancellationToken,
                waitForReady: $options?->waitForReady,
                requestCompression: $options?->requestCompression,
                retryPolicy: null,
                onHeaders: $options?->onHeaders,
                onTrailers: $options?->onTrailers,
            )
            : $options;

        $attempt = 0;
        $backoff = $policy->initialBackoffSecs ?? 0.1;

        while (true) {
            $attempt++;
            try {
                $stream = $this->startPipeline($method, [$request], $attemptOptions);
                return self::collectSingleResponse($stream, $method->name);
            } catch (RpcError $err) {
                if (
                    $policy === null
                    || $attempt >= $maxAttempts
                    || !$policy->isRetryable($err->errorCode)
                    || $this->isClosed()
                    || ($options?->cancellationToken?->isCancelled() ?? false)
                    || ($options?->parentContext?->isCancelled() ?? false)
                ) {
                    throw $err;
                }

                $delay = $backoff;
                $jitterRatio = \is_bool($policy->jitter)
                    ? ($policy->jitter ? 0.2 : 0.0)
                    : \max(0.0, \min(1.0, $policy->jitter));
                if ($jitterRatio > 0.0) {
                    $jitterFactor = 1.0 + ((\mt_rand(0, 20_000) / 10_000.0) - 1.0) * $jitterRatio;
                    $delay = \min($policy->maxBackoffSecs, $delay * $jitterFactor);
                }

                if ($effectiveDeadlineMs !== null) {
                    $remSecs = ($effectiveDeadlineMs - Timeout::nowEpochMillis()) / 1000.0;
                    if ($remSecs <= $delay) {
                        throw $err;
                    }
                }

                EventLoop::current()->sleep($delay);
                $backoff = \min($policy->maxBackoffSecs, $backoff * $policy->backoffMultiplier);
            }
        }
    }

    /**
     * @param AnyMethod<mixed, mixed> $method
     * @param iterable<int, mixed> $requests
     * @return InterceptedClientStream<mixed>
     */
    private function startPipeline(
        AnyMethod $method,
        iterable $requests,
        ?CallOptions $options,
    ): InterceptedClientStream {
        if ($this->closed) {
            throw new RpcError(RpcErrorCode::FailedPrecondition, 'StreamingRpcClient is closed');
        }

        $defaultInit = $this->headers instanceof \Closure
            ? ($this->headers)($method)
            : $this->headers;
        $mergedHeaders = Headers::from($defaultInit)->overriddenWith($options?->headers);

        $deadlineEpochMs = Timeout::resolveEffectiveDeadlineMs(
            timeoutSecs: $options->timeoutSecs ?? (($options === null || $options->deadline === null) ? $this->defaultTimeoutSecs : null),
            deadline: $options?->deadline,
            parentDeadlineEpochMs: $options?->parentContext?->deadlineEpochMs,
        );

        $interceptCall = new ClientInterceptCall($method, $mergedHeaders, $deadlineEpochMs);

        $terminal = fn(ClientInterceptCall $c, iterable $reqs): InterceptedClientStream => $this->openTransportStream($c, $reqs, $options);
        $pipeline = $terminal;
        for ($i = \count($this->interceptors) - 1; $i >= 0; $i--) {
            $interceptor = $this->interceptors[$i];
            $next = $pipeline;
            $pipeline = static fn(ClientInterceptCall $c, iterable $reqs): InterceptedClientStream => $interceptor($c, $reqs, $next);
        }

        return $pipeline($interceptCall, $requests);
    }

    /**
     * Opens an HTTP/2 stream on a pooled session, transmits request frames in a dedicated
     * writer `\Fiber`, and decodes response frames + `0x02` End-Of-Stream status.
     *
     * @param iterable<int, mixed> $requests
     * @return InterceptedClientStream<mixed>
     */
    private function openTransportStream(
        ClientInterceptCall $call,
        iterable $requests,
        ?CallOptions $options,
    ): InterceptedClientStream {
        $method = $call->method;
        $deadlineEpochMs = $call->deadlineEpochMs;

        $combinedToken = new CancellationToken();
        if ($options?->cancellationToken !== null) {
            $options->cancellationToken->onCancel(static function (string $reason) use ($combinedToken): void {
                $combinedToken->cancel($reason);
            });
        }
        if ($options?->parentContext !== null) {
            $parentCtx = $options->parentContext;
            $parentCtx->addCancelCallback(static function () use ($combinedToken, $parentCtx): void {
                $reason = $parentCtx->cancelReason()?->getMessage() ?? 'Parent call cancelled';
                $combinedToken->cancel($reason);
            });
        }

        if ($combinedToken->isCancelled()) {
            throw new RpcError(RpcErrorCode::Cancelled, $combinedToken->reason() ?? 'Call cancelled before start');
        }
        if ($deadlineEpochMs !== null && ($deadlineEpochMs - Timeout::nowEpochMillis()) <= 0) {
            throw new RpcError(RpcErrorCode::DeadlineExceeded, "Deadline exceeded before calling {$method->name}");
        }

        $compName = \strtolower(\trim($options->requestCompression ?? $this->requestCompression));
        $reqCodec = $this->compressionRegistry->get($compName);
        if ($reqCodec === null) {
            throw new RpcError(RpcErrorCode::InvalidArgument, "Unknown request compression codec: {$compName}");
        }

        $effectiveWaitForReady = $options->waitForReady ?? $this->waitForReady;
        [$subchannel, $h2Session] = $this->pickSubchannelAndSession(
            $deadlineEpochMs,
            $combinedToken,
            $effectiveWaitForReady,
        );

        // Re-check deadline after connection wait
        $timeoutHeaderVal = null;
        if ($deadlineEpochMs !== null) {
            $remMs = $deadlineEpochMs - Timeout::nowEpochMillis();
            if ($remMs <= 0) {
                throw new RpcError(RpcErrorCode::DeadlineExceeded, "Deadline exceeded connecting for {$method->name}");
            }
            $timeoutHeaderVal = Timeout::formatTimeoutHeaderMs($remMs);
        }

        $h2Stream = $h2Session->openClientStream();

        $encodedMethodName = \rawurlencode($method->name);
        $basePrefix = $subchannel->endpoint->basePath === '/' ? '' : $subchannel->endpoint->basePath;
        $rpcPath = "{$basePrefix}/{$encodedMethodName}:{$method->number}";

        $wireHeaders = [
            [':method', 'POST'],
            [':scheme', $subchannel->endpoint->scheme],
            [':authority', $subchannel->endpoint->authority],
            [':path', $rpcPath],
            ['content-type', Framing::CONTENT_TYPE_SKIR],
        ];
        if ($reqCodec->name() !== 'identity') {
            $wireHeaders[] = ['skir-encoding', $reqCodec->name()];
        }
        $acceptEnc = $this->compressionRegistry->acceptEncodingHeader();
        if ($acceptEnc !== '') {
            $wireHeaders[] = ['skir-accept-encoding', $acceptEnc];
        }
        if ($timeoutHeaderVal !== null) {
            $wireHeaders[] = ['skir-timeout', $timeoutHeaderVal];
        }
        foreach (HeaderUtils::userHeadersToOutgoingPairs($call->headers) as $pair) {
            $wireHeaders[] = $pair;
        }

        /** @var Deferred<Headers> $headersDeferred */
        $headersDeferred = new Deferred();
        /** @var Deferred<Headers> $trailersDeferred */
        $trailersDeferred = new Deferred();

        /** @var FiberQueue<mixed> $responseQueue */
        $responseQueue = new FiberQueue(
            highWaterMark: $this->streamHighWaterMark,
            onPause: static fn() => $h2Stream->setInboundPaused(true),
            onResume: static fn() => $h2Stream->setInboundPaused(false),
        );

        /** @var bool $streamTerminated */
        $streamTerminated = false;
        /** @var ?int $deadlineTimerId */
        $deadlineTimerId = null;
        $loop = EventLoop::current();

        $terminateWithError = static function (RpcError $err) use (
            &$streamTerminated,
            &$deadlineTimerId,
            $loop,
            $h2Stream,
            $headersDeferred,
            $trailersDeferred,
            $responseQueue,
        ): void {
            if ($streamTerminated) {
                return;
            }
            $streamTerminated = true;
            if ($deadlineTimerId !== null) {
                $loop->cancelTimer($deadlineTimerId);
                $deadlineTimerId = null;
            }
            $h2Stream->reset(H2Constants::CANCEL);
            if (!$headersDeferred->isSettled()) {
                $headersDeferred->resolve(new Headers());
            }
            if (!$trailersDeferred->isSettled()) {
                $trailersDeferred->resolve($err->headers);
            }
            $responseQueue->abort($err);
        };

        $cancelFn = static function (string $reason) use ($terminateWithError): void {
            $terminateWithError(new RpcError(RpcErrorCode::Cancelled, $reason));
        };
        $responseQueue->setOnConsumerBreak(static fn() => $cancelFn('Consumer exited foreach loop early'));
        $combinedToken->onCancel($cancelFn);

        if ($deadlineEpochMs !== null) {
            $remSecs = \max(0.001, ($deadlineEpochMs - Timeout::nowEpochMillis()) / 1000.0);
            $deadlineTimerId = $loop->addTimer($remSecs, static function () use ($terminateWithError, $method): void {
                $terminateWithError(new RpcError(RpcErrorCode::DeadlineExceeded, "Deadline exceeded calling {$method->name}"));
            });
        }

        /** @var int $httpStatus */
        $httpStatus = 200;
        /** @var ?FrameDecoder $decoder */
        $decoder = null;
        /** @var ?EndStreamEnvelope $endEnvelope */
        $endEnvelope = null;
        /** @var array<string, string> $rawInitialHeaders */
        $rawInitialHeaders = [];

        $onHeaders = $options?->onHeaders;
        $onTrailers = $options?->onTrailers;
        $keepUnrec = $this->keepUnrecognizedValues;
        $maxRecv = $this->maxReceiveMessageBytes;
        $compReg = $this->compressionRegistry;

        $h2Stream->attachCallbacks(
            onHeaders: static function (array $hdrPairs) use (
                &$httpStatus,
                &$decoder,
                &$rawInitialHeaders,
                $compReg,
                $maxRecv,
                $headersDeferred,
                $onHeaders,
                $terminateWithError,
            ): void {
                $respEncoding = null;
                foreach ($hdrPairs as [$k, $v]) {
                    $rawInitialHeaders[$k] = $v;
                    if ($k === ':status') {
                        $httpStatus = (int) $v;
                    } elseif ($k === 'skir-encoding') {
                        $respEncoding = $v;
                    }
                }
                $respCodec = $compReg->identity();
                if ($respEncoding !== null && \trim($respEncoding) !== '' && \strtolower(\trim($respEncoding)) !== 'identity') {
                    $found = $compReg->get($respEncoding);
                    if ($found === null) {
                        $terminateWithError(new RpcError(RpcErrorCode::Internal, "Server returned unsupported skir-encoding: {$respEncoding}"));
                        return;
                    }
                    $respCodec = $found;
                }
                $decoder = new FrameDecoder($maxRecv, $respCodec);

                $userHdrs = HeaderUtils::userHeadersFromPairs($hdrPairs);
                $headersDeferred->resolve($userHdrs);
                if ($onHeaders !== null) {
                    $onHeaders($userHdrs);
                }
            },
            onData: static function (string $chunk) use (
                &$decoder,
                &$endEnvelope,
                $maxRecv,
                $method,
                $keepUnrec,
                $responseQueue,
                $terminateWithError,
            ): void {
                if ($decoder === null) {
                    $decoder = new FrameDecoder($maxRecv);
                }
                try {
                    foreach ($decoder->push($chunk) as $frame) {
                        if ($frame->isEndStream) {
                            $endEnvelope = $frame->envelope;
                        } else {
                            $msg = Framing::deserializeMessage($method->responseSerializer, $frame->payload, $keepUnrec);
                            $responseQueue->push($msg);
                        }
                    }
                } catch (RpcError $re) {
                    $terminateWithError($re);
                } catch (\Throwable $e) {
                    $terminateWithError(new RpcError(RpcErrorCode::Internal, $e->getMessage(), previous: $e));
                }
            },
            onEnd: static function (array $trailingPairs) use (
                &$streamTerminated,
                &$deadlineTimerId,
                &$decoder,
                &$endEnvelope,
                &$httpStatus,
                &$rawInitialHeaders,
                $loop,
                $headersDeferred,
                $trailersDeferred,
                $onTrailers,
                $responseQueue,
            ): void {
                if ($streamTerminated) {
                    return;
                }
                $streamTerminated = true;
                if ($deadlineTimerId !== null) {
                    $loop->cancelTimer($deadlineTimerId);
                    $deadlineTimerId = null;
                }
                if (!$headersDeferred->isSettled()) {
                    $headersDeferred->resolve(new Headers());
                }

                try {
                    if ($decoder !== null) {
                        $decoder->finish();
                    }
                } catch (RpcError $re) {
                    $trailersDeferred->resolve(new Headers());
                    $responseQueue->abort($re);
                    return;
                }

                if ($endEnvelope !== null) {
                    $trailers = $endEnvelope->trailers;
                    $trailersDeferred->resolve($trailers);
                    if ($onTrailers !== null) {
                        $onTrailers($trailers);
                    }
                    if ($endEnvelope->errorCode === null) {
                        $responseQueue->close();
                    } else {
                        $err = new RpcError(
                            $endEnvelope->errorCode,
                            $endEnvelope->message,
                            $trailers,
                            detail: $endEnvelope->detail,
                        );
                        $responseQueue->abort($err);
                    }
                    return;
                }

                // Fallback when intermediary/proxy returned HTTP headers/trailers without a 0x02 frame
                $allMeta = $rawInitialHeaders;
                foreach ($trailingPairs as [$tk, $tv]) {
                    $allMeta[$tk] = $tv;
                }
                $userTrailers = HeaderUtils::userHeadersFromPairs($trailingPairs);
                $trailersDeferred->resolve($userTrailers);
                if ($onTrailers !== null) {
                    $onTrailers($userTrailers);
                }

                if (isset($allMeta['skir-status'])) {
                    $wireCode = Framing::parseWireStatus($allMeta['skir-status']);
                    if ($wireCode === null) {
                        $responseQueue->close();
                        return;
                    }
                    $msg = HeaderUtils::decodeStatusMessage($allMeta['skir-message'] ?? null);
                    $detail = HeaderUtils::decodeStatusMessage($allMeta['skir-detail'] ?? null);
                    $err = new RpcError(
                        $wireCode,
                        $msg !== '' ? $msg : null,
                        $userTrailers,
                        detail: $detail,
                    );
                    $responseQueue->abort($err);
                    return;
                }

                if ($httpStatus < 200 || $httpStatus >= 300) {
                    $detail = HeaderUtils::decodeStatusMessage($allMeta['skir-detail'] ?? null);
                    $responseQueue->abort(new RpcError(
                        RpcErrorCode::fromHttpStatus($httpStatus),
                        "HTTP status {$httpStatus}",
                        $headersDeferred->unwrap(),
                        detail: $detail,
                    ));
                    return;
                }

                $responseQueue->abort(new RpcError(
                    RpcErrorCode::DataLoss,
                    'Response stream ended without SkirRPC 0x02 end-of-stream envelope',
                ));
            },
            onReset: static function (int $errorCode) use ($terminateWithError): void {
                $rpcCode = $errorCode === H2Constants::REFUSED_STREAM
                    ? RpcErrorCode::Unavailable
                    : ($errorCode === H2Constants::CANCEL ? RpcErrorCode::Cancelled : RpcErrorCode::Internal);
                $terminateWithError(new RpcError($rpcCode, "HTTP/2 stream reset by peer (code={$errorCode})"));
            },
            onConnectionError: static function (\Throwable $err) use ($terminateWithError): void {
                $rpcErr = $err instanceof RpcError
                    ? $err
                    : new RpcError(RpcErrorCode::Unavailable, $err->getMessage(), previous: $err);
                $terminateWithError($rpcErr);
            },
        );

        // Send initial HTTP/2 HEADERS immediately and stream request messages in a writer Fiber
        $h2Stream->sendHeaders($wireHeaders, endStream: false);

        $minComp = $this->minCompressionBytes;
        $maxSend = $this->maxSendMessageBytes;
        $loop->spawn(static function () use (
            $requests,
            $method,
            $reqCodec,
            $minComp,
            $maxSend,
            $h2Stream,
            &$streamTerminated,
            $terminateWithError,
        ): void {
            try {
                foreach ($requests as $reqItem) {
                    if ($streamTerminated || $h2Stream->isClosed()) {
                        return;
                    }
                    $serialized = Framing::serializeMessage($method->requestSerializer, $reqItem);
                    $frame = Framing::encodeEnvelopeFrame($serialized, $reqCodec, $minComp, $maxSend);
                    $h2Stream->writeData($frame, endStream: false);
                }
                if (!$streamTerminated && !$h2Stream->isClosed()) {
                    $h2Stream->writeData('', endStream: true);
                }
            } catch (RpcError $re) {
                if (!$streamTerminated) {
                    $terminateWithError($re);
                }
            } catch (\Throwable $e) {
                if (!$streamTerminated) {
                    $terminateWithError(new RpcError(RpcErrorCode::Internal, $e->getMessage(), previous: $e));
                }
            }
        });

        return new InterceptedClientStream(
            messages: $responseQueue,
            headers: $headersDeferred,
            trailers: $trailersDeferred,
            cancelFn: $cancelFn,
        );
    }

    /**
     * @param InterceptedClientStream<mixed> $stream
     */
    private static function collectSingleResponse(InterceptedClientStream $stream, string $methodName): mixed
    {
        $found = false;
        $result = null;
        foreach ($stream->messages as $msg) {
            if ($found) {
                $stream->cancel('Unary RPC received multiple response frames');
                throw new RpcError(RpcErrorCode::Internal, "Method {$methodName} returned more than one response message");
            }
            $found = true;
            $result = $msg;
        }
        if (!$found) {
            throw new RpcError(RpcErrorCode::Internal, "Method {$methodName} completed without returning a response message");
        }
        return $result;
    }

    /**
     * @return array{0: EndpointSubchannel, 1: H2Connection}
     */
    private function pickSubchannelAndSession(
        ?int $deadlineEpochMs,
        CancellationToken $token,
        bool $waitForReady,
    ): array {
        $backoffSecs = 0.02;

        while (true) {
            if ($this->closed) {
                throw new RpcError(RpcErrorCode::FailedPrecondition, 'StreamingRpcClient is closed');
            }
            if ($token->isCancelled()) {
                throw new RpcError(RpcErrorCode::Cancelled, $token->reason() ?? 'Call cancelled');
            }
            if ($deadlineEpochMs !== null && ($deadlineEpochMs - Timeout::nowEpochMillis()) <= 0) {
                throw new RpcError(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded waiting for ready channel');
            }

            try {
                $entries = $this->ensureSubchannels();
            } catch (RpcError $dnsErr) {
                if (!$waitForReady) {
                    throw $dnsErr;
                }
                $this->sleepWithDeadlineAndCancel($backoffSecs, $deadlineEpochMs, $token);
                $backoffSecs = \min(1.0, $backoffSecs * 2.0);
                continue;
            }

            $count = \count($entries);
            $startIdx = 0;
            if ($this->lbPolicy === 'round_robin') {
                $startIdx = $this->rrCursor % $count;
                $this->rrCursor++;
            } else {
                // pick_first: prefer the first subchannel that already has an open healthy session
                foreach ($entries as $idx => $sc) {
                    if ($sc->hasHealthyCapacity()) {
                        $startIdx = $idx;
                        break;
                    }
                }
            }

            $lastErr = null;
            for ($i = 0; $i < $count; $i++) {
                $sc = $entries[($startIdx + $i) % $count];
                try {
                    $session = $this->acquireSessionOnSubchannel($sc, $deadlineEpochMs, $token, false);
                    return [$sc, $session];
                } catch (RpcError $e) {
                    if ($e->errorCode === RpcErrorCode::Cancelled || $e->errorCode === RpcErrorCode::DeadlineExceeded) {
                        throw $e;
                    }
                    $lastErr = $e;
                }
            }

            if (!$waitForReady) {
                throw $lastErr ?? new RpcError(RpcErrorCode::Unavailable, 'No healthy HTTP/2 endpoints available');
            }

            if ($this->isDnsTarget) {
                try {
                    $this->performDnsRefresh();
                } catch (\Throwable) {
                    // Will retry on next loop
                }
            }
            $this->sleepWithDeadlineAndCancel($backoffSecs, $deadlineEpochMs, $token);
            $backoffSecs = \min(1.0, $backoffSecs * 2.0);
        }
    }

    private function acquireSessionOnSubchannel(
        EndpointSubchannel $sc,
        ?int $deadlineEpochMs,
        ?CancellationToken $token,
        bool $waitForReady,
    ): H2Connection {
        $backoffSecs = 0.02;

        while (true) {
            if ($this->closed) {
                throw new RpcError(RpcErrorCode::FailedPrecondition, 'StreamingRpcClient is closed');
            }
            if ($token !== null && $token->isCancelled()) {
                throw new RpcError(RpcErrorCode::Cancelled, $token->reason() ?? 'Call cancelled');
            }
            if ($deadlineEpochMs !== null && ($deadlineEpochMs - Timeout::nowEpochMillis()) <= 0) {
                throw new RpcError(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded acquiring HTTP/2 session');
            }

            // 1. Check existing healthy sessions with available MAX_CONCURRENT_STREAMS capacity
            foreach ($sc->sessions as $id => $existing) {
                if ($existing->isClosed()) {
                    unset($sc->sessions[$id]);
                    continue;
                }
                if ($existing->canOpenNewClientStream()) {
                    return $existing;
                }
            }

            // Count non-draining active sessions
            $healthyOrBusyCount = 0;
            foreach ($sc->sessions as $existing) {
                if (!$existing->isDraining()) {
                    $healthyOrBusyCount++;
                }
            }

            // 2. Dial a new HTTP/2 session if below maxSessionsPerEndpoint and nobody else is currently dialing
            // (or if existing sessions are saturated and we still have pool room)
            if (($healthyOrBusyCount + $sc->connectingCount) < $this->maxSessionsPerEndpoint) {
                $sc->connectingCount++;
                try {
                    $newConn = $this->dialH2Session($sc, $deadlineEpochMs);
                    $sc->connectingCount--;
                    $sc->notifySlotAvailable();
                    if ($newConn->canOpenNewClientStream()) {
                        return $newConn;
                    }
                } catch (RpcError $err) {
                    $sc->connectingCount--;
                    $sc->notifySlotAvailable();
                    if (!$waitForReady || $err->errorCode === RpcErrorCode::DeadlineExceeded || $err->errorCode === RpcErrorCode::Cancelled) {
                        throw $err;
                    }
                    $this->sleepWithDeadlineAndCancel($backoffSecs, $deadlineEpochMs, $token);
                    $backoffSecs = \min(1.0, $backoffSecs * 2.0);
                    continue;
                }
            }

            // 3. Wait for an in-flight dial or an active stream to finish and free a slot
            /** @var Deferred<null> $waiter */
            $waiter = new Deferred();
            $sc->slotWaiters[] = $waiter;

            $timerId = null;
            if ($deadlineEpochMs !== null) {
                $remSecs = \max(0.001, ($deadlineEpochMs - Timeout::nowEpochMillis()) / 1000.0);
                $timerId = EventLoop::current()->addTimer($remSecs, static function () use ($waiter): void {
                    $waiter->reject(new RpcError(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded waiting for HTTP/2 stream slot'));
                });
            }
            if ($token !== null) {
                $token->onCancel(static function (string $r) use ($waiter): void {
                    $waiter->reject(new RpcError(RpcErrorCode::Cancelled, $r));
                });
            }

            try {
                $waiter->await();
            } finally {
                if ($timerId !== null) {
                    EventLoop::current()->cancelTimer($timerId);
                }
            }
        }
    }

    private function dialH2Session(EndpointSubchannel $sc, ?int $deadlineEpochMs): H2Connection
    {
        $ep = $sc->endpoint;
        $loop = EventLoop::current();

        $connectTimeout = 5.0;
        if ($deadlineEpochMs !== null) {
            $rem = ($deadlineEpochMs - Timeout::nowEpochMillis()) / 1000.0;
            if ($rem <= 0.0) {
                throw new RpcError(RpcErrorCode::DeadlineExceeded, "Deadline exceeded connecting to {$ep->origin}");
            }
            $connectTimeout = \min($connectTimeout, $rem);
        }

        $ctxOpts = [];
        if ($ep->isHttps()) {
            $peerName = $this->tls->servername ?? \trim(\explode(':', $ep->authority, 2)[0], '[]');
            $verify = $this->tls->verifyPeer ?? true;
            $sslOpts = [
                'alpn_protocols' => 'h2',
                'SNI_enabled' => true,
                'peer_name' => $peerName,
                'verify_peer' => $verify,
                'verify_peer_name' => $verify,
            ];
            if ($this->tls?->ca !== null) {
                $sslOpts['cafile'] = $this->pemManager->resolvePathOrPem($this->tls->ca);
            }
            if ($this->tls?->cert !== null) {
                $sslOpts['local_cert'] = $this->pemManager->resolvePathOrPem($this->tls->cert);
            }
            if ($this->tls?->key !== null) {
                $sslOpts['local_pk'] = $this->pemManager->resolvePathOrPem($this->tls->key);
            }
            if ($this->tls?->passphrase !== null) {
                $sslOpts['passphrase'] = $this->tls->passphrase;
            }
            $ctxOpts['ssl'] = $sslOpts;
        }

        $streamCtx = \stream_context_create($ctxOpts);
        $dialHost = \str_contains($ep->host, ':') ? "[{$ep->host}]" : $ep->host;
        $errno = 0;
        $errstr = '';
        $sock = @\stream_socket_client(
            "tcp://{$dialHost}:{$ep->port}",
            $errno,
            $errstr,
            0,
            \STREAM_CLIENT_CONNECT | \STREAM_CLIENT_ASYNC_CONNECT,
            $streamCtx,
        );
        if ($sock === false) {
            throw new RpcError(
                RpcErrorCode::Unavailable,
                "Failed to connect to {$ep->origin}: [{$errno}] {$errstr}",
            );
        }
        @\stream_set_blocking($sock, false);

        if (!$loop->waitForWritable($sock, $connectTimeout)) {
            @\fclose($sock);
            throw new RpcError(RpcErrorCode::Unavailable, "Timed out connecting to {$ep->origin}");
        }

        // Verify async TCP connect succeeded (peer name exists on connected socket)
        if (@\stream_socket_get_name($sock, true) === false) {
            @\fclose($sock);
            throw new RpcError(RpcErrorCode::Unavailable, "Connection refused by {$ep->origin}");
        }

        if ($ep->isHttps()) {
            $cryptoMethod = \STREAM_CRYPTO_METHOD_TLSv1_2_CLIENT | \STREAM_CRYPTO_METHOD_TLSv1_3_CLIENT;
            $tlsDeadline = \microtime(true) + $connectTimeout;
            while (true) {
                $res = @\stream_socket_enable_crypto($sock, true, $cryptoMethod);
                if ($res === true) {
                    break;
                }
                if ($res === false || \microtime(true) >= $tlsDeadline) {
                    @\fclose($sock);
                    throw new RpcError(RpcErrorCode::Unavailable, "TLS handshake failed with {$ep->origin}");
                }
                $loop->waitForReadable($sock, 0.05);
            }
        }

        /** @var ?int $connId */
        $connId = null;
        $h2 = new H2Connection(
            socket: $sock,
            isServer: false,
            localMaxConcurrentStreams: 256,
            peerAddress: "{$ep->host}:{$ep->port}",
            onClose: static function () use ($sc, &$connId): void {
                if ($connId !== null) {
                    if (isset($sc->keepaliveTimers[$connId])) {
                        EventLoop::current()->cancelTimer($sc->keepaliveTimers[$connId]);
                        unset($sc->keepaliveTimers[$connId]);
                    }
                    unset($sc->sessions[$connId]);
                }
                $sc->notifySlotAvailable();
            },
            onGoaway: static function () use ($sc): void {
                $sc->notifySlotAvailable();
            },
            onSettingsChanged: static function () use ($sc): void {
                $sc->notifySlotAvailable();
            },
        );
        $connId = \spl_object_id($h2);
        $sc->sessions[$connId] = $h2;
        $h2->start();

        $h2->waitUntilReady($connectTimeout);

        if ($this->keepaliveIntervalSecs !== null && $this->keepaliveIntervalSecs > 0.0) {
            $this->scheduleKeepalivePing($sc, $h2, $connId);
        }

        return $h2;
    }

    private function scheduleKeepalivePing(EndpointSubchannel $sc, H2Connection $h2, int $connId): void
    {
        if ($this->closed || $h2->isClosed() || $this->keepaliveIntervalSecs === null) {
            return;
        }
        $interval = $this->keepaliveIntervalSecs;
        $timeout = $this->keepaliveTimeoutSecs;
        $loop = EventLoop::current();

        $sc->keepaliveTimers[$connId] = $loop->addTimer($interval, function () use ($sc, $h2, $connId, $timeout, $loop): void {
            unset($sc->keepaliveTimers[$connId]);
            if (!$this->canSendKeepalive($h2)) {
                return;
            }
            $pingDeferred = $h2->sendPing();
            $timeoutTimer = $loop->addTimer($timeout, static function () use ($pingDeferred, $h2): void {
                if (!$pingDeferred->isSettled()) {
                    $h2->close(sendGoaway: false);
                }
            });
            $pingDeferred->onSettle(function () use ($loop, $timeoutTimer, $sc, $h2, $connId): void {
                $loop->cancelTimer($timeoutTimer);
                $this->scheduleKeepalivePing($sc, $h2, $connId);
            });
        });
    }

    /**
     * @return list<EndpointSubchannel>
     */
    private function ensureSubchannels(): array
    {
        if ($this->subchannels !== null && $this->subchannels !== []) {
            return $this->subchannels;
        }
        if (!$this->isDnsTarget) {
            throw new RpcError(RpcErrorCode::Unavailable, 'No endpoints configured');
        }
        $this->performDnsRefresh();
        $resolved = $this->subchannels;
        if ($resolved === null || $resolved === []) {
            throw new RpcError(RpcErrorCode::Unavailable, 'DNS resolution returned zero endpoints');
        }
        if ($this->dnsRefreshTimerId === null && $this->dnsRefreshIntervalSecs > 0.0) {
            $this->schedulePeriodicDnsRefresh();
        }
        return $resolved;
    }

    private function schedulePeriodicDnsRefresh(): void
    {
        if ($this->isClosed() || !$this->isDnsTarget || $this->dnsRefreshIntervalSecs <= 0.0) {
            return;
        }
        $this->dnsRefreshTimerId = EventLoop::current()->addTimer($this->dnsRefreshIntervalSecs, function (): void {
            $this->dnsRefreshTimerId = null;
            if ($this->isClosed()) {
                return;
            }
            try {
                $this->performDnsRefresh();
            } catch (\Throwable) {
                // Keep previously resolved subchannels when background DNS refresh fails
            }
            $this->schedulePeriodicDnsRefresh();
        });
    }

    private function performDnsRefresh(): void
    {
        $tpl = $this->dnsTemplate;
        if ($tpl === null) {
            return;
        }

        $records = [];
        if ($this->dnsResolver !== null) {
            $rawList = ($this->dnsResolver)($tpl->host);
            foreach ($rawList as $rec) {
                if ($rec instanceof DnsRecord) {
                    $records[] = $rec;
                } else {
                    $records[] = new DnsRecord(
                        address: $rec['address'],
                        family: $rec['family'] ?? (\str_contains($rec['address'], ':') ? 6 : 4),
                        port: $rec['port'] ?? null,
                    );
                }
            }
        } else {
            if (\filter_var($tpl->host, \FILTER_VALIDATE_IP) !== false) {
                $records[] = new DnsRecord(
                    address: $tpl->host,
                    family: \str_contains($tpl->host, ':') ? 6 : 4,
                );
            } else {
                $ipv4s = @\gethostbynamel($tpl->host);
                if (\is_array($ipv4s)) {
                    foreach ($ipv4s as $ip) {
                        $records[] = new DnsRecord(address: $ip, family: 4);
                    }
                }
                $aaaa = @\dns_get_record($tpl->host, \DNS_AAAA);
                if (\is_array($aaaa)) {
                    foreach ($aaaa as $row) {
                        if (isset($row['ipv6']) && \is_string($row['ipv6'])) {
                            $records[] = new DnsRecord(address: $row['ipv6'], family: 6);
                        }
                    }
                }
            }
        }

        if ($records === []) {
            throw new RpcError(RpcErrorCode::Unavailable, "DNS lookup returned no addresses for '{$tpl->host}'");
        }

        $newList = [];
        $activeOrigins = [];
        foreach ($records as $rec) {
            $port = $rec->port ?? $tpl->port;
            $addrHost = \str_contains($rec->address, ':') && !\str_starts_with($rec->address, '[')
                ? "[{$rec->address}]"
                : $rec->address;
            $path = $tpl->basePath === '/' ? '' : $tpl->basePath;
            $ep = ParsedEndpoint::parse("{$tpl->scheme}://{$addrHost}:{$port}{$path}", $tpl->authority);

            $sc = $this->subchannelsByOrigin[$ep->origin] ?? null;
            if ($sc === null) {
                $sc = new EndpointSubchannel($ep);
                $this->subchannelsByOrigin[$ep->origin] = $sc;
            } else {
                $sc->retired = false;
            }
            $activeOrigins[$ep->origin] = true;
            $newList[] = $sc;
        }

        // Gracefully retire removed endpoints without dropping active streams on them
        foreach ($this->subchannelsByOrigin as $origin => $sc) {
            if (!isset($activeOrigins[$origin])) {
                $sc->retired = true;
                $sc->closeIdleSessions();
                if ($sc->sessions === []) {
                    unset($this->subchannelsByOrigin[$origin]);
                }
            }
        }

        $this->subchannels = $newList;
    }

    private function canSendKeepalive(H2Connection $h2): bool
    {
        return !$this->closed && !$h2->isClosed();
    }

    private function isClosed(): bool
    {
        return $this->closed;
    }

    /**
     * @param AnyMethod<mixed, mixed> $method
     * @return AnyMethod<mixed, mixed>
     */
    private function eraseAnyMethod(AnyMethod $method): AnyMethod
    {
        return $method;
    }

    private function sleepWithDeadlineAndCancel(
        float $delaySecs,
        ?int $deadlineEpochMs,
        ?CancellationToken $token,
    ): void {
        $effectiveDelay = $delaySecs;
        if ($deadlineEpochMs !== null) {
            $remSecs = ($deadlineEpochMs - Timeout::nowEpochMillis()) / 1000.0;
            if ($remSecs <= 0.0) {
                throw new RpcError(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded');
            }
            $effectiveDelay = \min($effectiveDelay, $remSecs);
        }

        /** @var Deferred<null> $d */
        $d = new Deferred();
        $timerId = EventLoop::current()->addTimer($effectiveDelay, static function () use ($d): void {
            $d->resolve(null);
        });
        if ($token !== null) {
            $token->onCancel(static function (string $r) use ($d): void {
                $d->reject(new RpcError(RpcErrorCode::Cancelled, $r));
            });
        }
        try {
            $d->await();
        } finally {
            EventLoop::current()->cancelTimer($timerId);
        }
    }
}
