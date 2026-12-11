<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\AnyMethod;
use SkirClient\Headers;
use SkirClient\Internal\DepthUtils;
use SkirClient\Internal\JsonFormatter;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\ServiceError;
use SkirRpc\Internal\CompressionRegistry;
use SkirRpc\Internal\Deferred;
use SkirRpc\Internal\EndStreamEnvelope;
use SkirRpc\Internal\EventLoop;
use SkirRpc\Internal\FiberQueue;
use SkirRpc\Internal\FrameDecoder;
use SkirRpc\Internal\Framing;
use SkirRpc\Internal\H2Connection;
use SkirRpc\Internal\H2Constants;
use SkirRpc\Internal\H2Stream;
use SkirRpc\Internal\HeaderUtils;
use SkirRpc\Internal\HealthRegistry;
use SkirRpc\Internal\Timeout;
use SkirRpc\Internal\TlsPemManager;

/**
 * Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server built in pure PHP 8.4+
 * using `\Fiber` concurrency and non-blocking `stream_select()`.
 *
 * `RpcServer` is an unconditional wire superset of `SkirClient\Service`:
 * - HTTP/2 (`h2` with TLS/mTLS via ALPN, and cleartext `h2c` prior knowledge via 4-byte `"PRI "` peek)
 * - Browser / Edge `fetch()` streaming over HTTP/1.1 chunked & HTTP/2 via `0x02` End-Of-Stream frames
 * - Unary, response-streaming, request-streaming, and full-duplex bidirectional-streaming RPCs
 * - HTTP/1.1 unary client backward compatibility (`SimpleRpcClient` / `ServiceClient`, `POST` & `GET`) on the same port
 * - Built-in Health Checking (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`),
 *   `?list` Server Reflection, interactive `?studio` Skir Studio UI, `gzip`/`deflate`/custom compression
 *   with zip-bomb protection, deadlines (`skir-timeout`), cooperative cancellation, interceptors,
 *   and graceful `GOAWAY` connection draining.
 *
 * @template AuthMeta = null
 */
final class RpcServer
{
    private readonly string $basePath;
    private readonly CompressionRegistry $compressionRegistry;
    private readonly HealthRegistry $healthRegistry;
    private readonly TlsPemManager $pemManager;

    /**
     * @var array<int, array{
     *   method: AnyMethod<mixed, mixed>,
     *   internal: bool,
     *   streamHandler: \Closure(iterable<int, mixed>, ServerCallContext<AuthMeta>): iterable<int, mixed>
     * }>
     */
    private array $methodsByNumber = [];

    /** @var list<\Closure(ServerInterceptCall<AuthMeta>, \Closure(iterable<int, mixed>): iterable<int, mixed>): iterable<int, mixed>> */
    private array $interceptors = [];

    /** @var resource|null */
    private mixed $listenSocket = null;
    private ?int $acceptWatcherId = null;
    private ?BoundServerAddress $boundAddress = null;

    /** @var array<int, H2Connection> */
    private array $activeH2Connections = [];

    /** @var array<int, resource> */
    private array $activeRawSockets = [];

    private int $inFlightCalls = 0;
    /** @var list<Deferred<null>> */
    private array $drainWaiters = [];

    private bool $shuttingDown = false;
    private bool $stopped = false;

    /**
     * @param string $basePath URL path prefix where RPC endpoints are mounted (e.g. `'/myapi'` or `'/'`). Defaults to `'/'`.
     * @param ?TlsServerOptions $tls Optional TLS / mTLS configuration. When `null`, runs cleartext `h2c` + HTTP/1.1.
     * @param ?\Closure(Headers, ServerCallContext<AuthMeta>): AuthMeta $authExtractor Extracts typed `AuthMeta` from incoming request headers & call context before invoking method handlers. May throw {@see RpcError}.
     * @param list<ServerInterceptor<AuthMeta>|\Closure(ServerInterceptCall<AuthMeta>, \Closure(iterable<int, mixed>): iterable<int, mixed>): iterable<int, mixed>> $interceptors Server-side interceptors executed in registration order around every RPC.
     * @param bool $keepUnrecognizedValues Whether to keep unrecognized values when deserializing requests.
     *
     *   **WARNING:** Only enable this for data from trusted sources. Malicious
     *   actors could inject fields with IDs not yet defined in your schema. If you
     *   preserve this data and later define those IDs in a future schema version,
     *   the injected data could be deserialized as valid fields, leading to
     *   security vulnerabilities or data corruption.
     *
     *   Defaults to `false`.
     * @param bool|\Closure(ServerErrorInfo<AuthMeta>): bool $canSendUnknownErrorMessage Whether unexpected (non-`RpcError`, non-`ServiceError`) error messages may be exposed to clients. Defaults to `false`.
     * @param ?\Closure(ServerErrorInfo<AuthMeta>): void $errorLogger Callback invoked when an error is thrown in a handler.
     * @param int $maxReceiveMessageBytes Maximum inbound uncompressed message size in bytes. Defaults to 4 MiB.
     * @param int $maxSendMessageBytes Maximum outbound uncompressed message size in bytes. Defaults to 4 MiB.
     * @param ?string $responseCompression Preferred server response compression when accepted by client (`'gzip'`, `'deflate'`, `'identity'`, or custom codec name). When `null` (default), defaults to `'identity'` (no response compression).
     * @param int $minCompressionBytes Minimum uncompressed bytes before compressing a response frame. Defaults to `256`.
     * @param list<CompressionCodec> $compressionCodecs Custom compression codecs registered alongside `'gzip'` and `'deflate'`.
     * @param int $maxConcurrentStreams HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` per connection. Defaults to `256`.
     * @param bool $enableHealthService Enables built-in Health Check (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`). Defaults to `true`.
     * @param bool $enableCors Enables permissive CORS headers for browser / `WebStreamingRpcClient` / Skir Studio clients. Defaults to `true`.
     * @param string $studioAppJsUrl Custom URL for the Skir Studio standalone JS bundle.
     *   Only used when `$exposeSchema` is `true` (the default).
     * @param int $maxNestingDepth Maximum allowed container nesting depth when deserializing incoming
     *   request payloads (both Skir binary and JSON). Setting a non-negative limit protects the server
     *   from denial-of-service attacks caused by maliciously crafted, deeply nested payloads. Requests
     *   exceeding this limit are rejected with `InvalidArgument` (framed) or HTTP 400 (HTTP/1.1 unary)
     *   before recursive parsing occurs. Negative values disable the check. Defaults to `128`.
     * @param int $headerReadTimeoutMs Maximum time in milliseconds to receive an HTTP/1.1 request head
     *   or HTTP/2 client connection preface before closing the connection. Defaults to `30_000`.
     * @param int $idleTimeoutMs Maximum time in milliseconds an idle connection (0 active streams) may
     *   remain open with no inbound data before closing cleanly. Defaults to `60_000`.
     * @param int $maxRapidResets Maximum number of client `RST_STREAM` frames allowed within a 10-second
     *   window on an HTTP/2 connection before sending `GOAWAY(ENHANCE_YOUR_CALM)` and closing. When `<= 0`,
     *   defaults to `max($maxConcurrentStreams * 2, 100)`.
     * @param bool $exposeSchema Whether to expose the service's method signatures and schema via the
     *   `?list` reflection endpoint and the `?studio` (or empty query) Skir Studio web UI. Set to `false`
     *   in production if you do not want clients to inspect your service's schema or access Skir Studio.
     *   When `false`, requests to `?list`, `?studio`, or an empty query return HTTP 404. Defaults to `true`.
     */
    public function __construct(
        string $basePath = '/',
        private readonly ?TlsServerOptions $tls = null,
        private readonly ?\Closure $authExtractor = null,
        array $interceptors = [],
        private readonly bool $keepUnrecognizedValues = false,
        private readonly bool|\Closure $canSendUnknownErrorMessage = false,
        private readonly ?\Closure $errorLogger = null,
        private readonly int $maxReceiveMessageBytes = Framing::DEFAULT_MAX_MESSAGE_BYTES,
        private readonly int $maxSendMessageBytes = Framing::DEFAULT_MAX_MESSAGE_BYTES,
        private readonly ?string $responseCompression = null,
        private readonly int $minCompressionBytes = Framing::DEFAULT_MIN_COMPRESSION_BYTES,
        array $compressionCodecs = [],
        private readonly int $maxConcurrentStreams = 256,
        private readonly bool $enableHealthService = true,
        private readonly bool $enableCors = true,
        private readonly string $studioAppJsUrl = 'https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js',
        private readonly int $maxNestingDepth = 128,
        private readonly int $headerReadTimeoutMs = 30_000,
        private readonly int $idleTimeoutMs = 60_000,
        private readonly int $maxRapidResets = 0,
        private readonly bool $exposeSchema = true,
    ) {
        $this->basePath = self::normalizeBasePath($basePath);
        $this->compressionRegistry = new CompressionRegistry($compressionCodecs);
        $this->healthRegistry = new HealthRegistry();
        $this->pemManager = new TlsPemManager();

        foreach ($interceptors as $interceptor) {
            $this->use($interceptor);
        }

        if ($this->enableHealthService) {
            $healthReg = $this->healthRegistry;
            $this->registerMethodInternal(
                Health::checkMethod(),
                internal: true,
                handler: static fn(string $service): string => $healthReg->handleCheck($service),
            );
            $this->registerMethodInternal(
                Health::watchMethod(),
                internal: true,
                handler: static fn(string $service, ServerCallContext $ctx): \Generator => $healthReg->handleWatch($service, $ctx),
            );
        }
    }

    /**
     * Appends a server interceptor at runtime (before or after method registration).
     *
     * @param ServerInterceptor<AuthMeta>|\Closure(ServerInterceptCall<AuthMeta>, \Closure(iterable<int, mixed>): iterable<int, mixed>): iterable<int, mixed> $interceptor
     * @return $this
     */
    public function use(ServerInterceptor|\Closure $interceptor): self
    {
        if ($interceptor instanceof ServerInterceptor) {
            $this->interceptors[] = static fn(ServerInterceptCall $call, \Closure $next): iterable => $interceptor->intercept($call, $next);
        } else {
            $this->interceptors[] = $interceptor;
        }
        return $this;
    }

    /**
     * Updates the serving health status reported by `skir.health.Check` / `Watch` / `/healthz`.
     *
     * @return $this
     */
    public function setHealthStatus(string $service, ServingStatus|string $status): self
    {
        $resolved = $status instanceof ServingStatus
            ? $status
            : (ServingStatus::tryFrom($status) ?? ServingStatus::Unknown);
        $this->healthRegistry->setStatus($service, $resolved);
        return $this;
    }

    /**
     * Registers a unary, response-streaming, request-streaming, or bidirectional-streaming RPC method.
     *
     * Handler signatures by method cardinality:
     * - `Method<Req, Resp>`: `fn (Req $req, ServerCallContext $ctx): Resp`
     * - `ResponseStreamingMethod<Req, Resp>`: `fn (Req $req, ServerCallContext $ctx): iterable<Resp>`
     * - `RequestStreamingMethod<Req, Resp>`: `fn (iterable<Req> $reqs, ServerCallContext $ctx): Resp`
     * - `BidiStreamingMethod<Req, Resp>`: `fn (iterable<Req> $reqs, ServerCallContext $ctx): iterable<Resp>`
     *
     * @template Req
     * @template Resp
     * @param AnyMethod<Req, Resp> $method
     * @return $this
     */
    public function addMethod(AnyMethod $method, callable $handler): self
    {
        if (isset($this->methodsByNumber[$method->number])) {
            throw new \InvalidArgumentException("Method with number {$method->number} already registered");
        }
        /** @var AnyMethod<mixed, mixed> $erased */
        $erased = $method;
        $this->registerMethodInternal($erased, internal: false, handler: $handler);
        return $this;
    }

    /**
     * Static convenience alias for {@see \SkirRpc\usingStreamWriter()}.
     *
     * @template Input
     * @template Resp
     * @param callable(Input, ServerStreamWriter<Resp>, ServerCallContext<AuthMeta>): void $handler
     * @return \Closure(Input, ServerCallContext<AuthMeta>): iterable<int, Resp>
     */
    public static function usingStreamWriter(callable $handler, int $highWaterMark = 16): \Closure
    {
        return usingStreamWriter($handler, $highWaterMark);
    }

    /**
     * Binds the server to `$host:$port` (`$port = 0` chooses an ephemeral port) and starts
     * accepting connections non-blockingly on the cooperative Fiber event loop.
     */
    public function listen(int $port = 0, string $host = '127.0.0.1'): BoundServerAddress
    {
        if ($this->listenSocket !== null) {
            throw new \LogicException('RpcServer is already listening');
        }
        $this->shuttingDown = false;
        $this->stopped = false;

        $ctxOptions = [
            'socket' => [
                'so_reuseport' => false,
                'backlog' => 511,
            ],
        ];

        if ($this->tls !== null) {
            $sslOpts = [
                'local_cert' => $this->pemManager->resolvePathOrPem($this->tls->cert),
                'local_pk' => $this->pemManager->resolvePathOrPem($this->tls->key),
                'alpn_protocols' => 'h2,http/1.1',
                'verify_peer' => $this->tls->requireClientCert,
                'verify_peer_name' => false,
                'allow_self_signed' => $this->tls->ca === null,
                'capture_peer_cert' => true,
                'SNI_enabled' => true,
            ];
            if ($this->tls->ca !== null) {
                $sslOpts['cafile'] = $this->pemManager->resolvePathOrPem($this->tls->ca);
            }
            if ($this->tls->passphrase !== null) {
                $sslOpts['passphrase'] = $this->tls->passphrase;
            }
            $ctxOptions['ssl'] = $sslOpts;
        }

        $context = \stream_context_create($ctxOptions);
        $bindHost = \str_contains($host, ':') && !\str_starts_with($host, '[') ? "[{$host}]" : $host;
        $errno = 0;
        $errstr = '';
        $sock = @\stream_socket_server(
            "tcp://{$bindHost}:{$port}",
            $errno,
            $errstr,
            \STREAM_SERVER_BIND | \STREAM_SERVER_LISTEN,
            $context,
        );
        if ($sock === false) {
            throw new \RuntimeException("Failed to bind RpcServer on {$host}:{$port}: [{$errno}] {$errstr}");
        }
        @\stream_set_blocking($sock, false);
        $this->listenSocket = $sock;

        $boundName = \stream_socket_get_name($sock, false);
        $actualPort = $port;
        $actualHost = $host;
        if (\is_string($boundName)) {
            $lastColon = \strrpos($boundName, ':');
            if ($lastColon !== false) {
                $actualPort = (int) \substr($boundName, $lastColon + 1);
                $rawHost = \substr($boundName, 0, $lastColon);
                $actualHost = \trim($rawHost, '[]');
            }
        }
        if ($actualHost === '0.0.0.0') {
            $actualHost = '127.0.0.1';
        } elseif ($actualHost === '::') {
            $actualHost = '::1';
        }

        $protocol = $this->tls !== null ? 'https' : 'http';
        $urlHost = \str_contains($actualHost, ':') ? "[{$actualHost}]" : $actualHost;
        $pathSuffix = $this->basePath === '/' ? '/' : $this->basePath;
        $url = "{$protocol}://{$urlHost}:{$actualPort}{$pathSuffix}";

        $bound = new BoundServerAddress(
            host: $actualHost,
            port: $actualPort,
            basePath: $this->basePath,
            protocol: $protocol,
            url: $url,
        );
        $this->boundAddress = $bound;

        $this->acceptWatcherId = EventLoop::current()->onReadable($sock, function (): void {
            $this->acceptPendingConnections();
        });

        return $bound;
    }

    public function address(): ?BoundServerAddress
    {
        return $this->boundAddress;
    }

    /**
     * Drives one iteration of the cooperative event loop (non-blocking).
     */
    public function tick(float $timeoutSecs = 0.01): void
    {
        EventLoop::current()->tick($timeoutSecs);
    }

    /**
     * Runs the standalone server event loop until {@see shutdown()} completes.
     */
    public function serve(): void
    {
        if ($this->listenSocket === null) {
            throw new \LogicException('Call listen() before serve()');
        }
        $loop = EventLoop::current();
        while (!$this->stopped) {
            $loop->tick(0.05);
        }
    }

    /**
     * Initiates graceful `GOAWAY` connection draining, waits up to `$gracePeriodSecs`
     * for in-flight RPCs to finish, and closes all remaining sockets.
     */
    public function shutdown(float $gracePeriodSecs = 5.0): void
    {
        if ($this->shuttingDown) {
            return;
        }
        $this->shuttingDown = true;
        $this->healthRegistry->setStatus('', ServingStatus::NotServing);

        $loop = EventLoop::current();
        if ($this->acceptWatcherId !== null) {
            $loop->removeWatcher($this->acceptWatcherId);
            $this->acceptWatcherId = null;
        }
        if (\is_resource($this->listenSocket)) {
            $loop->removeAllForStream($this->listenSocket);
            @\fclose($this->listenSocket);
        }
        $this->listenSocket = null;

        // Send HTTP/2 GOAWAY(NO_ERROR) on all active HTTP/2 sessions
        foreach ($this->activeH2Connections as $h2) {
            $h2->sendGoaway(H2Constants::NO_ERROR);
        }

        if ($this->inFlightCalls > 0 && $gracePeriodSecs > 0.0) {
            /** @var Deferred<null> $drain */
            $drain = new Deferred();
            $this->drainWaiters[] = $drain;
            $timerId = $loop->addTimer($gracePeriodSecs, static function () use ($drain): void {
                $drain->resolve(null);
            });
            try {
                $drain->await();
            } finally {
                $loop->cancelTimer($timerId);
            }
        }

        foreach ($this->activeH2Connections as $h2) {
            $h2->close(sendGoaway: false);
        }
        $this->activeH2Connections = [];

        foreach ($this->activeRawSockets as $sid => $sock) {
            if (\is_resource($sock)) {
                $loop->removeAllForStream($sock);
                @\fclose($sock);
            }
            unset($this->activeRawSockets[$sid]);
        }

        $this->pemManager->cleanup();
        $this->stopped = true;
    }

    private function acceptPendingConnections(): void
    {
        if ($this->shuttingDown || !\is_resource($this->listenSocket)) {
            return;
        }

        while (\is_resource($this->listenSocket)) {
            $peerName = '';
            $conn = @\stream_socket_accept($this->listenSocket, 0, $peerName);
            if ($conn === false) {
                break;
            }
            @\stream_set_blocking($conn, false);
            $sid = \get_resource_id($conn);
            $this->activeRawSockets[$sid] = $conn;

            EventLoop::current()->spawn(function () use ($conn, $sid, $peerName): void {
                $this->handleAcceptedConnection($conn, $sid, (string) $peerName);
            });
        }
    }

    /**
     * @param resource $conn
     */
    private function handleAcceptedConnection(mixed $conn, int $sid, string $peerName): void
    {
        $loop = EventLoop::current();
        $tlsPeerCert = null;
        $negotiatedAlpn = null;

        if ($this->tls !== null) {
            $cryptoMethod = \STREAM_CRYPTO_METHOD_TLSv1_2_SERVER | \STREAM_CRYPTO_METHOD_TLSv1_3_SERVER;
            $handshakeTimeout = $this->headerReadTimeoutMs > 0 ? ($this->headerReadTimeoutMs / 1000.0) : 10.0;
            $deadline = \microtime(true) + $handshakeTimeout;
            while (true) {
                if ($this->shuttingDown || !\is_resource($conn)) {
                    $this->closeRawSocket($sid, $conn);
                    return;
                }
                $res = @\stream_socket_enable_crypto($conn, true, $cryptoMethod);
                if ($res === true) {
                    break;
                }
                $remaining = $deadline - \microtime(true);
                if ($res === false || $remaining <= 0.0) {
                    $this->closeRawSocket($sid, $conn);
                    return;
                }
                // $res === 0: SSL_ERROR_WANT_READ / WANT_WRITE
                $loop->waitForReadable($conn, \min(0.05, $remaining));
            }

            $meta = \stream_get_meta_data($conn);
            $cryptoMeta = $meta['crypto'] ?? null;
            if (\is_array($cryptoMeta) && isset($cryptoMeta['alpn_protocol'])) {
                $negotiatedAlpn = $cryptoMeta['alpn_protocol'];
            }
            $ctxOpts = \stream_context_get_options($conn);
            if (isset($ctxOpts['ssl']) && \is_array($ctxOpts['ssl']) && isset($ctxOpts['ssl']['peer_certificate'])) {
                $certObj = $ctxOpts['ssl']['peer_certificate'];
                if ($certObj instanceof \OpenSSLCertificate) {
                    $parsed = @\openssl_x509_parse($certObj);
                    if (\is_array($parsed)) {
                        /** @var array<string, mixed> $parsed */
                        $tlsPeerCert = $parsed;
                    }
                }
            }
        }

        if ($negotiatedAlpn === 'h2') {
            $this->startH2ServerSession($conn, $sid, '', $peerName, $tlsPeerCert);
            return;
        }
        if ($negotiatedAlpn === 'http/1.1') {
            $this->handleHttp1Connection($conn, $sid, '', $peerName, $tlsPeerCert);
            return;
        }

        // Cleartext (or TLS without ALPN): peek first 4 bytes to demultiplex h2c ("PRI ") vs HTTP/1.1
        $initial = '';
        $peekTimeout = $this->headerReadTimeoutMs > 0 ? ($this->headerReadTimeoutMs / 1000.0) : 10.0;
        $peekDeadline = \microtime(true) + $peekTimeout;
        while (\strlen($initial) < 4) {
            if ($this->shuttingDown || !\is_resource($conn)) {
                $this->closeRawSocket($sid, $conn);
                return;
            }
            $chunk = @\fread($conn, 4 - \strlen($initial));
            if ($chunk !== false && $chunk !== '') {
                $initial .= $chunk;
                if (\strlen($initial) < 4 && \strncmp($initial, 'PRI ', \strlen($initial)) !== 0) {
                    // Already diverged from "PRI " (e.g. "GET" or "POS"), route immediately to HTTP/1.1!
                    break;
                }
                continue;
            }
            $remaining = $peekDeadline - \microtime(true);
            if (@\feof($conn) || $remaining <= 0.0) {
                $this->closeRawSocket($sid, $conn);
                return;
            }
            $loop->waitForReadable($conn, \min(0.25, $remaining));
        }

        if ($initial === 'PRI ') {
            $this->startH2ServerSession($conn, $sid, $initial, $peerName, $tlsPeerCert);
        } else {
            $this->handleHttp1Connection($conn, $sid, $initial, $peerName, $tlsPeerCert);
        }
    }

    /**
     * @param resource $conn
     * @param ?array<string, mixed> $tlsPeerCert
     */
    private function startH2ServerSession(
        mixed $conn,
        int $sid,
        string $initialBytes,
        string $peerName,
        ?array $tlsPeerCert,
    ): void {
        unset($this->activeRawSockets[$sid]);
        $h2 = new H2Connection(
            socket: $conn,
            isServer: true,
            localMaxConcurrentStreams: $this->maxConcurrentStreams,
            initialReadBytes: $initialBytes,
            peerAddress: $peerName,
            tlsPeerCertificate: $tlsPeerCert,
            onServerStream: function (H2Stream $stream): void {
                $this->handleH2Stream($stream);
            },
            onClose: function () use ($sid): void {
                unset($this->activeH2Connections[$sid]);
            },
            maxRapidResets: $this->maxRapidResets,
            headerReadTimeoutMs: $this->headerReadTimeoutMs,
            idleTimeoutMs: $this->idleTimeoutMs,
        );
        $this->activeH2Connections[$sid] = $h2;
        $h2->start();
    }

    private function handleH2Stream(H2Stream $stream): void
    {
        $pseudoMethod = '';
        $pseudoPath = '/';
        $pseudoAuthority = '';
        $contentType = null;
        $contentLength = null;
        $skirEncoding = null;
        $skirAcceptEncoding = null;
        $skirTimeout = null;
        $acRequestHeaders = null;

        foreach ($stream->initialHeaders as [$k, $v]) {
            switch ($k) {
                case ':method':
                    $pseudoMethod = \strtoupper($v);
                    break;
                case ':path':
                    $pseudoPath = $v;
                    break;
                case ':authority':
                case 'host':
                    if ($pseudoAuthority === '') {
                        $pseudoAuthority = $v;
                    }
                    break;
                case 'content-type':
                    $contentType = $v;
                    break;
                case 'content-length':
                    $contentLength = self::tryParseExactInt(\trim($v));
                    break;
                case 'skir-encoding':
                    $skirEncoding = $v;
                    break;
                case 'skir-accept-encoding':
                    $skirAcceptEncoding = $v;
                    break;
                case 'skir-timeout':
                    $skirTimeout = $v;
                    break;
                case 'access-control-request-headers':
                    $acRequestHeaders = $v;
                    break;
            }
        }

        [$pathOnly, $queryString] = self::splitPathAndQuery($pseudoPath);

        // 1. CORS OPTIONS preflight
        if ($this->enableCors && $pseudoMethod === 'OPTIONS') {
            $hdrs = [[':status', '204']];
            foreach ($this->corsHeaders($acRequestHeaders) as $pair) {
                $hdrs[] = $pair;
            }
            $stream->sendHeaders($hdrs, endStream: true);
            return;
        }

        // 2. GET /healthz
        if ($this->enableHealthService && $pseudoMethod === 'GET' && $this->isHealthzPath($pathOnly)) {
            [$status, $body] = $this->evaluateHealthz($queryString);
            $hdrs = [
                [':status', (string) $status],
                ['content-type', 'text/plain; charset=utf-8'],
                ['content-length', (string) \strlen($body)],
            ];
            if ($this->enableCors) {
                foreach ($this->corsResponseHeaders() as $pair) {
                    $hdrs[] = $pair;
                }
            }
            $stream->sendHeaders($hdrs, endStream: false);
            $stream->writeData($body, endStream: true);
            return;
        }

        // 3. Framed SkirRPC stream (`POST {basePath}/{Method}:{Number}` + `content-type: application/skir`)
        if ($pseudoMethod === 'POST' && Framing::isFramedContentType($contentType)) {
            $methodSegment = $this->extractFramedMethodSegment($pathOnly);
            if ($methodSegment === null) {
                $this->sendH2ImmediateFramedError($stream, RpcErrorCode::Unimplemented, "Invalid RPC path: {$pathOnly}");
                return;
            }

            $registered = $this->resolveFramedMethod($methodSegment);
            if ($registered === null) {
                $this->sendH2ImmediateFramedError($stream, RpcErrorCode::Unimplemented, "Method not found: {$methodSegment}");
                return;
            }

            $reqCodec = $this->compressionRegistry->identity();
            if ($skirEncoding !== null && \trim($skirEncoding) !== '' && \strtolower(\trim($skirEncoding)) !== 'identity') {
                $foundCodec = $this->compressionRegistry->get($skirEncoding);
                if ($foundCodec === null) {
                    $this->sendH2ImmediateFramedError($stream, RpcErrorCode::Unimplemented, "Unsupported skir-encoding: {$skirEncoding}");
                    return;
                }
                $reqCodec = $foundCodec;
            }

            $respCodec = $this->compressionRegistry->negotiateResponseCodec(
                $this->responseCompression,
                $skirAcceptEncoding,
            );

            $headersFlushed = false;
            /** @var bool $endStreamSent */
            $endStreamSent = false;

            $userReqHeaders = HeaderUtils::userHeadersFromPairs($stream->initialHeaders);
            $timeoutMs = Timeout::parseTimeoutHeaderMs($skirTimeout);
            $deadlineEpochMs = $timeoutMs !== null ? (Timeout::nowEpochMillis() + $timeoutMs) : null;

            /** @var ?ServerCallContext<AuthMeta> $ctxRef */
            $ctxRef = null;
            $flushFn = function () use ($stream, $respCodec, &$headersFlushed, &$ctxRef): void {
                if ($headersFlushed || $stream->isClosed()) {
                    return;
                }
                $headersFlushed = true;
                $hdrs = [
                    [':status', '200'],
                    ['content-type', Framing::CONTENT_TYPE_SKIR],
                ];
                if ($respCodec->name() !== 'identity') {
                    $hdrs[] = ['skir-encoding', $respCodec->name()];
                }
                $acceptEnc = $this->compressionRegistry->acceptEncodingHeader();
                if ($acceptEnc !== '') {
                    $hdrs[] = ['skir-accept-encoding', $acceptEnc];
                }
                if ($this->enableCors) {
                    foreach ($this->corsResponseHeaders() as $pair) {
                        $hdrs[] = $pair;
                    }
                }
                if ($ctxRef !== null) {
                    foreach (HeaderUtils::userHeadersToOutgoingPairs($ctxRef->responseHeaders) as $pair) {
                        $hdrs[] = $pair;
                    }
                }
                $stream->sendHeaders($hdrs, endStream: false);
            };

            /** @var ServerCallContext<AuthMeta> $ctx */
            $ctx = new ServerCallContext(
                method: $registered['method'],
                requestHeaders: $userReqHeaders,
                deadlineEpochMs: $deadlineEpochMs,
                peer: $stream->connection->peerAddress,
                authority: $pseudoAuthority,
                protocol: 'framed',
                tlsPeerCertificate: $stream->connection->tlsPeerCertificate,
                flushHeadersFn: $flushFn,
            );
            $ctxRef = $ctx;

            /** @var FiberQueue<string> $rawPayloadQueue */
            $rawPayloadQueue = new FiberQueue(
                highWaterMark: 16,
                onPause: static fn() => $stream->setInboundPaused(true),
                onResume: static fn() => $stream->setInboundPaused(false),
            );
            $decoder = new FrameDecoder($this->maxReceiveMessageBytes, $reqCodec);

            $stream->attachCallbacks(
                onHeaders: null,
                onData: static function (string $chunk) use ($decoder, $rawPayloadQueue): void {
                    try {
                        foreach ($decoder->push($chunk) as $frame) {
                            if (!$frame->isEndStream) {
                                $rawPayloadQueue->push($frame->payload);
                            }
                        }
                    } catch (\Throwable $e) {
                        $rawPayloadQueue->abort($e);
                    }
                },
                onEnd: static function () use ($decoder, $rawPayloadQueue): void {
                    try {
                        $decoder->finish();
                        $rawPayloadQueue->close();
                    } catch (\Throwable $e) {
                        $rawPayloadQueue->abort($e);
                    }
                },
                onReset: static function (int $code) use ($ctx, $rawPayloadQueue): void {
                    $err = new RpcError(RpcErrorCode::Cancelled, "Client reset HTTP/2 stream (code={$code})");
                    $ctx->triggerCancel($err);
                    $rawPayloadQueue->abort($err);
                },
                onConnectionError: static function (\Throwable $err) use ($ctx, $rawPayloadQueue): void {
                    $ctx->triggerCancel($err);
                    $rawPayloadQueue->abort($err);
                },
            );

            $this->executeFramedCall(
                registered: $registered,
                ctx: $ctx,
                rawPayloadQueue: $rawPayloadQueue,
                respCodec: $respCodec,
                flushHeadersFn: $flushFn,
                writeFrameFn: static function (string $frame, bool $end) use ($stream, &$endStreamSent): void {
                    if ($endStreamSent || $stream->isClosed()) {
                        return;
                    }
                    if ($end) {
                        $endStreamSent = true;
                    }
                    $stream->writeData($frame, endStream: $end);
                },
                isStreamClosedFn: static fn(): bool => $endStreamSent || $stream->isClosed(),
            );
            return;
        }

        // 4. Simple Unary Protocol over HTTP/2 (`GET` / `POST` on `{basePath}`)
        if (($pseudoMethod === 'GET' || $pseudoMethod === 'POST') && $this->isBasePath($pathOnly)) {
            $body = '';
            if ($pseudoMethod === 'GET') {
                $body = \rawurldecode($queryString);
            } else {
                $maxBytes = $this->maxReceiveMessageBytes;
                if ($contentLength !== null && $contentLength > $maxBytes) {
                    $this->sendH2SimpleTextResponse($stream, 413, 'Payload Too Large');
                    return;
                }
                /** @var Deferred<string> $bodyDeferred */
                $bodyDeferred = new Deferred();
                $acc = '';
                $stream->attachCallbacks(
                    onHeaders: null,
                    onData: static function (string $chunk) use (&$acc, $maxBytes, $bodyDeferred): void {
                        if (\strlen($acc) + \strlen($chunk) > $maxBytes) {
                            $bodyDeferred->reject(new RpcError(RpcErrorCode::ResourceExhausted, 'Payload Too Large'));
                            return;
                        }
                        $acc .= $chunk;
                    },
                    onEnd: static function () use (&$acc, $bodyDeferred): void {
                        $bodyDeferred->resolve($acc);
                    },
                    onReset: static function () use ($bodyDeferred): void {
                        $bodyDeferred->reject(new RpcError(RpcErrorCode::Cancelled, 'Stream reset'));
                    },
                );
                try {
                    $body = $bodyDeferred->await();
                } catch (\Throwable $e) {
                    if ($e instanceof RpcError && $e->errorCode === RpcErrorCode::ResourceExhausted && !$stream->isClosed()) {
                        $this->sendH2SimpleTextResponse($stream, 413, 'Payload Too Large');
                    }
                    return;
                }
            }

            $userReqHeaders = HeaderUtils::userHeadersFromPairs($stream->initialHeaders);
            $simpleResult = $this->executeSimpleUnaryRequest(
                requestBody: $body,
                requestHeaders: $userReqHeaders,
                skirTimeout: $skirTimeout,
                peer: $stream->connection->peerAddress,
                authority: $pseudoAuthority,
                tlsPeerCertificate: $stream->connection->tlsPeerCertificate,
            );
            [$statusCode, $respContentType, $respBody, $extraHeaders] = $simpleResult;
            $errorDetail = $simpleResult[4] ?? '';
            if ($stream->isClosed()) {
                return;
            }
            $hdrs = [
                [':status', (string) $statusCode],
                ['content-type', $respContentType],
                ['content-length', (string) \strlen($respBody)],
            ];
            if ($this->enableCors) {
                foreach ($this->corsResponseHeaders() as $pair) {
                    $hdrs[] = $pair;
                }
            }
            if ($errorDetail !== '') {
                $hdrs[] = ['skir-detail', HeaderUtils::encodeStatusMessage($errorDetail)];
            }
            foreach (HeaderUtils::userHeadersToOutgoingPairs($extraHeaders) as $pair) {
                $hdrs[] = $pair;
            }
            $stream->sendHeaders($hdrs, endStream: false);
            $stream->writeData($respBody, endStream: true);
            return;
        }

        // Fallback 404
        $notFoundBody = "Not Found: {$pathOnly}";
        $hdrs = [
            [':status', '404'],
            ['content-type', 'text/plain; charset=utf-8'],
            ['content-length', (string) \strlen($notFoundBody)],
        ];
        if ($this->enableCors) {
            foreach ($this->corsResponseHeaders() as $pair) {
                $hdrs[] = $pair;
            }
        }
        $stream->sendHeaders($hdrs, endStream: false);
        $stream->writeData($notFoundBody, endStream: true);
    }

    /**
     * Handles an HTTP/1.1 connection (keep-alive loop supporting CORS, `/healthz`,
     * Simple `GET`/`POST`/`?list`/`?studio`, and chunked `application/skir` streaming).
     *
     * @param resource $conn
     * @param ?array<string, mixed> $tlsPeerCert
     */
    private function handleHttp1Connection(
        mixed $conn,
        int $sid,
        string $initialBuffer,
        string $peerName,
        ?array $tlsPeerCert,
    ): void {
        $loop = EventLoop::current();
        $buffer = $initialBuffer;
        $requestsHandled = 0;

        try {
            while (!$this->isShuttingDown() && \is_resource($conn)) {
                // On subsequent keep-alive requests with empty buffer, enforce idle timeout waiting for first byte
                if ($requestsHandled > 0 && $buffer === '') {
                    $idleSecs = $this->idleTimeoutMs > 0 ? ($this->idleTimeoutMs / 1000.0) : null;
                    $idleDeadline = $idleSecs !== null ? (\microtime(true) + $idleSecs) : null;
                    while (true) {
                        if (!\is_resource($conn)) {
                            return;
                        }
                        $chunk = @\fread($conn, 16_384);
                        if ($chunk !== false && $chunk !== '') {
                            $buffer .= $chunk;
                            break;
                        }
                        if (@\feof($conn)) {
                            return;
                        }
                        $waitSecs = null;
                        if ($idleDeadline !== null) {
                            $remaining = $idleDeadline - \microtime(true);
                            if ($remaining <= 0.0) {
                                return;
                            }
                            $waitSecs = \min(0.25, $remaining);
                        }
                        if (!$loop->waitForReadable($conn, $waitSecs) && $idleDeadline !== null && \microtime(true) >= $idleDeadline) {
                            return;
                        }
                    }
                }

                // Enforce total header-read timeout and 64 KiB header block cap
                $headerDeadline = $this->headerReadTimeoutMs > 0
                    ? (\microtime(true) + ($this->headerReadTimeoutMs / 1000.0))
                    : null;
                while (!\str_contains($buffer, "\r\n\r\n")) {
                    if (\strlen($buffer) > 65_536) {
                        $this->writeHttp1SimpleResponse($conn, 431, 'text/plain; charset=utf-8', 'Request Header Fields Too Large', new Headers(), true);
                        return;
                    }
                    if (!\is_resource($conn)) {
                        return;
                    }
                    $chunk = @\fread($conn, 16_384);
                    if ($chunk !== false && $chunk !== '') {
                        $buffer .= $chunk;
                        if (\strlen($buffer) > 65_536) {
                            $this->writeHttp1SimpleResponse($conn, 431, 'text/plain; charset=utf-8', 'Request Header Fields Too Large', new Headers(), true);
                            return;
                        }
                        continue;
                    }
                    if (@\feof($conn)) {
                        return;
                    }
                    $waitSecs = 15.0;
                    if ($headerDeadline !== null) {
                        $remaining = $headerDeadline - \microtime(true);
                        if ($remaining <= 0.0) {
                            return;
                        }
                        $waitSecs = \min(0.25, $remaining);
                    }
                    if (!$loop->waitForReadable($conn, $waitSecs) && ($headerDeadline === null || \microtime(true) >= $headerDeadline)) {
                        return;
                    }
                }
                $requestsHandled++;

                $sepPos = \strpos($buffer, "\r\n\r\n");
                \assert($sepPos !== false);
                $rawHead = \substr($buffer, 0, $sepPos);
                $buffer = \substr($buffer, $sepPos + 4);

                $lines = \explode("\r\n", $rawHead);
                $reqLineParts = \explode(' ', $lines[0], 3);
                if (\count($reqLineParts) < 2) {
                    $this->writeHttp1SimpleResponse($conn, 400, 'text/plain; charset=utf-8', 'Bad Request', new Headers(), true);
                    return;
                }
                $httpMethod = \strtoupper(\trim($reqLineParts[0]));
                $target = \trim($reqLineParts[1]);
                $httpVer = $reqLineParts[2] ?? 'HTTP/1.1';

                $headerPairs = [];
                $contentType = null;
                $contentLength = null;
                $isChunked = false;
                $connectionHeader = '';
                $authority = '';
                $skirEncoding = null;
                $skirAcceptEncoding = null;
                $skirTimeout = null;
                $acRequestHeaders = null;

                foreach (\array_slice($lines, 1) as $line) {
                    $colon = \strpos($line, ':');
                    if ($colon === false) {
                        continue;
                    }
                    $k = \strtolower(\trim(\substr($line, 0, $colon)));
                    $v = \trim(\substr($line, $colon + 1));
                    $headerPairs[] = [$k, $v];
                    switch ($k) {
                        case 'content-type':
                            $contentType = $v;
                            break;
                        case 'content-length':
                            $parsedCl = self::tryParseExactInt($v);
                            if ($parsedCl !== null && $parsedCl >= 0) {
                                $contentLength = $parsedCl;
                            }
                            break;
                        case 'transfer-encoding':
                            if (\stripos($v, 'chunked') !== false) {
                                $isChunked = true;
                            }
                            break;
                        case 'connection':
                            $connectionHeader = \strtolower($v);
                            break;
                        case 'host':
                            $authority = $v;
                            break;
                        case 'skir-encoding':
                            $skirEncoding = $v;
                            break;
                        case 'skir-accept-encoding':
                            $skirAcceptEncoding = $v;
                            break;
                        case 'skir-timeout':
                            $skirTimeout = $v;
                            break;
                        case 'access-control-request-headers':
                            $acRequestHeaders = $v;
                            break;
                    }
                }

                $closeAfter = \str_contains($connectionHeader, 'close')
                    || ($httpVer === 'HTTP/1.0' && !\str_contains($connectionHeader, 'keep-alive'));

                [$pathOnly, $queryString] = self::splitPathAndQuery($target);

                // 1. CORS OPTIONS preflight
                if ($this->enableCors && $httpMethod === 'OPTIONS') {
                    $corsHdrs = $this->corsHeaders($acRequestHeaders);
                    $rawResp = "HTTP/1.1 204 No Content\r\n";
                    foreach ($corsHdrs as [$ck, $cv]) {
                        $rawResp .= "{$ck}: {$cv}\r\n";
                    }
                    $rawResp .= 'Connection: ' . ($closeAfter ? 'close' : 'keep-alive') . "\r\n\r\n";
                    $this->writeAllToSocket($conn, $rawResp);
                    if ($closeAfter) {
                        return;
                    }
                    continue;
                }

                // 2. GET /healthz
                if ($this->enableHealthService && $httpMethod === 'GET' && $this->isHealthzPath($pathOnly)) {
                    [$status, $hBody] = $this->evaluateHealthz($queryString);
                    $this->writeHttp1SimpleResponse($conn, $status, 'text/plain; charset=utf-8', $hBody, new Headers(), $closeAfter);
                    if ($closeAfter) {
                        return;
                    }
                    continue;
                }

                // 3. Framed SkirRPC over HTTP/1.1 (`WebStreamingRpcClient` / chunked response)
                if ($httpMethod === 'POST' && Framing::isFramedContentType($contentType)) {
                    $framedMax = $this->maxReceiveMessageBytes * 4 + 65_536;
                    if ($contentLength !== null && $contentLength > $framedMax) {
                        $this->writeHttp1SimpleResponse($conn, 413, 'text/plain; charset=utf-8', 'Payload Too Large', new Headers(), true);
                        return;
                    }
                    $bodyRes = $this->readHttp1RequestBody($conn, $buffer, $contentLength, $isChunked, $framedMax);
                    if ($bodyRes['tooLarge']) {
                        $this->writeHttp1SimpleResponse($conn, 413, 'text/plain; charset=utf-8', 'Payload Too Large', new Headers(), true);
                        return;
                    }
                    if (!$bodyRes['ok']) {
                        return;
                    }
                    $reqBodyBytes = $bodyRes['body'];

                    $methodSegment = $this->extractFramedMethodSegment($pathOnly);
                    if ($methodSegment === null) {
                        $this->writeHttp1ImmediateFramedError($conn, RpcErrorCode::Unimplemented, "Invalid RPC path: {$pathOnly}", $closeAfter);
                        if ($closeAfter) {
                            return;
                        }
                        continue;
                    }
                    $registered = $this->resolveFramedMethod($methodSegment);
                    if ($registered === null) {
                        $this->writeHttp1ImmediateFramedError($conn, RpcErrorCode::Unimplemented, "Method not found: {$methodSegment}", $closeAfter);
                        if ($closeAfter) {
                            return;
                        }
                        continue;
                    }

                    $reqCodec = $this->compressionRegistry->identity();
                    if ($skirEncoding !== null && \trim($skirEncoding) !== '' && \strtolower(\trim($skirEncoding)) !== 'identity') {
                        $foundCodec = $this->compressionRegistry->get($skirEncoding);
                        if ($foundCodec === null) {
                            $this->writeHttp1ImmediateFramedError($conn, RpcErrorCode::Unimplemented, "Unsupported skir-encoding: {$skirEncoding}", $closeAfter);
                            if ($closeAfter) {
                                return;
                            }
                            continue;
                        }
                        $reqCodec = $foundCodec;
                    }

                    $respCodec = $this->compressionRegistry->negotiateResponseCodec(
                        $this->responseCompression,
                        $skirAcceptEncoding,
                    );

                    $userReqHeaders = HeaderUtils::userHeadersFromPairs($headerPairs);
                    $timeoutMs = Timeout::parseTimeoutHeaderMs($skirTimeout);
                    $deadlineEpochMs = $timeoutMs !== null ? (Timeout::nowEpochMillis() + $timeoutMs) : null;

                    $headersFlushed = false;
                    /** @var bool $endStreamSent */
                    $endStreamSent = false;
                    /** @var ?ServerCallContext<AuthMeta> $ctxRef */
                    $ctxRef = null;

                    $flushFn = function () use ($conn, $respCodec, $closeAfter, &$headersFlushed, &$ctxRef): void {
                        if ($headersFlushed || !\is_resource($conn)) {
                            return;
                        }
                        $headersFlushed = true;
                        $head = "HTTP/1.1 200 OK\r\n"
                            . 'content-type: ' . Framing::CONTENT_TYPE_SKIR . "\r\n"
                            . "transfer-encoding: chunked\r\n"
                            . 'connection: ' . ($closeAfter ? 'close' : 'keep-alive') . "\r\n";
                        if ($respCodec->name() !== 'identity') {
                            $head .= 'skir-encoding: ' . $respCodec->name() . "\r\n";
                        }
                        $acceptEnc = $this->compressionRegistry->acceptEncodingHeader();
                        if ($acceptEnc !== '') {
                            $head .= "skir-accept-encoding: {$acceptEnc}\r\n";
                        }
                        if ($this->enableCors) {
                            foreach ($this->corsResponseHeaders() as [$ck, $cv]) {
                                $head .= "{$ck}: {$cv}\r\n";
                            }
                        }
                        if ($ctxRef !== null) {
                            foreach (HeaderUtils::userHeadersToOutgoingPairs($ctxRef->responseHeaders) as [$uk, $uv]) {
                                $head .= "{$uk}: {$uv}\r\n";
                            }
                        }
                        $head .= "\r\n";
                        $this->writeAllToSocket($conn, $head);
                    };

                    /** @var ServerCallContext<AuthMeta> $ctx */
                    $ctx = new ServerCallContext(
                        method: $registered['method'],
                        requestHeaders: $userReqHeaders,
                        deadlineEpochMs: $deadlineEpochMs,
                        peer: $peerName,
                        authority: $authority,
                        protocol: 'framed',
                        tlsPeerCertificate: $tlsPeerCert,
                        flushHeadersFn: $flushFn,
                    );
                    $ctxRef = $ctx;

                    /** @var FiberQueue<string> $rawPayloadQueue */
                    $rawPayloadQueue = new FiberQueue(16);
                    $decoder = new FrameDecoder($this->maxReceiveMessageBytes, $reqCodec);
                    try {
                        foreach ($decoder->push($reqBodyBytes) as $frame) {
                            if (!$frame->isEndStream) {
                                $rawPayloadQueue->push($frame->payload);
                            }
                        }
                        $decoder->finish();
                        $rawPayloadQueue->close();
                    } catch (\Throwable $e) {
                        $rawPayloadQueue->abort($e);
                    }

                    // Detect client TCP disconnect during long HTTP/1.1 response stream
                    $disconnectWatcherId = $loop->onReadable($conn, static function () use ($conn, $ctx): void {
                        if (!\is_resource($conn) || @\feof($conn)) {
                            $ctx->triggerCancel(new RpcError(RpcErrorCode::Cancelled, 'HTTP/1.1 client disconnected'));
                        } else {
                            $probe = @\fread($conn, 1);
                            if (($probe === '' || $probe === false) && @\feof($conn)) {
                                $ctx->triggerCancel(new RpcError(RpcErrorCode::Cancelled, 'HTTP/1.1 client disconnected'));
                            }
                        }
                    });

                    try {
                        $this->executeFramedCall(
                            registered: $registered,
                            ctx: $ctx,
                            rawPayloadQueue: $rawPayloadQueue,
                            respCodec: $respCodec,
                            flushHeadersFn: $flushFn,
                            writeFrameFn: function (string $frame, bool $end) use ($conn, &$endStreamSent): void {
                                if ($endStreamSent || !\is_resource($conn)) {
                                    return;
                                }
                                $chunk = '';
                                if ($frame !== '') {
                                    $chunk .= \dechex(\strlen($frame)) . "\r\n" . $frame . "\r\n";
                                }
                                if ($end) {
                                    $endStreamSent = true;
                                    $chunk .= "0\r\n\r\n";
                                }
                                if ($chunk !== '' && !$this->writeAllToSocket($conn, $chunk)) {
                                    throw new RpcError(RpcErrorCode::Cancelled, 'HTTP/1.1 socket write failed');
                                }
                            },
                            isStreamClosedFn: static fn(): bool => $endStreamSent || !\is_resource($conn),
                        );
                    } finally {
                        $loop->removeWatcher($disconnectWatcherId);
                    }

                    if ($closeAfter || $ctx->isCancelled()) {
                        return;
                    }
                    continue;
                }

                // 4. Simple HTTP/1.1 Unary Protocol (`GET` / `POST` on `{basePath}`)
                $reqBodyBytes = '';
                if ($httpMethod === 'POST') {
                    if ($contentLength !== null && $contentLength > $this->maxReceiveMessageBytes) {
                        $this->writeHttp1SimpleResponse($conn, 413, 'text/plain; charset=utf-8', 'Payload Too Large', new Headers(), true);
                        return;
                    }
                    $bodyRes = $this->readHttp1RequestBody($conn, $buffer, $contentLength ?? 0, $isChunked, $this->maxReceiveMessageBytes);
                    if ($bodyRes['tooLarge']) {
                        $this->writeHttp1SimpleResponse($conn, 413, 'text/plain; charset=utf-8', 'Payload Too Large', new Headers(), true);
                        return;
                    }
                    if (!$bodyRes['ok']) {
                        return;
                    }
                    $reqBodyBytes = $bodyRes['body'];
                } else {
                    $reqBodyBytes = \rawurldecode($queryString);
                }

                if (($httpMethod === 'GET' || $httpMethod === 'POST') && $this->isBasePath($pathOnly)) {
                    $userReqHeaders = HeaderUtils::userHeadersFromPairs($headerPairs);
                    $simpleResult = $this->executeSimpleUnaryRequest(
                        requestBody: $reqBodyBytes,
                        requestHeaders: $userReqHeaders,
                        skirTimeout: $skirTimeout,
                        peer: $peerName,
                        authority: $authority,
                        tlsPeerCertificate: $tlsPeerCert,
                    );
                    [$statusCode, $respContentType, $respBody, $extraHeaders] = $simpleResult;
                    $errorDetail = $simpleResult[4] ?? '';
                    $this->writeHttp1SimpleResponse($conn, $statusCode, $respContentType, $respBody, $extraHeaders, $closeAfter, $errorDetail);
                    if ($closeAfter) {
                        return;
                    }
                    continue;
                }

                $this->writeHttp1SimpleResponse($conn, 404, 'text/plain; charset=utf-8', "Not Found: {$pathOnly}", new Headers(), $closeAfter);
                if ($closeAfter) {
                    return;
                }
            }
        } finally {
            $this->closeRawSocket($sid, $conn);
        }
    }

    /**
     * Core execution pipeline shared by HTTP/2 and HTTP/1.1 `application/skir` framed streams.
     *
     * @param array{
     *   method: AnyMethod<mixed, mixed>,
     *   internal: bool,
     *   streamHandler: \Closure(iterable<int, mixed>, ServerCallContext<AuthMeta>): iterable<int, mixed>
     * } $registered
     * @param ServerCallContext<AuthMeta> $ctx
     * @param FiberQueue<string> $rawPayloadQueue
     * @param \Closure(): void $flushHeadersFn
     * @param \Closure(string, bool): void $writeFrameFn
     * @param \Closure(): bool $isStreamClosedFn
     */
    private function executeFramedCall(
        array $registered,
        ServerCallContext $ctx,
        FiberQueue $rawPayloadQueue,
        CompressionCodec $respCodec,
        \Closure $flushHeadersFn,
        \Closure $writeFrameFn,
        \Closure $isStreamClosedFn,
    ): void {
        $this->inFlightCalls++;
        $deadlineTimerId = null;
        $loop = EventLoop::current();

        if ($ctx->deadlineEpochMs !== null) {
            $remainingMs = $ctx->deadlineEpochMs - Timeout::nowEpochMillis();
            if ($remainingMs <= 0) {
                $this->inFlightCalls--;
                $this->notifyDrainIfIdle();
                $flushHeadersFn();
                $endFrame = Framing::encodeEndStreamFrame(
                    new EndStreamEnvelope(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded'),
                    $respCodec,
                    $this->minCompressionBytes,
                    $this->maxSendMessageBytes,
                );
                $writeFrameFn($endFrame, true);
                return;
            }
            $deadlineTimerId = $loop->addTimer($remainingMs / 1000.0, function () use (
                $ctx,
                $rawPayloadQueue,
                $respCodec,
                $flushHeadersFn,
                $writeFrameFn,
                $isStreamClosedFn,
            ): void {
                if ($isStreamClosedFn()) {
                    return;
                }
                $err = new RpcError(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded');
                $ctx->triggerCancel($err);
                $rawPayloadQueue->abort($err);
                try {
                    $flushHeadersFn();
                    $endFrame = Framing::encodeEndStreamFrame(
                        new EndStreamEnvelope(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded', '', $ctx->responseTrailers->build()),
                        $respCodec,
                        $this->minCompressionBytes,
                        $this->maxSendMessageBytes,
                    );
                    $writeFrameFn($endFrame, true);
                } catch (\Throwable) {
                    // Ignore write errors if client already disconnected
                }
            });
        }

        try {
            $method = $registered['method'];

            if (!$registered['internal'] && $this->authExtractor !== null) {
                $ctx->auth = ($this->authExtractor)($ctx->requestHeaders, $ctx);
            }

            $keepUnrec = $this->keepUnrecognizedValues;
            $maxDepth = $this->maxNestingDepth;
            $deserializedRequests = (static function () use ($rawPayloadQueue, $method, $keepUnrec, $maxDepth): \Generator {
                foreach ($rawPayloadQueue as $payloadBytes) {
                    yield Framing::deserializeMessage($method->requestSerializer, $payloadBytes, $keepUnrec, $maxDepth);
                }
            })();

            $pipeline = $this->buildInterceptorPipeline($registered['streamHandler'], $ctx, !$registered['internal']);
            $responses = $pipeline($deserializedRequests);

            foreach ($responses as $respItem) {
                if ($ctx->isCancelled() || $isStreamClosedFn()) {
                    $reason = $ctx->cancelReason();
                    if ($reason instanceof RpcError) {
                        throw $reason;
                    }
                    return;
                }
                $serialized = Framing::serializeMessage($method->responseSerializer, $respItem);
                $msgFrame = Framing::encodeEnvelopeFrame(
                    $serialized,
                    $respCodec,
                    $this->minCompressionBytes,
                    $this->maxSendMessageBytes,
                );
                $flushHeadersFn();
                $writeFrameFn($msgFrame, false);
            }

            if (!$isStreamClosedFn()) {
                if ($ctx->isCancelled() && $ctx->cancelReason() instanceof RpcError) {
                    throw $ctx->cancelReason();
                }
                $flushHeadersFn();
                $okFrame = Framing::encodeEndStreamFrame(
                    new EndStreamEnvelope(
                        errorCode: null,
                        message: null,
                        detail: '',
                        trailers: $ctx->responseTrailers->build(),
                    ),
                    $respCodec,
                    $this->minCompressionBytes,
                    $this->maxSendMessageBytes,
                );
                $writeFrameFn($okFrame, true);
            }
        } catch (\Throwable $e) {
            if ($isStreamClosedFn()) {
                return;
            }
            $rpcErr = $this->normalizeAndLogServerError($e, $registered['method'], $ctx);
            $mergedTrailers = $ctx->responseTrailers->build()->mergedWith($rpcErr->headers);
            try {
                $flushHeadersFn();
                $errFrame = Framing::encodeEndStreamFrame(
                    new EndStreamEnvelope(
                        errorCode: $rpcErr->errorCode,
                        message: $rpcErr->getMessage(),
                        detail: $rpcErr->detail,
                        trailers: $mergedTrailers,
                    ),
                    $respCodec,
                    $this->minCompressionBytes,
                    $this->maxSendMessageBytes,
                );
                $writeFrameFn($errFrame, true);
            } catch (\Throwable) {
                // Ignore transport failure while reporting error
            }
        } finally {
            if ($deadlineTimerId !== null) {
                $loop->cancelTimer($deadlineTimerId);
            }
            $this->inFlightCalls--;
            $this->notifyDrainIfIdle();
        }
    }

    /**
     * Executes a Simple Unary Protocol request (`?studio`, `?list`, colon-separated, or JSON object).
     *
     * @param ?array<string, mixed> $tlsPeerCertificate
     * @return array{0: int, 1: string, 2: string, 3: Headers, 4?: string}
     */
    private function executeSimpleUnaryRequest(
        string $requestBody,
        Headers $requestHeaders,
        ?string $skirTimeout,
        string $peer,
        string $authority,
        ?array $tlsPeerCertificate,
    ): array {
        $trimmed = \trim($requestBody);
        if ($trimmed === '' || $trimmed === 'studio') {
            if (!$this->exposeSchema) {
                return [404, 'text/plain; charset=utf-8', 'not found', new Headers()];
            }
            return [200, 'text/html; charset=utf-8', $this->renderStudioHtml(), new Headers()];
        }
        if ($trimmed === 'list') {
            if (!$this->exposeSchema) {
                return [404, 'text/plain; charset=utf-8', 'not found', new Headers()];
            }
            return [200, 'application/json', $this->renderMethodListJson(), new Headers()];
        }

        $methodName = '';
        $methodNum = null;
        $readable = false;
        $reqJson = null;
        $reqCode = '';
        $isJsonCode = false;

        if (\str_starts_with($trimmed, '{')) {
            if ($this->maxNestingDepth >= 0) {
                try {
                    DepthUtils::expectJsonDepthWithinLimit($requestBody, $this->maxNestingDepth + 1);
                } catch (\Throwable $e) {
                    return [400, 'text/plain; charset=utf-8', "bad request: {$e->getMessage()}", new Headers()];
                }
            }
            try {
                $parsed = \json_decode($requestBody, false, 512, \JSON_BIGINT_AS_STRING | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR);
            } catch (\JsonException) {
                return [400, 'text/plain; charset=utf-8', 'bad request: invalid JSON', new Headers()];
            }
            if (!($parsed instanceof \stdClass)) {
                return [400, 'text/plain; charset=utf-8', 'bad request: expected JSON object', new Headers()];
            }
            if (!\property_exists($parsed, 'method')) {
                return [400, 'text/plain; charset=utf-8', "bad request: missing 'method' field in JSON", new Headers()];
            }
            if (!\property_exists($parsed, 'request')) {
                return [400, 'text/plain; charset=utf-8', "bad request: missing 'request' field in JSON", new Headers()];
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
                return [400, 'text/plain; charset=utf-8', "bad request: 'method' field must be a string or a number", new Headers()];
            }
        } else {
            $parts = \explode(':', $requestBody, 4);
            if (\count($parts) < 4) {
                return [400, 'text/plain; charset=utf-8', 'bad request: invalid request format', new Headers()];
            }
            [$methodName, $numStr, $fmtStr, $reqCode] = $parts;
            if ($numStr !== '') {
                $methodNum = self::tryParseExactInt($numStr);
                if ($methodNum === null) {
                    return [400, 'text/plain; charset=utf-8', "bad request: can't parse method number", new Headers()];
                }
            }
            $readable = $fmtStr === 'readable';
            $isJsonCode = true;
        }

        $registered = null;
        if ($methodNum !== null) {
            $registered = $this->methodsByNumber[$methodNum] ?? null;
            if ($registered === null) {
                return [400, 'text/plain; charset=utf-8', "bad request: method not found: {$methodName}; number: {$methodNum}", new Headers()];
            }
        } else {
            $matches = [];
            foreach ($this->methodsByNumber as $entry) {
                if (!$entry['internal'] && $entry['method']->name === $methodName) {
                    $matches[] = $entry;
                }
            }
            if ($matches === []) {
                $parsedNum = self::tryParseExactInt($methodName);
                if ($parsedNum !== null && isset($this->methodsByNumber[$parsedNum])) {
                    $registered = $this->methodsByNumber[$parsedNum];
                } else {
                    return [400, 'text/plain; charset=utf-8', "bad request: method not found: {$methodName}", new Headers()];
                }
            } elseif (\count($matches) > 1) {
                return [400, 'text/plain; charset=utf-8', "bad request: method name '{$methodName}' is ambiguous; use method number instead", new Headers()];
            } else {
                $registered = $matches[0];
            }
        }

        $method = $registered['method'];
        if ($method->requestStream || $method->responseStream) {
            return [
                400,
                'text/plain; charset=utf-8',
                "bad request: streaming method '{$method->name}' requires application/skir framed protocol",
                new Headers(),
            ];
        }

        try {
            $reqObj = $isJsonCode
                ? $method->requestSerializer->fromJsonCode($reqCode, $this->keepUnrecognizedValues, $this->maxNestingDepth)
                : $method->requestSerializer->fromJson($reqJson, $this->keepUnrecognizedValues);
        } catch (\Throwable $e) {
            return [400, 'text/plain; charset=utf-8', "bad request: can't parse JSON: {$e->getMessage()}", new Headers()];
        }

        $timeoutMs = Timeout::parseTimeoutHeaderMs($skirTimeout);
        $deadlineEpochMs = $timeoutMs !== null ? (Timeout::nowEpochMillis() + $timeoutMs) : null;

        /** @var ServerCallContext<AuthMeta> $ctx */
        $ctx = new ServerCallContext(
            method: $method,
            requestHeaders: $requestHeaders,
            deadlineEpochMs: $deadlineEpochMs,
            peer: $peer,
            authority: $authority,
            protocol: 'simple',
            tlsPeerCertificate: $tlsPeerCertificate,
            flushHeadersFn: static function (): void {},
        );

        $this->inFlightCalls++;
        $deadlineTimerId = null;
        if ($deadlineEpochMs !== null) {
            $remMs = \max(1, $deadlineEpochMs - Timeout::nowEpochMillis());
            $deadlineTimerId = EventLoop::current()->addTimer($remMs / 1000.0, static function () use ($ctx): void {
                $ctx->triggerCancel(new RpcError(RpcErrorCode::DeadlineExceeded, 'Deadline exceeded'));
            });
        }

        try {
            if (!$registered['internal'] && $this->authExtractor !== null) {
                $ctx->auth = ($this->authExtractor)($ctx->requestHeaders, $ctx);
            }
            $pipeline = $this->buildInterceptorPipeline($registered['streamHandler'], $ctx, !$registered['internal']);
            $responses = [];
            foreach ($pipeline([$reqObj]) as $item) {
                $responses[] = $item;
            }
            if ($ctx->isCancelled() && $ctx->cancelReason() instanceof RpcError) {
                throw $ctx->cancelReason();
            }
            if (\count($responses) !== 1) {
                throw new RpcError(RpcErrorCode::Internal, "Unary method {$method->name} did not produce a response");
            }
            $respJson = $method->responseSerializer->toJsonCode($responses[0], $readable);
            return [200, 'application/json', $respJson, $ctx->responseHeaders->build()];
        } catch (ServiceError $se) {
            if ($this->errorLogger !== null) {
                ($this->errorLogger)(new ServerErrorInfo($se, $method, $ctx));
            }
            return [$se->statusCode, 'text/plain; charset=utf-8', $se->getMessage(), $ctx->responseHeaders->build()];
        } catch (\Throwable $e) {
            $rpcErr = $this->normalizeAndLogServerError($e, $method, $ctx);
            $hdrs = $ctx->responseHeaders->build()->mergedWith($rpcErr->headers);
            return [$rpcErr->errorCode->httpStatus(), 'text/plain; charset=utf-8', $rpcErr->getMessage(), $hdrs, $rpcErr->detail];
        } finally {
            if ($deadlineTimerId !== null) {
                EventLoop::current()->cancelTimer($deadlineTimerId);
            }
            $this->inFlightCalls--;
            $this->notifyDrainIfIdle();
        }
    }

    /**
     * @param AnyMethod<mixed, mixed> $method
     */
    private function registerMethodInternal(AnyMethod $method, bool $internal, callable $handler): void
    {
        $closure = $handler instanceof \Closure ? $handler : \Closure::fromCallable($handler);
        $ref = new \ReflectionFunction($closure);
        $arity = $ref->getNumberOfParameters();

        $reqStream = $method->requestStream;
        $respStream = $method->responseStream;

        /**
         * @param iterable<int, mixed> $requests
         * @param ServerCallContext<AuthMeta> $ctx
         */
        $streamHandler = static function (iterable $requests, ServerCallContext $ctx) use ($closure, $arity, $reqStream, $respStream, $method): \Generator {
            if (!$reqStream && !$respStream) {
                $singleReq = self::takeSingleRequest($requests, $method->name);
                $res = $arity <= 1 ? $closure($singleReq) : $closure($singleReq, $ctx);
                yield $res;
                return;
            }
            if (!$reqStream) {
                $singleReq = self::takeSingleRequest($requests, $method->name);
                $iter = $arity <= 1 ? $closure($singleReq) : $closure($singleReq, $ctx);
                if (!\is_iterable($iter)) {
                    throw new RpcError(RpcErrorCode::Internal, "Response-streaming handler for {$method->name} must return iterable");
                }
                foreach ($iter as $item) {
                    yield $item;
                }
                return;
            }
            if (!$respStream) {
                $res = $arity <= 1 ? $closure($requests) : $closure($requests, $ctx);
                yield $res;
                return;
            }
            // Bidi streaming
            $iter = $arity <= 1 ? $closure($requests) : $closure($requests, $ctx);
            if (!\is_iterable($iter)) {
                throw new RpcError(RpcErrorCode::Internal, "Bidi-streaming handler for {$method->name} must return iterable");
            }
            foreach ($iter as $item) {
                yield $item;
            }
        };

        $this->methodsByNumber[$method->number] = [
            'method' => $method,
            'internal' => $internal,
            'streamHandler' => $streamHandler,
        ];
    }

    /**
     * @param iterable<int, mixed> $requests
     */
    private static function takeSingleRequest(iterable $requests, string $methodName): mixed
    {
        $found = false;
        $value = null;
        foreach ($requests as $item) {
            if ($found) {
                throw new RpcError(
                    RpcErrorCode::InvalidArgument,
                    "Unary request method '{$methodName}' received more than one request frame",
                );
            }
            $found = true;
            $value = $item;
        }
        if (!$found) {
            throw new RpcError(
                RpcErrorCode::InvalidArgument,
                "Unary request method '{$methodName}' received zero request frames",
            );
        }
        return $value;
    }

    /**
     * @param \Closure(iterable<int, mixed>, ServerCallContext<AuthMeta>): iterable<int, mixed> $terminal
     * @param ServerCallContext<AuthMeta> $ctx
     * @return \Closure(iterable<int, mixed>): iterable<int, mixed>
     */
    private function buildInterceptorPipeline(\Closure $terminal, ServerCallContext $ctx, bool $runInterceptors): \Closure
    {
        $next = static fn(iterable $reqs): iterable => $terminal($reqs, $ctx);
        if (!$runInterceptors || $this->interceptors === []) {
            return $next;
        }
        for ($i = \count($this->interceptors) - 1; $i >= 0; $i--) {
            $interceptor = $this->interceptors[$i];
            $downstream = $next;
            $next = static function (iterable $reqs) use ($interceptor, $downstream, $ctx): iterable {
                $call = new ServerInterceptCall($ctx, $reqs);
                return $interceptor($call, $downstream);
            };
        }
        return $next;
    }

    /**
     * @param AnyMethod<mixed, mixed> $method
     * @param ServerCallContext<AuthMeta> $ctx
     */
    private function normalizeAndLogServerError(\Throwable $e, AnyMethod $method, ServerCallContext $ctx): RpcError
    {
        $info = new ServerErrorInfo($e, $method, $ctx);
        if ($this->errorLogger !== null) {
            ($this->errorLogger)($info);
        }
        if ($e instanceof RpcError) {
            return $e;
        }
        if ($e instanceof ServiceError) {
            return Framing::serviceErrorToRpcError($e);
        }
        $canSend = \is_bool($this->canSendUnknownErrorMessage)
            ? $this->canSendUnknownErrorMessage
            : ($this->canSendUnknownErrorMessage)($info);
        $msg = $canSend ? ('internal server error: ' . $e->getMessage()) : 'internal server error';
        return new RpcError(RpcErrorCode::Internal, $msg, previous: $e);
    }

    private function sendH2SimpleTextResponse(H2Stream $stream, int $statusCode, string $body): void
    {
        if ($stream->isClosed()) {
            return;
        }
        $hdrs = [
            [':status', (string) $statusCode],
            ['content-type', 'text/plain; charset=utf-8'],
            ['content-length', (string) \strlen($body)],
        ];
        if ($this->enableCors) {
            foreach ($this->corsResponseHeaders() as $pair) {
                $hdrs[] = $pair;
            }
        }
        $stream->sendHeaders($hdrs, endStream: false);
        $stream->writeData($body, endStream: true);
    }

    private function sendH2ImmediateFramedError(H2Stream $stream, RpcErrorCode $code, string $message): void
    {
        if ($stream->isClosed()) {
            return;
        }
        $hdrs = [
            [':status', '200'],
            ['content-type', Framing::CONTENT_TYPE_SKIR],
        ];
        if ($this->enableCors) {
            foreach ($this->corsResponseHeaders() as $pair) {
                $hdrs[] = $pair;
            }
        }
        $endFrame = Framing::encodeEndStreamFrame(new EndStreamEnvelope($code, $message));
        $stream->sendHeaders($hdrs, endStream: false);
        $stream->writeData($endFrame, endStream: true);
    }

    /**
     * @param resource $conn
     */
    private function writeHttp1ImmediateFramedError(mixed $conn, RpcErrorCode $code, string $message, bool $closeAfter): void
    {
        $endFrame = Framing::encodeEndStreamFrame(new EndStreamEnvelope($code, $message));
        $head = "HTTP/1.1 200 OK\r\n"
            . 'content-type: ' . Framing::CONTENT_TYPE_SKIR . "\r\n"
            . 'content-length: ' . \strlen($endFrame) . "\r\n"
            . 'connection: ' . ($closeAfter ? 'close' : 'keep-alive') . "\r\n";
        if ($this->enableCors) {
            foreach ($this->corsResponseHeaders() as [$ck, $cv]) {
                $head .= "{$ck}: {$cv}\r\n";
            }
        }
        $head .= "\r\n" . $endFrame;
        $this->writeAllToSocket($conn, $head);
    }

    /**
     * @param resource $conn
     */
    private function writeHttp1SimpleResponse(
        mixed $conn,
        int $statusCode,
        string $contentType,
        string $body,
        Headers $extraHeaders,
        bool $closeAfter,
        string $errorDetail = '',
    ): void {
        $reason = self::httpReasonPhrase($statusCode);
        $out = "HTTP/1.1 {$statusCode} {$reason}\r\n"
            . "content-type: {$contentType}\r\n"
            . 'content-length: ' . \strlen($body) . "\r\n"
            . 'connection: ' . ($closeAfter ? 'close' : 'keep-alive') . "\r\n";
        if ($this->enableCors) {
            foreach ($this->corsResponseHeaders() as [$ck, $cv]) {
                $out .= "{$ck}: {$cv}\r\n";
            }
        }
        if ($errorDetail !== '') {
            $out .= 'skir-detail: ' . HeaderUtils::encodeStatusMessage($errorDetail) . "\r\n";
        }
        foreach (HeaderUtils::userHeadersToOutgoingPairs($extraHeaders) as [$uk, $uv]) {
            $out .= "{$uk}: {$uv}\r\n";
        }
        $out .= "\r\n" . $body;
        $this->writeAllToSocket($conn, $out);
    }

    private static function httpReasonPhrase(int $statusCode): string
    {
        return match ($statusCode) {
            200 => 'OK',
            204 => 'No Content',
            400 => 'Bad Request',
            401 => 'Unauthorized',
            403 => 'Forbidden',
            404 => 'Not Found',
            408 => 'Request Timeout',
            413 => 'Payload Too Large',
            429 => 'Too Many Requests',
            431 => 'Request Header Fields Too Large',
            500 => 'Internal Server Error',
            501 => 'Not Implemented',
            503 => 'Service Unavailable',
            504 => 'Gateway Timeout',
            default => 'Status',
        };
    }

    /**
     * @param resource $conn
     * @return array{ok: bool, body: string, tooLarge: bool}
     */
    private function readHttp1RequestBody(
        mixed $conn,
        string &$buffer,
        ?int $contentLength,
        bool $isChunked,
        int $maxBytes,
    ): array {
        $loop = EventLoop::current();

        if ($isChunked) {
            $decoded = '';
            while (true) {
                while (!\str_contains($buffer, "\r\n")) {
                    if (\strlen($buffer) > 8192) {
                        return ['ok' => false, 'body' => '', 'tooLarge' => false];
                    }
                    $c = @\fread($conn, 16_384);
                    if ($c !== false && $c !== '') {
                        $buffer .= $c;
                        continue;
                    }
                    if (@\feof($conn) || !$loop->waitForReadable($conn, 15.0)) {
                        return ['ok' => false, 'body' => '', 'tooLarge' => false];
                    }
                }
                $rnPos = \strpos($buffer, "\r\n");
                \assert($rnPos !== false);
                $sizeLine = \trim(\explode(';', \substr($buffer, 0, $rnPos), 2)[0]);
                $buffer = \substr($buffer, $rnPos + 2);
                if ($sizeLine === '' || \preg_match('/^[0-9a-fA-F]+$/', $sizeLine) !== 1) {
                    return ['ok' => false, 'body' => '', 'tooLarge' => false];
                }
                // Guard against hex overflow and check chunk size BEFORE reading/allocating!
                if (\strlen($sizeLine) > 15) {
                    return ['ok' => false, 'body' => '', 'tooLarge' => true];
                }
                $chunkLen = (int) \hexdec($sizeLine);
                if ($chunkLen === 0) {
                    while (!\str_contains($buffer, "\r\n")) {
                        $c = @\fread($conn, 4096);
                        if ($c !== false && $c !== '') {
                            $buffer .= $c;
                            continue;
                        }
                        if (@\feof($conn) || !$loop->waitForReadable($conn, 5.0)) {
                            break;
                        }
                    }
                    $trPos = \strpos($buffer, "\r\n");
                    if ($trPos !== false) {
                        $buffer = \substr($buffer, $trPos + 2);
                    }
                    return ['ok' => true, 'body' => $decoded, 'tooLarge' => false];
                }
                if ($chunkLen < 0 || $chunkLen > ($maxBytes - \strlen($decoded))) {
                    return ['ok' => false, 'body' => '', 'tooLarge' => true];
                }
                while (\strlen($buffer) < $chunkLen + 2) {
                    $needed = ($chunkLen + 2) - \strlen($buffer);
                    $c = @\fread($conn, \max(1, \min(16_384, $needed)));
                    if ($c !== false && $c !== '') {
                        $buffer .= $c;
                        continue;
                    }
                    if (@\feof($conn) || !$loop->waitForReadable($conn, 15.0)) {
                        return ['ok' => false, 'body' => '', 'tooLarge' => false];
                    }
                }
                $decoded .= \substr($buffer, 0, $chunkLen);
                $buffer = \substr($buffer, $chunkLen + 2);
            }
        }

        $len = $contentLength ?? 0;
        if ($len > $maxBytes) {
            return ['ok' => false, 'body' => '', 'tooLarge' => true];
        }
        if ($len <= 0) {
            return ['ok' => true, 'body' => '', 'tooLarge' => false];
        }
        while (\strlen($buffer) < $len) {
            $toRead = \max(1, \min(65_536, $len - \strlen($buffer)));
            $c = @\fread($conn, $toRead);
            if ($c !== false && $c !== '') {
                $buffer .= $c;
                continue;
            }
            if (@\feof($conn) || !$loop->waitForReadable($conn, 15.0)) {
                return ['ok' => false, 'body' => '', 'tooLarge' => false];
            }
        }
        $body = \substr($buffer, 0, $len);
        $buffer = \substr($buffer, $len);
        return ['ok' => true, 'body' => $body, 'tooLarge' => false];
    }

    /**
     * @param resource $conn
     */
    private function writeAllToSocket(mixed $conn, string $data): bool
    {
        $loop = EventLoop::current();
        $offset = 0;
        $total = \strlen($data);
        while ($offset < $total) {
            if (!\is_resource($conn)) {
                return false;
            }
            $written = @\fwrite($conn, \substr($data, $offset));
            if ($written === false) {
                return false;
            }
            if ($written > 0) {
                $offset += $written;
                continue;
            }
            if (!$loop->waitForWritable($conn, 10.0)) {
                return false;
            }
        }
        return true;
    }

    /**
     * @param resource $conn
     */
    private function closeRawSocket(int $sid, mixed $conn): void
    {
        unset($this->activeRawSockets[$sid]);
        if (\is_resource($conn)) {
            EventLoop::current()->removeAllForStream($conn);
            @\fclose($conn);
        }
    }

    private function notifyDrainIfIdle(): void
    {
        if ($this->inFlightCalls <= 0 && $this->drainWaiters !== []) {
            $waiters = $this->drainWaiters;
            $this->drainWaiters = [];
            foreach ($waiters as $w) {
                $w->resolve(null);
            }
        }
    }

    /**
     * @return array{
     *   method: AnyMethod<mixed, mixed>,
     *   internal: bool,
     *   streamHandler: \Closure(iterable<int, mixed>, ServerCallContext<AuthMeta>): iterable<int, mixed>
     * }|null
     */
    private function resolveFramedMethod(string $methodSegment): ?array
    {
        $lastColon = \strrpos($methodSegment, ':');
        if ($lastColon !== false) {
            $rawName = \rawurldecode(\substr($methodSegment, 0, $lastColon));
            $numStr = \substr($methodSegment, $lastColon + 1);
            $num = self::tryParseExactInt($numStr);
            if ($num !== null && isset($this->methodsByNumber[$num])) {
                return $this->methodsByNumber[$num];
            }
            foreach ($this->methodsByNumber as $entry) {
                if ($entry['method']->name === $rawName) {
                    return $entry;
                }
            }
            return null;
        }
        $decodedName = \rawurldecode($methodSegment);
        $num = self::tryParseExactInt($decodedName);
        if ($num !== null && isset($this->methodsByNumber[$num])) {
            return $this->methodsByNumber[$num];
        }
        foreach ($this->methodsByNumber as $entry) {
            if ($entry['method']->name === $decodedName) {
                return $entry;
            }
        }
        return null;
    }

    private function extractFramedMethodSegment(string $pathOnly): ?string
    {
        if ($this->basePath === '/') {
            if (!\str_starts_with($pathOnly, '/') || \strlen($pathOnly) <= 1) {
                return null;
            }
            $seg = \substr($pathOnly, 1);
            return \str_contains($seg, '/') ? null : $seg;
        }
        $prefix = $this->basePath . '/';
        if (!\str_starts_with($pathOnly, $prefix)) {
            return null;
        }
        $seg = \substr($pathOnly, \strlen($prefix));
        return ($seg === '' || \str_contains($seg, '/')) ? null : $seg;
    }

    private function isBasePath(string $pathOnly): bool
    {
        if ($this->basePath === '/') {
            return $pathOnly === '/' || $pathOnly === '';
        }
        return $pathOnly === $this->basePath || $pathOnly === ($this->basePath . '/');
    }

    private function isHealthzPath(string $pathOnly): bool
    {
        if ($pathOnly === '/healthz') {
            return true;
        }
        if ($this->basePath !== '/' && $pathOnly === ($this->basePath . '/healthz')) {
            return true;
        }
        return false;
    }

    /**
     * @return array{0: int, 1: string}
     */
    private function evaluateHealthz(string $queryString): array
    {
        $query = [];
        if ($queryString !== '') {
            \parse_str($queryString, $query);
        }
        $service = isset($query['service']) && \is_string($query['service']) ? $query['service'] : '';
        $status = $this->healthRegistry->getStatus($service);
        if ($status === null) {
            return [404, ServingStatus::ServiceUnknown->value];
        }
        if ($status === ServingStatus::Serving) {
            return [200, $status->value];
        }
        return [503, $status->value];
    }

    private function renderStudioHtml(): string
    {
        $url = \htmlspecialchars($this->studioAppJsUrl, \ENT_QUOTES, 'UTF-8');
        return "<!DOCTYPE html>\n\n<html>\n  <head>\n    <meta charset=\"utf-8\" />\n"
            . "    <title>RPC Studio</title>\n"
            . "    <link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>\">\n"
            . "    <script src=\"{$url}\"></script>\n"
            . "  </head>\n  <body style=\"margin: 0; padding: 0;\">\n"
            . "    <skir-studio-app></skir-studio-app>\n  </body>\n</html>\n";
    }

    private function renderMethodListJson(): string
    {
        $list = [];
        foreach ($this->methodsByNumber as $entry) {
            if ($entry['internal']) {
                continue;
            }
            $m = $entry['method'];
            $item = [
                'method' => $m->name,
                'number' => $m->number,
                'requestStream' => $m->requestStream,
                'responseStream' => $m->responseStream,
                'request' => $m->requestSerializer->typeDescriptor()->asJson(),
                'response' => $m->responseSerializer->typeDescriptor()->asJson(),
            ];
            if ($m->doc !== '') {
                $item['doc'] = $m->doc;
            }
            $list[] = $item;
        }
        return JsonFormatter::format(['methods' => $list], pretty: true);
    }

    /**
     * @return list<array{0: string, 1: string}>
     */
    private function corsHeaders(?string $requestedHeaders): array
    {
        $allowHeaders = 'content-type, skir-encoding, skir-accept-encoding, skir-timeout, skir-status, skir-message, skir-detail';
        if ($requestedHeaders !== null && \trim($requestedHeaders) !== '') {
            $allowHeaders .= ', ' . $requestedHeaders;
        } else {
            $allowHeaders .= ', *';
        }
        return [
            ['access-control-allow-origin', '*'],
            ['access-control-allow-methods', 'GET, POST, OPTIONS'],
            ['access-control-allow-headers', $allowHeaders],
            ['access-control-expose-headers', '*, skir-encoding, skir-accept-encoding, skir-status, skir-message, skir-detail'],
            ['access-control-max-age', '86400'],
        ];
    }

    /**
     * @return list<array{0: string, 1: string}>
     */
    private function corsResponseHeaders(): array
    {
        return [
            ['access-control-allow-origin', '*'],
            ['access-control-expose-headers', '*, skir-encoding, skir-accept-encoding, skir-status, skir-message, skir-detail'],
        ];
    }

    /**
     * @return array{0: string, 1: string}
     */
    private static function splitPathAndQuery(string $rawTarget): array
    {
        $qPos = \strpos($rawTarget, '?');
        if ($qPos === false) {
            return [$rawTarget === '' ? '/' : $rawTarget, ''];
        }
        $p = \substr($rawTarget, 0, $qPos);
        return [$p === '' ? '/' : $p, \substr($rawTarget, $qPos + 1)];
    }

    private static function normalizeBasePath(string $basePath): string
    {
        $trimmed = \trim($basePath);
        if ($trimmed === '' || $trimmed === '/') {
            return '/';
        }
        $prefixed = \str_starts_with($trimmed, '/') ? $trimmed : ('/' . $trimmed);
        return \rtrim($prefixed, '/');
    }

    private function isShuttingDown(): bool
    {
        return $this->shuttingDown;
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
