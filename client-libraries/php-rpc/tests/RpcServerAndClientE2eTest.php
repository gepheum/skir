<?php

declare(strict_types=1);

namespace SkirRpc\Tests;

use PHPUnit\Framework\TestCase;
use SkirClient\BidiStreamingMethod;
use SkirClient\Headers;
use SkirClient\Method;
use SkirClient\RequestStreamingMethod;
use SkirClient\ResponseStreamingMethod;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\Serializers;
use SkirClient\ServiceError;
use SkirClient\SimpleRpcClient;
use SkirRpc\CallOptions;
use SkirRpc\ClientInterceptCall;
use SkirRpc\CompressionCodec;
use SkirRpc\DnsRecord;
use SkirRpc\InterceptedClientStream;
use SkirRpc\Internal\Deferred;
use SkirRpc\Internal\EventLoop;
use SkirRpc\Internal\FrameDecoder;
use SkirRpc\Internal\Framing;
use SkirRpc\RetryPolicy;
use SkirRpc\RpcServer;
use SkirRpc\ServerCallContext;
use SkirRpc\ServerInterceptCall;
use SkirRpc\ServerStreamWriter;
use SkirRpc\ServingStatus;
use SkirRpc\StreamingRpcClient;
use SkirRpc\TlsClientOptions;
use SkirRpc\TlsServerOptions;

use function SkirRpc\usingStreamWriter;

final class RpcServerAndClientE2eTest extends TestCase
{
    public function testAllFourCardinitiesCompressionAuthInterceptorsAndErrorDetails(): void
    {
        $strSer = Serializers::string();
        $intSer = Serializers::int32();
        $fullNameSer = TestFullName::serializer();

        $echoMethod = new Method('Echo', 101, $strSer, $strSer, 'Unary echo');
        $countMethod = new ResponseStreamingMethod('Count', 102, $intSer, $intSer, 'Response stream');
        $writerMethod = new ResponseStreamingMethod('PushEvents', 103, $intSer, $strSer, 'usingStreamWriter stream');
        $sumMethod = new RequestStreamingMethod('Sum', 104, $intSer, $intSer, 'Request stream');
        $chatMethod = new BidiStreamingMethod('Chat', 105, $strSer, $strSer, 'Bidi stream');
        $failMethod = new Method('FailRich', 106, $strSer, $strSer);
        $legacyErrMethod = new Method('FailLegacy', 107, $strSer, $strSer);

        // Custom XOR codec to verify pluggable CompressionCodec support alongside gzip/deflate
        $xorCodec = new class implements CompressionCodec {
            public function name(): string
            {
                return 'x-xor';
            }

            public function compress(string $data): string
            {
                return $data ^ \str_repeat("\x5A", \strlen($data));
            }

            public function decompress(string $data, int $maxOutputBytes): string
            {
                if (\strlen($data) > $maxOutputBytes) {
                    throw new RpcError(RpcErrorCode::ResourceExhausted, 'Too large');
                }
                return $data ^ \str_repeat("\x5A", \strlen($data));
            }
        };

        $serverInterceptorLog = [];
        /** @var RpcServer<string> $server */
        $server = new RpcServer(
            basePath: '/api',
            authExtractor: static function (Headers $headers): string {
                $auth = $headers->get('authorization') ?? '';
                if (!\str_starts_with($auth, 'Bearer ')) {
                    throw new RpcError(RpcErrorCode::Unauthenticated, 'Missing Bearer token');
                }
                return \substr($auth, 7);
            },
            responseCompression: 'gzip',
            minCompressionBytes: 32,
            compressionCodecs: [$xorCodec],
        );

        $server->use(static function (ServerInterceptCall $call, \Closure $next) use (&$serverInterceptorLog): \Generator {
            $serverInterceptorLog[] = $call->context->method->name;
            $call->context->responseHeaders->set('x-intercepted-by', 'php-srv');
            yield from $next($call->requests);
        });

        $server->addMethod($echoMethod, static function (string $req, ServerCallContext $ctx): string {
            $ctx->responseHeaders->set('x-user', (string) $ctx->auth);
            $ctx->responseTrailers->set('x-echo-len', (string) \strlen($req));
            return "echo({$ctx->auth}):{$req}";
        });

        $server->addMethod($countMethod, static function (int $n, ServerCallContext $ctx): \Generator {
            $ctx->responseHeaders->set('x-stream-mode', 'generator');
            $ctx->flushResponseHeaders();
            for ($i = 0; $i < $n; $i++) {
                yield $i * 10;
            }
            $ctx->responseTrailers->set('x-count-total', (string) $n);
        });

        $server->addMethod(
            $writerMethod,
            usingStreamWriter(static function (int $n, ServerStreamWriter $writer, ServerCallContext $ctx): void {
                $ctx->responseHeaders->set('x-stream-mode', 'writer');
                for ($i = 1; $i <= $n; $i++) {
                    $writer->write("item-{$i}");
                }
            }, highWaterMark: 2),
        );

        $server->addMethod($sumMethod, static function (iterable $nums, ServerCallContext $ctx): int {
            $total = 0;
            $count = 0;
            foreach ($nums as $x) {
                $total += $x;
                $count++;
            }
            $ctx->responseTrailers->set('x-items', (string) $count);
            return $total;
        });

        $server->addMethod($chatMethod, static function (iterable $messages): \Generator {
            foreach ($messages as $m) {
                yield \strtoupper($m);
            }
        });

        $server->addMethod($failMethod, static function (string $req, ServerCallContext $ctx) use ($fullNameSer): string {
            $ctx->responseTrailers->set('x-server-trl', 'from-ctx');
            throw new RpcError(
                RpcErrorCode::ResourceExhausted,
                "Quota 100% full 🚀 for {$req}",
                headers: ['x-retry-ms' => '250'],
                detail: $fullNameSer->toJsonCode(new TestFullName('Ada', 'Lovelace')),
            );
        });

        $server->addMethod($legacyErrMethod, static function (): string {
            throw new ServiceError(409, 'conflict from legacy ServiceError');
        });

        $addr = $server->listen(0, '127.0.0.1');

        $client = new StreamingRpcClient(
            target: $addr->url,
            headers: static fn(): array => ['authorization' => 'Bearer alice'],
            requestCompression: 'gzip',
            minCompressionBytes: 32,
            compressionCodecs: [$xorCodec],
            keepaliveIntervalSecs: 0.2,
        );

        $client->use(static function (ClientInterceptCall $call, iterable $requests, \Closure $next): InterceptedClientStream {
            return $next($call->withHeader('x-client-int', '1'), $requests);
        });

        try {
            // 1. Unary RPC (including > 100 KiB payload exercising HTTP/2 flow-control + gzip + custom x-xor codec)
            $seenHdr = null;
            $seenTrl = null;
            $bigMsg = \str_repeat('Hello-SkirRPC-PHP-8.4-', 5000);
            $echoOut = $client->invokeRemote(
                $echoMethod,
                $bigMsg,
                new CallOptions(
                    requestCompression: 'x-xor',
                    onHeaders: static function (Headers $h) use (&$seenHdr): void {
                        $seenHdr = $h;
                    },
                    onTrailers: static function (Headers $t) use (&$seenTrl): void {
                        $seenTrl = $t;
                    },
                ),
            );
            self::assertSame("echo(alice):{$bigMsg}", $echoOut);
            self::assertNotNull($seenHdr);
            self::assertSame('alice', $seenHdr->get('x-user'));
            self::assertSame('php-srv', $seenHdr->get('x-intercepted-by'));
            self::assertNotNull($seenTrl);
            self::assertSame((string) \strlen($bigMsg), $seenTrl->get('x-echo-len'));

            // Unauthenticated rejection when overriding authorization header
            try {
                $client->invokeRemote($echoMethod, 'nope', new CallOptions(headers: ['authorization' => 'invalid']));
                self::fail('Expected Unauthenticated');
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::Unauthenticated, $e->errorCode);
            }

            // 2a. Response-streaming via Generator
            $countCall = $client->invokeRemote($countMethod, 5);
            self::assertSame('generator', $countCall->headers()->get('x-stream-mode'));
            $items = [];
            foreach ($countCall as $num) {
                $items[] = $num;
            }
            self::assertSame([0, 10, 20, 30, 40], $items);
            self::assertSame('5', $countCall->trailers()->get('x-count-total'));

            // 2b. Response-streaming via usingStreamWriter (with highWaterMark=2 backpressure)
            $pushCall = $client->invokeRemote($writerMethod, 6);
            $pushed = \iterator_to_array($pushCall);
            self::assertSame(['item-1', 'item-2', 'item-3', 'item-4', 'item-5', 'item-6'], $pushed);

            // 3a. Request-streaming via iterable passed to invokeRemote
            self::assertSame(150, $client->invokeRemote($sumMethod, [10, 20, 30, 40, 50]));

            // 3b. Request-streaming via openStream (ClientWritableCall)
            $writable = $client->openStream($sumMethod);
            $writable->write(7);
            $writable->write(8);
            $writable->write(9);
            $writable->end();
            self::assertSame(24, $writable->response());
            self::assertSame('3', $writable->trailers()->get('x-items'));

            // 4a. Bidirectional streaming via invokeRemote
            $bidiIter = $client->invokeRemote($chatMethod, ['one', 'two', 'three']);
            self::assertSame(['ONE', 'TWO', 'THREE'], \iterator_to_array($bidiIter));

            // 4b. Full-duplex interactive bidirectional streaming via openStream (BidiDuplexCall)
            $duplex = $client->openStream($chatMethod);
            $duplex->write('ping-1');
            self::assertSame('PING-1', $duplex->receiveNext());
            $duplex->write('ping-2');
            self::assertSame('PING-2', $duplex->receiveNext());
            $duplex->end();
            self::assertNull($duplex->receiveNext());

            // 5. Structured RpcError detail & legacy ServiceError translation
            try {
                $client->invokeRemote($failMethod, 'job-9');
                self::fail('Expected ResourceExhausted');
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::ResourceExhausted, $e->errorCode);
                self::assertSame('Quota 100% full 🚀 for job-9', $e->getMessage());
                self::assertSame('250', $e->headers->get('x-retry-ms'));
                self::assertSame('from-ctx', $e->headers->get('x-server-trl'));
                self::assertEquals(new TestFullName('Ada', 'Lovelace'), $fullNameSer->fromJsonCode($e->detail));
            }

            try {
                $client->invokeRemote($legacyErrMethod, '');
                self::fail('Expected AlreadyExists from 409 ServiceError');
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::AlreadyExists, $e->errorCode);
                self::assertSame('conflict from legacy ServiceError', $e->getMessage());
            }

            self::assertNotEmpty($serverInterceptorLog);
        } finally {
            $client->close();
            $server->shutdown(1.0);
        }
    }

    public function testEarlyBreakCancellationDeadlinesAndCascadingParentContext(): void
    {
        $intSer = Serializers::int32();
        $strSer = Serializers::string();

        $infiniteTicks = new ResponseStreamingMethod('InfiniteTicks', 201, $intSer, $intSer);
        $slowLeaf = new Method('SlowLeaf', 202, $intSer, $strSer);
        $gatewayCall = new Method('GatewayCall', 203, $intSer, $strSer);

        $serverSawTickCancel = false;
        $leafSawCancel = false;

        $leafServer = new RpcServer();
        $leafServer->addMethod($slowLeaf, static function (int $sleepMs, ServerCallContext $ctx) use (&$leafSawCancel): string {
            $ctx->addCancelCallback(static function () use (&$leafSawCancel): void {
                $leafSawCancel = true;
            });
            $steps = \max(1, \intdiv($sleepMs, 15));
            for ($i = 0; $i < $steps; $i++) {
                if ($ctx->isCancelled()) {
                    throw new RpcError(RpcErrorCode::Cancelled, 'Leaf cancelled');
                }
                EventLoop::current()->sleep(0.015);
            }
            return 'leaf-ok';
        });
        $leafAddr = $leafServer->listen(0, '127.0.0.1');
        $leafClient = new StreamingRpcClient($leafAddr->url);

        $gatewayServer = new RpcServer();
        $gatewayServer->addMethod($infiniteTicks, static function (int $start, ServerCallContext $ctx) use (&$serverSawTickCancel): \Generator {
            $ctx->addCancelCallback(static function () use (&$serverSawTickCancel): void {
                $serverSawTickCancel = true;
            });
            $i = $start;
            while (!$ctx->isCancelled()) {
                yield $i++;
                EventLoop::current()->sleep(0.01);
            }
        });
        $gatewayServer->addMethod($gatewayCall, static function (int $sleepMs, ServerCallContext $ctx) use ($leafClient, $slowLeaf): string {
            return $leafClient->invokeRemote(
                $slowLeaf,
                $sleepMs,
                new CallOptions(parentContext: $ctx),
            );
        });
        $gwAddr = $gatewayServer->listen(0, '127.0.0.1');
        $gwClient = new StreamingRpcClient($gwAddr->url);

        try {
            // 1. Breaking out of foreach on ServerStreamingCall must IMMEDIATELY send RST_STREAM(CANCEL)
            $received = [];
            foreach ($gwClient->invokeRemote($infiniteTicks, 100) as $tick) {
                $received[] = $tick;
                if (\count($received) === 3) {
                    break;
                }
            }
            self::assertSame([100, 101, 102], $received);

            // Let event loop process the delivered RST_STREAM frame on server
            for ($i = 0; $i < 10 && !$serverSawTickCancel; $i++) {
                EventLoop::current()->sleep(0.01);
            }
            self::assertTrue($serverSawTickCancel, 'Server context should be cancelled after client foreach break');

            // 2. Cascading parentContext deadline propagation: gateway -> leaf exceeds 60ms timeout
            try {
                $gwClient->invokeRemote($gatewayCall, 400, new CallOptions(timeoutSecs: 0.06));
                self::fail('Expected DeadlineExceeded');
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::DeadlineExceeded, $e->errorCode);
            }
            for ($i = 0; $i < 10 && !$leafSawCancel; $i++) {
                EventLoop::current()->sleep(0.01);
            }
            self::assertTrue($leafSawCancel, 'Downstream leaf should observe cascaded cancellation');
        } finally {
            $gwClient->close();
            $leafClient->close();
            $gatewayServer->shutdown(0.5);
            $leafServer->shutdown(0.5);
        }
    }

    public function testHttp1SinglePortCompatibilityHealthWatchAndSubprocessServer(): void
    {
        // Spawn a real standalone multi-process PHP RpcServer running `$server->serve()`!
        $serverScript = <<<'PHP'
        <?php
        require $argv[1];
        use SkirClient\Method;
        use SkirClient\ResponseStreamingMethod;
        use SkirClient\RpcError;
        use SkirClient\RpcErrorCode;
        use SkirClient\Serializers;
        use SkirRpc\RpcServer;
        use SkirRpc\ServingStatus;

        $echo = new Method('SubEcho', 301, Serializers::string(), Serializers::string(), 'Subprocess unary');
        $stream = new ResponseStreamingMethod('SubStream', 302, Serializers::int32(), Serializers::string(), 'Subprocess stream');

        $server = new RpcServer(basePath: '/rpc', responseCompression: 'gzip', minCompressionBytes: 16);
        $server->setHealthStatus('billing', ServingStatus::Serving);

        $server->addMethod($echo, static function (string $req) use ($server): string {
            if ($req === 'fail_detail') {
                throw new RpcError(
                    RpcErrorCode::InvalidArgument,
                    'bad simple input',
                    detail: '{"field":"user_id","note":"100% 🚀"}',
                );
            }
            if ($req === 'flip_health') {
                $server->setHealthStatus('billing', ServingStatus::NotServing);
                return 'flipped';
            }
            if ($req === 'shutdown') {
                \SkirRpc\Internal\EventLoop::current()->addTimer(0.05, static fn() => $server->shutdown(1.0));
                return 'shutting_down';
            }
            return "sub:{$req}";
        });

        $server->addMethod($stream, static function (int $n): \Generator {
            for ($i = 0; $i < $n; $i++) {
                yield "chunk-{$i}";
            }
        });

        $addr = $server->listen(0, '127.0.0.1');
        fwrite(STDOUT, "READY {$addr->url}\n");
        fflush(STDOUT);
        $server->serve();
        PHP;

        $tmpFile = \tempnam(\sys_get_temp_dir(), 'skir_rpc_sub_');
        \assert(\is_string($tmpFile));
        \file_put_contents($tmpFile, $serverScript);
        $autoload = \dirname(__DIR__) . '/vendor/autoload.php';

        $pipes = [];
        $proc = \proc_open(
            [\PHP_BINARY, $tmpFile, $autoload],
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
        );
        self::assertIsResource($proc);

        try {
            $ready = \fgets($pipes[1]);
            self::assertIsString($ready);
            self::assertStringStartsWith('READY ', $ready);
            $url = \trim(\substr($ready, 6));

            $echo = new Method('SubEcho', 301, Serializers::string(), Serializers::string());
            $stream = new ResponseStreamingMethod('SubStream', 302, Serializers::int32(), Serializers::string());

            // 1. SimpleRpcClient (HTTP/1.1 POST) + raw HTTP/1.1 GET (browser TS compatibility) against RpcServer on the exact same port!
            $simple = new SimpleRpcClient($url);
            self::assertSame('sub:via-post', $simple->invokeRemote($echo, 'via-post'));
            try {
                $simple->invokeRemote($echo, 'fail_detail');
                self::fail('Expected InvalidArgument RpcError via SimpleRpcClient');
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::InvalidArgument, $e->errorCode);
                self::assertSame('bad simple input', $e->getMessage());
                self::assertSame('{"field":"user_id","note":"100% 🚀"}', $e->detail);
            }
            $rawGetJson = \file_get_contents($url . '?' . \rawurlencode('SubEcho:301::"via-get"'));
            self::assertSame('"sub:via-get"', $rawGetJson);

            // 2. HTTP/1.1 `?list`, `?studio`, `GET /rpc/healthz`, `OPTIONS` CORS preflight, and HTTP/1.1 framed streaming
            $listJson = \file_get_contents($url . '?list');
            self::assertIsString($listJson);
            $listParsed = \json_decode($listJson, true, 512, \JSON_THROW_ON_ERROR);
            self::assertIsArray($listParsed);
            self::assertCount(2, $listParsed['methods']);
            self::assertFalse($listParsed['methods'][0]['requestStream']);
            self::assertFalse($listParsed['methods'][0]['responseStream']);
            self::assertFalse($listParsed['methods'][1]['requestStream']);
            self::assertTrue($listParsed['methods'][1]['responseStream']);

            $studioHtml = \file_get_contents($url . '?studio');
            self::assertIsString($studioHtml);
            self::assertStringContainsString('<skir-studio-app>', $studioHtml);

            $healthzBody = \file_get_contents($url . '/healthz?service=billing');
            self::assertSame('SERVING', $healthzBody);

            // HTTP/1.1 chunked `application/skir` framed request (simulating browser WebStreamingRpcClient!)
            $framedReq = Framing::encodeEnvelopeFrame('3');
            $h1FramedCtx = \stream_context_create([
                'http' => [
                    'method' => 'POST',
                    'protocol_version' => 1.1,
                    'header' => "Content-Type: application/skir\r\nConnection: close",
                    'content' => $framedReq,
                ],
            ]);
            $rawFramedResp = \file_get_contents($url . '/SubStream:302', false, $h1FramedCtx);
            self::assertIsString($rawFramedResp);
            $fDec = new FrameDecoder();
            $frames = $fDec->push($rawFramedResp);
            $fDec->finish();
            self::assertCount(4, $frames); // 3 message frames + 1 0x02 end-stream frame
            self::assertStringStartsWith('skir', $frames[0]->payload);
            self::assertSame('chunk-0', Serializers::string()->fromBytes($frames[0]->payload));
            self::assertTrue($frames[3]->isEndStream);
            self::assertTrue($frames[3]->envelope?->isOk());

            // 3. StreamingRpcClient (HTTP/2) health check + live HealthWatch push notifications
            $h2Client = new StreamingRpcClient($url);
            self::assertSame(ServingStatus::Serving, $h2Client->checkHealth('billing'));

            $watchCall = $h2Client->watchHealth('billing');
            $statuses = [];
            EventLoop::current()->spawn(static function () use ($h2Client, $echo): void {
                EventLoop::current()->sleep(0.05);
                $h2Client->invokeRemote($echo, 'flip_health');
            });
            foreach ($watchCall as $st) {
                $statuses[] = $st;
                if (\count($statuses) === 2) {
                    break;
                }
            }
            self::assertSame([ServingStatus::Serving, ServingStatus::NotServing], $statuses);

            // Trigger clean shutdown
            self::assertSame('shutting_down', $h2Client->invokeRemote($echo, 'shutdown'));
            $h2Client->close();
        } finally {
            foreach ($pipes as $p) {
                if (\is_resource($p)) {
                    @\fclose($p);
                }
            }
            @\proc_terminate($proc);
            @\proc_close($proc);
            @\unlink($tmpFile);
        }
    }

    public function testDnsLoadBalancingMaxConcurrentStreamsWaitForReadyRetriesAndGoaway(): void
    {
        $intSer = Serializers::int32();
        $strSer = Serializers::string();
        $workMethod = new Method('Work', 401, $intSer, $strSer);
        $flakyMethod = new Method('Flaky', 402, $intSer, $strSer);

        // Server 1 & Server 2 with maxConcurrentStreams = 2 to test session pool scaling!
        $srv1 = new RpcServer(maxConcurrentStreams: 2);
        $srv2 = new RpcServer(maxConcurrentStreams: 2);

        $srv1->addMethod($workMethod, static function (int $n): string {
            EventLoop::current()->sleep(0.03);
            return "s1:{$n}";
        });
        $srv2->addMethod($workMethod, static function (int $n): string {
            EventLoop::current()->sleep(0.03);
            return "s2:{$n}";
        });

        $flakyCalls = 0;
        $srv1->addMethod($flakyMethod, static function () use (&$flakyCalls): string {
            $flakyCalls++;
            if ($flakyCalls < 3) {
                throw new RpcError(RpcErrorCode::Unavailable, 'transient overload');
            }
            return "ok-on-attempt-{$flakyCalls}";
        });

        $a1 = $srv1->listen(0, '127.0.0.1');
        $a2 = $srv2->listen(0, '127.0.0.1');

        $activeDnsRecords = [
            new DnsRecord('127.0.0.1', 4, $a1->port),
            new DnsRecord('127.0.0.1', 4, $a2->port),
        ];

        $dnsClient = new StreamingRpcClient(
            target: 'dns:///cluster.internal:80/',
            loadBalancingPolicy: 'round_robin',
            maxSessionsPerEndpoint: 3,
            dnsResolver: static function (string $host) use (&$activeDnsRecords): array {
                self::assertSame('cluster.internal', $host);
                return $activeDnsRecords;
            },
            retryPolicy: new RetryPolicy(maxAttempts: 3, initialBackoffSecs: 0.01, jitter: false),
        );

        try {
            // 1. Round-robin across both DNS endpoints + session scaling above MAX_CONCURRENT_STREAMS=2
            /** @var list<Deferred<string>> $futures */
            $futures = [];
            for ($i = 0; $i < 6; $i++) {
                /** @var Deferred<string> $d */
                $d = new Deferred();
                $futures[] = $d;
                $idx = $i;
                EventLoop::current()->spawn(static function () use ($dnsClient, $workMethod, $idx, $d): void {
                    try {
                        $d->resolve($dnsClient->invokeRemote($workMethod, $idx));
                    } catch (\Throwable $e) {
                        $d->reject($e);
                    }
                });
            }

            $results = [];
            foreach ($futures as $f) {
                $results[] = $f->await();
            }
            $fromS1 = \array_filter($results, static fn(string $r): bool => \str_starts_with($r, 's1:'));
            $fromS2 = \array_filter($results, static fn(string $r): bool => \str_starts_with($r, 's2:'));
            self::assertNotEmpty($fromS1);
            self::assertNotEmpty($fromS2);
            self::assertGreaterThanOrEqual(3, $dnsClient->activeSessionCount());

            // 2. Dynamic DNS update removing srv2 + RetryPolicy against srv1
            $activeDnsRecords = [new DnsRecord('127.0.0.1', 4, $a1->port)];
            $dnsClient->refreshDns();
            self::assertSame('ok-on-attempt-3', $dnsClient->invokeRemote($flakyMethod, 0));

            // 2b. Per-call retryPolicy: false disables client-level retries
            $flakyCalls = 0;
            try {
                $dnsClient->invokeRemote($flakyMethod, 0, new CallOptions(retryPolicy: false));
                self::fail('Expected Unavailable when retryPolicy is false');
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::Unavailable, $e->errorCode);
                self::assertSame(1, $flakyCalls);
            }

            // 3. Graceful GOAWAY drain: start an in-flight RPC on srv1, call srv1->shutdown(1.0), verify RPC completes!
            /** @var Deferred<string> $inFlight */
            $inFlight = new Deferred();
            EventLoop::current()->spawn(static function () use ($dnsClient, $workMethod, $inFlight): void {
                try {
                    $inFlight->resolve($dnsClient->invokeRemote($workMethod, 99));
                } catch (\Throwable $e) {
                    $inFlight->reject($e);
                }
            });
            EventLoop::current()->sleep(0.005);
            $srv1->shutdown(1.0);
            self::assertSame('s1:99', $inFlight->await());

            // 4. waitForReady: reserve a port, close it, start client call with waitForReady=true, then bind RpcServer 50ms later!
            $probe = \stream_socket_server('tcp://127.0.0.1:0');
            self::assertIsResource($probe);
            $probeName = \stream_socket_get_name($probe, false);
            \assert(\is_string($probeName));
            $delayedPort = (int) \explode(':', $probeName)[1];
            \fclose($probe);

            $delayedServer = new RpcServer();
            $delayedServer->addMethod($workMethod, static fn(int $n): string => "ready:{$n}");

            $waitClient = new StreamingRpcClient(
                target: "http://127.0.0.1:{$delayedPort}/",
                waitForReady: true,
                defaultTimeoutSecs: 3.0,
            );

            EventLoop::current()->addTimer(0.06, static function () use ($delayedServer, $delayedPort): void {
                $delayedServer->listen($delayedPort, '127.0.0.1');
            });

            self::assertSame('ready:7', $waitClient->invokeRemote($workMethod, 7));
            $waitClient->close();
            $delayedServer->shutdown(0.5);
        } finally {
            $dnsClient->close();
            $srv1->shutdown(0.5);
            $srv2->shutdown(0.5);
        }
    }

    public function testMutualTlsAlpnH2AndPeerCertificateInspection(): void
    {
        // Generate an ephemeral CA, server cert (SAN/CN=localhost), and client cert (CN=mtls-client-42) in memory!
        [$caCertPem, $caKey] = self::makeSelfSignedCa('Skir Test Root CA');
        [$srvCertPem, $srvKeyPem] = self::makeSignedCert('localhost', $caCertPem, $caKey, isServer: true);
        [$cliCertPem, $cliKeyPem] = self::makeSignedCert('mtls-client-42', $caCertPem, $caKey, isServer: false);

        $whoami = new Method('WhoAmI', 501, Serializers::string(), Serializers::string());

        $server = new RpcServer(
            tls: new TlsServerOptions(
                cert: $srvCertPem,
                key: $srvKeyPem,
                ca: $caCertPem,
                requireClientCert: true,
            ),
        );
        $server->addMethod($whoami, static function (string $greeting, ServerCallContext $ctx): string {
            $cn = 'none';
            if (\is_array($ctx->tlsPeerCertificate) && isset($ctx->tlsPeerCertificate['subject']) && \is_array($ctx->tlsPeerCertificate['subject'])) {
                $rawCn = $ctx->tlsPeerCertificate['subject']['CN'] ?? 'none';
                $cn = \is_string($rawCn) ? $rawCn : 'none';
            }
            return "{$greeting}:{$cn}";
        });

        $addr = $server->listen(0, '127.0.0.1');
        self::assertSame('https', $addr->protocol);

        $client = new StreamingRpcClient(
            target: $addr->url,
            tls: new TlsClientOptions(
                ca: $caCertPem,
                cert: $cliCertPem,
                key: $cliKeyPem,
                servername: 'localhost',
            ),
        );

        try {
            $res = $client->invokeRemote($whoami, 'hello');
            self::assertSame('hello:mtls-client-42', $res);
        } finally {
            $client->close();
            $server->shutdown(0.5);
        }
    }

    public function testFramedBinarySerializationAndMaxNestingDepth(): void
    {
        $serverScript = <<<'PHP'
        <?php
        declare(strict_types=1);
        require $argv[1];

        use SkirClient\Method;
        use SkirClient\Serializers;
        use SkirRpc\RpcServer;

        $echo = new Method('Echo', 601, Serializers::string(), Serializers::string());
        $nestedSer = Serializers::array(Serializers::array(Serializers::int32()));
        $nestedMethod = new Method('EchoNested', 602, $nestedSer, $nestedSer);

        $server = new RpcServer(maxNestingDepth: 2);
        $server->addMethod($echo, static fn(string $req): string => "echo:{$req}");
        $server->addMethod($nestedMethod, static fn(array $req): array => $req);

        $addr = $server->listen(0, '127.0.0.1');
        fwrite(STDOUT, "READY {$addr->url}\n");
        fflush(STDOUT);
        $server->serve();
        PHP;

        $tmpFile = \tempnam(\sys_get_temp_dir(), 'skir_rpc_depth_');
        \assert(\is_string($tmpFile));
        \file_put_contents($tmpFile, $serverScript);
        $autoload = \dirname(__DIR__) . '/vendor/autoload.php';

        $pipes = [];
        $proc = \proc_open(
            [\PHP_BINARY, $tmpFile, $autoload],
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
        );
        self::assertIsResource($proc);

        try {
            $ready = \fgets($pipes[1]);
            self::assertIsString($ready);
            self::assertStringStartsWith('READY ', $ready);
            $url = \trim(\substr($ready, 6));

            $nestedSer = Serializers::array(Serializers::array(Serializers::int32()));
            $deepSer = Serializers::array($nestedSer);
            $nestedMethod = new Method('EchoNested', 602, $nestedSer, $nestedSer);

            // 1. Raw HTTP/1.1 framed request with JSON payload: server accepts JSON transparently
            //    and responds with Skir binary ("skir" prefix).
            $jsonFrame = Framing::encodeEnvelopeFrame('"from-json"');
            $ctx = \stream_context_create([
                'http' => [
                    'method' => 'POST',
                    'protocol_version' => 1.1,
                    'header' => "Content-Type: application/skir\r\nConnection: close",
                    'content' => $jsonFrame,
                    'ignore_errors' => true,
                ],
            ]);
            $baseUrl = \rtrim($url, '/');
            $rawResp = \file_get_contents("{$baseUrl}/Echo:601", false, $ctx);
            self::assertIsString($rawResp);
            $dec = new FrameDecoder();
            $frames = $dec->push($rawResp);
            $dec->finish();
            self::assertGreaterThanOrEqual(2, \count($frames));
            self::assertFalse($frames[0]->isEndStream);
            self::assertStringStartsWith('skir', $frames[0]->payload);
            self::assertSame('echo:from-json', Serializers::string()->fromBytes($frames[0]->payload));

            // 2. Framed call at depth 2 succeeds
            $client = new StreamingRpcClient($url);
            try {
                self::assertSame([[1, 2]], $client->invokeRemote($nestedMethod, [[1, 2]]));
            } finally {
                $client->close();
            }

            // 3. Framed call exceeding depth 2 (binary depth 3) fails with InvalidArgument
            $deepFrame = Framing::encodeEnvelopeFrame($deepSer->toBytes([[[1]]])->toBytes());
            $deepCtx = \stream_context_create([
                'http' => [
                    'method' => 'POST',
                    'protocol_version' => 1.1,
                    'header' => "Content-Type: application/skir\r\nConnection: close",
                    'content' => $deepFrame,
                    'ignore_errors' => true,
                ],
            ]);
            $deepResp = \file_get_contents("{$baseUrl}/EchoNested:602", false, $deepCtx);
            self::assertIsString($deepResp);
            $dec2 = new FrameDecoder();
            $frames2 = $dec2->push($deepResp);
            $eos = null;
            foreach ($frames2 as $f) {
                if ($f->isEndStream) {
                    $eos = $f->envelope;
                }
            }
            self::assertNotNull($eos);
            self::assertSame(RpcErrorCode::InvalidArgument, $eos->errorCode);

            // 4. HTTP/1.1 unary colon-separated and JSON object depth enforcement
            $postUnary = static function (string $contentType, string $body) use ($url): int {
                $c = \stream_context_create([
                    'http' => [
                        'method' => 'POST',
                        'protocol_version' => 1.1,
                        'header' => "Content-Type: {$contentType}\r\nConnection: close",
                        'content' => $body,
                        'ignore_errors' => true,
                    ],
                ]);
                \file_get_contents($url, false, $c);
                $statusLine = \http_get_last_response_headers()[0] ?? '';
                \preg_match('/\s(\d{3})\s/', $statusLine, $m);
                return isset($m[1]) ? (int) $m[1] : 0;
            };

            self::assertSame(200, $postUnary('text/plain', 'EchoNested:602::[[1,2]]'));
            self::assertSame(400, $postUnary('text/plain', 'EchoNested:602::[[[1]]]'));
            self::assertSame(200, $postUnary('application/json', '{"method":"EchoNested","request":[[1,2]]}'));
            self::assertSame(400, $postUnary('application/json', '{"method":"EchoNested","request":[[[1]]]}'));
        } finally {
            @\proc_terminate($proc);
            foreach ($pipes as $p) {
                if (\is_resource($p)) {
                    @\fclose($p);
                }
            }
            @\proc_terminate($proc);
            @\proc_close($proc);
            @\unlink($tmpFile);
        }
    }

    public function testExposeSchema(): void
    {
        $runServer = static function (string $exposeArg): array {
            $serverScript = <<<'PHP'
            <?php
            declare(strict_types=1);
            require $argv[1];

            use SkirClient\Method;
            use SkirClient\Serializers;
            use SkirRpc\RpcServer;

            $echo = new Method('Echo', 603, Serializers::string(), Serializers::string());
            $expose = $argv[2] === 'true';
            $server = $expose ? new RpcServer(basePath: '/rpc') : new RpcServer(basePath: '/rpc', exposeSchema: false);
            $server->addMethod($echo, static fn(string $req): string => "echo:{$req}");

            $addr = $server->listen(0, '127.0.0.1');
            fwrite(STDOUT, "READY {$addr->url}\n");
            fflush(STDOUT);
            $server->serve();
            PHP;

            $tmpFile = \tempnam(\sys_get_temp_dir(), 'skir_rpc_schema_');
            \assert(\is_string($tmpFile));
            \file_put_contents($tmpFile, $serverScript);
            $autoload = \dirname(__DIR__) . '/vendor/autoload.php';

            $pipes = [];
            $proc = \proc_open(
                [\PHP_BINARY, $tmpFile, $autoload, $exposeArg],
                [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
                $pipes,
            );
            \assert(\is_resource($proc));
            $ready = \fgets($pipes[1]);
            \assert(\is_string($ready) && \str_starts_with($ready, 'READY '));
            $url = \trim(\substr($ready, 6));
            return [$proc, $pipes, $tmpFile, $url];
        };

        $cleanup = static function (mixed $proc, array $pipes, string $tmpFile): void {
            if (\is_resource($proc)) {
                @\proc_terminate($proc);
            }
            foreach ($pipes as $p) {
                if (\is_resource($p)) {
                    @\fclose($p);
                }
            }
            if (\is_resource($proc)) {
                @\proc_close($proc);
            }
            @\unlink($tmpFile);
        };

        $httpGet = static function (string $targetUrl): array {
            $ctx = \stream_context_create([
                'http' => [
                    'method' => 'GET',
                    'protocol_version' => 1.1,
                    'header' => "Connection: close",
                    'ignore_errors' => true,
                ],
            ]);
            $body = \file_get_contents($targetUrl, false, $ctx);
            $headers = \http_get_last_response_headers() ?? [];
            $statusLine = $headers[0] ?? '';
            \preg_match('/\s(\d{3})\s/', $statusLine, $m);
            $status = isset($m[1]) ? (int) $m[1] : 0;
            $contentType = '';
            foreach ($headers as $h) {
                if (\stripos($h, 'content-type:') === 0) {
                    $contentType = \trim(\substr($h, 13));
                }
            }
            return [$status, $contentType, \is_string($body) ? $body : ''];
        };

        // Default (exposeSchema: true)
        [$proc1, $pipes1, $tmp1, $url1] = $runServer('true');
        try {
            foreach (['?list', '?studio', ''] as $suffix) {
                [$status] = $httpGet($url1 . $suffix);
                self::assertSame(200, $status);
            }
        } finally {
            $cleanup($proc1, $pipes1, $tmp1);
        }

        // exposeSchema: false
        [$proc2, $pipes2, $tmp2, $url2] = $runServer('false');
        try {
            foreach (['?list', '?studio', ''] as $suffix) {
                [$status, $contentType, $body] = $httpGet($url2 . $suffix);
                self::assertSame(404, $status);
                self::assertSame('text/plain; charset=utf-8', $contentType);
                self::assertSame('not found', $body);
            }

            // Normal RPC still succeeds
            $echo = new Method('Echo', 603, Serializers::string(), Serializers::string());
            $simple = new SimpleRpcClient($url2);
            self::assertSame('echo:hello', $simple->invokeRemote($echo, 'hello'));
        } finally {
            $cleanup($proc2, $pipes2, $tmp2);
        }
    }

    /**
     * @return array{0: string, 1: \OpenSSLAsymmetricKey}
     */
    private static function makeSelfSignedCa(string $cn): array
    {
        $key = \openssl_pkey_new(['private_key_bits' => 2048, 'private_key_type' => \OPENSSL_KEYTYPE_RSA]);
        \assert($key instanceof \OpenSSLAsymmetricKey);
        $csr = \openssl_csr_new(['commonName' => $cn], $key, ['digest_alg' => 'sha256']);
        \assert($csr instanceof \OpenSSLCertificateSigningRequest);
        $cert = \openssl_csr_sign($csr, null, $key, 2, ['digest_alg' => 'sha256']);
        \assert($cert instanceof \OpenSSLCertificate);
        $certPem = '';
        \openssl_x509_export($cert, $certPem);
        return [$certPem, $key];
    }

    /**
     * @return array{0: string, 1: string}
     */
    private static function makeSignedCert(
        string $cn,
        string $caCertPem,
        \OpenSSLAsymmetricKey $caKey,
        bool $isServer,
    ): array {
        $key = \openssl_pkey_new(['private_key_bits' => 2048, 'private_key_type' => \OPENSSL_KEYTYPE_RSA]);
        \assert($key instanceof \OpenSSLAsymmetricKey);

        $extSection = $isServer
            ? "subjectAltName = DNS:localhost,IP:127.0.0.1\nextendedKeyUsage = serverAuth\n"
            : "extendedKeyUsage = clientAuth\n";
        $cnf = "[req]\ndistinguished_name = dn\n[dn]\n[v3_ext]\nbasicConstraints = CA:FALSE\nkeyUsage = digitalSignature,keyEncipherment\n{$extSection}";
        $tmpCnf = \tempnam(\sys_get_temp_dir(), 'skir_ossl_');
        \assert(\is_string($tmpCnf));
        \file_put_contents($tmpCnf, $cnf);

        try {
            $csr = \openssl_csr_new(['commonName' => $cn], $key, ['digest_alg' => 'sha256', 'config' => $tmpCnf]);
            \assert($csr instanceof \OpenSSLCertificateSigningRequest);
            $cert = \openssl_csr_sign(
                $csr,
                $caCertPem,
                $caKey,
                2,
                ['digest_alg' => 'sha256', 'config' => $tmpCnf, 'x509_extensions' => 'v3_ext'],
                \mt_rand(1000, 9_999_999),
            );
            \assert($cert instanceof \OpenSSLCertificate);
            $certPem = '';
            $keyPem = '';
            \openssl_x509_export($cert, $certPem);
            \openssl_pkey_export($key, $keyPem);
            return [$certPem, $keyPem];
        } finally {
            @\unlink($tmpCnf);
        }
    }
}
