<?php

declare(strict_types=1);

namespace SkirClient\Tests;

use PHPUnit\Framework\TestCase;
use SkirClient\AnyMethod;
use SkirClient\BidiStreamingMethod;
use SkirClient\Headers;
use SkirClient\HeadersBuilder;
use SkirClient\Method;
use SkirClient\MethodErrorInfo;
use SkirClient\PackedErrorDetail;
use SkirClient\RequestStreamingMethod;
use SkirClient\ResponseStreamingMethod;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\Serializers;
use SkirClient\Service;
use SkirClient\SimpleRpcClient;
use SkirClient\Timestamp;

final class RpcTypesTest extends TestCase
{
    public function testMethodDescriptors(): void
    {
        $unary = new Method('Unary', 1, Serializers::string(), Serializers::int32(), 'doc1');
        $respStream = new ResponseStreamingMethod('RespStream', 2, Serializers::string(), Serializers::int32(), 'doc2');
        $reqStream = new RequestStreamingMethod('ReqStream', 3, Serializers::string(), Serializers::int32(), 'doc3');
        $bidiStream = new BidiStreamingMethod('BidiStream', 4, Serializers::string(), Serializers::int32(), 'doc4');

        self::assertInstanceOf(AnyMethod::class, $unary);
        self::assertInstanceOf(AnyMethod::class, $respStream);
        self::assertInstanceOf(AnyMethod::class, $reqStream);
        self::assertInstanceOf(AnyMethod::class, $bidiStream);

        self::assertFalse($unary->requestStream);
        self::assertFalse($unary->responseStream);

        self::assertFalse($respStream->requestStream);
        self::assertTrue($respStream->responseStream);

        self::assertTrue($reqStream->requestStream);
        self::assertFalse($reqStream->responseStream);

        self::assertTrue($bidiStream->requestStream);
        self::assertTrue($bidiStream->responseStream);
    }

    public function testHeadersAndHeadersBuilder(): void
    {
        $empty = Headers::empty();
        self::assertTrue($empty->isEmpty());
        self::assertSame(0, \count($empty));
        self::assertSame([], $empty->keys());
        self::assertSame([], $empty->entries());
        self::assertSame([], $empty->toMultiMap());
        self::assertNull($empty->get('x-missing'));
        self::assertNull($empty->getFirst('x-missing'));
        self::assertSame([], $empty->getAll('x-missing'));

        $h = Headers::from([
            'X-Foo' => 'bar',
            'X-Multi' => ['a', 'b'],
            'X-Ignored' => null,
        ]);
        self::assertSame($h, Headers::from($h));
        self::assertTrue($h->has('x-foo'));
        self::assertTrue($h->has('X-FOO'));
        self::assertFalse($h->has('x-ignored'));
        self::assertSame('bar', $h->get('X-FOO'));
        self::assertSame('bar', $h->getFirst('X-FOO'));
        self::assertSame('a, b', $h->get('x-multi'));
        self::assertSame('a', $h->getFirst('x-multi'));
        self::assertSame(['a', 'b'], $h->getAll('X-MULTI'));
        self::assertSame(3, \count($h));
        self::assertFalse($h->isEmpty());

        // Immutable withAppended / withSet / without leave original untouched
        $hAppended = $h->withAppended('x-foo', 'baz');
        self::assertSame('bar', $h->get('x-foo'));
        self::assertSame('bar, baz', $hAppended->get('x-foo'));
        self::assertSame(['bar', 'baz'], $hAppended->getAll('x-foo'));

        $hSet = $hAppended->withSet('X-FOO', 'single');
        self::assertSame(['single'], $hSet->getAll('x-foo'));
        self::assertSame('bar, baz', $hAppended->get('x-foo'));

        $overridden = $hAppended->overriddenWith(['X-FOO' => 'new']);
        self::assertSame('new', $overridden->get('x-foo'));
        self::assertSame('a, b', $overridden->get('x-multi'));
        self::assertSame('bar, baz', $hAppended->get('x-foo'));

        $merged = $overridden->mergedWith(Headers::of([['X-Foo', 'extra'], ['x-new', '1']]));
        self::assertSame(['new', 'extra'], $merged->getAll('x-foo'));
        self::assertSame('1', $merged->get('x-new'));

        $pairs = [];
        foreach ($merged as [$k, $v]) {
            $pairs[] = "{$k}={$v}";
        }
        self::assertContains('x-foo=new', $pairs);
        self::assertContains('x-foo=extra', $pairs);

        $cleared = $merged->without('X-FOO')->without('x-multi')->without('x-new');
        self::assertTrue($cleared->isEmpty());
        self::assertSame(0, \count($cleared));
        self::assertSame([], $cleared->toMultiMap());

        // HeadersBuilder mutable workflow
        $builder = Headers::builder(['X-Request-Id' => 'req-1'])
            ->append('X-Tag', 'blue')
            ->add('x-tag', 'green');
        self::assertInstanceOf(HeadersBuilder::class, $builder);
        self::assertTrue($builder->has('x-tag'));
        self::assertSame('blue', $builder->getFirst('X-TAG'));
        self::assertSame('blue, green', $builder->get('x-tag'));
        self::assertSame(['blue', 'green'], $builder->getAll('x-tag'));
        self::assertSame(3, \count($builder));
        self::assertFalse($builder->isEmpty());
        self::assertSame(['x-request-id', 'x-tag'], $builder->keys());

        $built = $builder->build();
        // Subsequent builder mutations must not mutate already-built Headers
        $builder->set('x-tag', 'mutated')->delete('x-request-id');
        self::assertSame(['blue', 'green'], $built->getAll('x-tag'));
        self::assertSame('req-1', $built->get('x-request-id'));
        self::assertSame(['mutated'], $builder->getAll('x-tag'));
        self::assertFalse($builder->has('x-request-id'));

        $builder->clear();
        self::assertTrue($builder->isEmpty());
        self::assertSame(0, \count($builder));
    }

    public function testRpcErrorCodeAndRpcErrorDetails(): void
    {
        self::assertCount(16, RpcErrorCode::cases());
        for ($i = 1; $i <= 16; $i++) {
            $code = RpcErrorCode::fromWireNumber($i);
            self::assertNotNull($code);
            self::assertSame($i, $code->wireNumber());
            self::assertSame($code, RpcErrorCode::fromCode($code->value));
            self::assertSame($code, RpcErrorCode::fromCode(\strtoupper($code->value)));
            self::assertGreaterThanOrEqual(400, $code->httpStatus());
        }
        self::assertNull(RpcErrorCode::fromWireNumber(0));
        self::assertNull(RpcErrorCode::fromWireNumber(17));
        self::assertNull(RpcErrorCode::fromCode(null));
        self::assertNull(RpcErrorCode::fromCode('not_a_code'));

        self::assertSame(RpcErrorCode::InvalidArgument, RpcErrorCode::fromHttpStatus(400));
        self::assertSame(RpcErrorCode::Unauthenticated, RpcErrorCode::fromHttpStatus(401));
        self::assertSame(RpcErrorCode::PermissionDenied, RpcErrorCode::fromHttpStatus(403));
        self::assertSame(RpcErrorCode::NotFound, RpcErrorCode::fromHttpStatus(404));
        self::assertSame(RpcErrorCode::DeadlineExceeded, RpcErrorCode::fromHttpStatus(504));
        self::assertSame(RpcErrorCode::ResourceExhausted, RpcErrorCode::fromHttpStatus(429));
        self::assertSame(RpcErrorCode::Cancelled, RpcErrorCode::fromHttpStatus(499));
        self::assertSame(RpcErrorCode::Unavailable, RpcErrorCode::fromHttpStatus(503));
        self::assertSame(RpcErrorCode::FailedPrecondition, RpcErrorCode::fromHttpStatus(418));
        self::assertSame(RpcErrorCode::Internal, RpcErrorCode::fromHttpStatus(500));

        $strSer = Serializers::string();
        $arrSer = Serializers::array($strSer);
        self::assertSame('primitive:string', RpcError::getSerializerTypeId($strSer));
        self::assertSame('array:{"item":{"kind":"primitive","value":"string"}}', RpcError::getSerializerTypeId($arrSer));

        $err = (new RpcError(RpcErrorCode::ResourceExhausted, 'quota full', ['x-retry-after' => '5']))
            ->withDetail($strSer, 'first')
            ->withDetail($arrSer, ['a', 'b'])
            ->withDetail($strSer, 'second');

        self::assertInstanceOf(\RuntimeException::class, $err);
        self::assertSame(RpcErrorCode::ResourceExhausted, $err->errorCode);
        self::assertSame(RpcErrorCode::ResourceExhausted->wireNumber(), $err->getCode());
        self::assertSame('quota full', $err->getMessage());
        self::assertSame('5', $err->headers->get('X-Retry-After'));
        self::assertSame('first', $err->getDetail($strSer));
        self::assertSame(['first', 'second'], $err->getDetails($strSer));
        self::assertSame(['a', 'b'], $err->getDetail($arrSer));
        self::assertNull($err->getDetail(Serializers::int32()));

        $packed = $err->packedDetails();
        self::assertCount(3, $packed);
        self::assertInstanceOf(PackedErrorDetail::class, $packed[0]);

        $rehydrated = (new RpcError('not_found'))->withPackedDetails($packed);
        self::assertSame(RpcErrorCode::NotFound, $rehydrated->errorCode);
        self::assertSame(RpcErrorCode::NotFound->wireNumber(), $rehydrated->getCode());
        self::assertSame('not_found', $rehydrated->getMessage());
        self::assertSame(['first', 'second'], $rehydrated->getDetails($strSer));
    }

    public function testServiceRpcErrorAndMetaTransformer(): void
    {
        $optEcho = new Method(
            'OptEcho',
            201,
            Serializers::optional(Serializers::string()),
            Serializers::optional(Serializers::string()),
        );

        $loggedErrors = [];
        /** @var Service<array{isAdmin: bool}> $svc */
        $svc = new Service(
            canSendUnknownErrorMessage: static fn(MethodErrorInfo $info): bool => $info->requestMeta['isAdmin'] ?? false,
            errorLogger: static function (MethodErrorInfo $info) use (&$loggedErrors): void {
                $loggedErrors[] = $info->method->name . ':' . $info->error->getMessage();
            },
        );

        $svc->addMethod($optEcho, static function (?string $req, array $meta): ?string {
            if ($req === 'deny') {
                throw new RpcError(RpcErrorCode::PermissionDenied, 'denied by policy');
            }
            if ($req === 'crash') {
                throw new \LogicException('secret stack detail');
            }
            return $req === null ? null : ('ok:' . $req);
        });

        // Optional null request in JSON object format
        $rNull = $svc->handleRequest('{"method":"OptEcho","request":null}', ['isAdmin' => false]);
        self::assertSame(200, $rNull->statusCode);
        self::assertSame('null', $rNull->data);

        // RpcError is never masked even when isAdmin = false
        $rDeny = $svc->handleRequest('OptEcho:201::"deny"', ['isAdmin' => false]);
        self::assertSame(403, $rDeny->statusCode);
        self::assertSame('denied by policy', $rDeny->data);

        // Unknown error masked for non-admin, exposed for admin
        $rMasked = $svc->handleRequest('OptEcho:201::"crash"', ['isAdmin' => false]);
        self::assertSame(500, $rMasked->statusCode);
        self::assertSame('server error', $rMasked->data);

        $rExposed = $svc->handleRequest('OptEcho:201::"crash"', ['isAdmin' => true]);
        self::assertSame(500, $rExposed->statusCode);
        self::assertSame('server error: secret stack detail', $rExposed->data);

        self::assertCount(3, $loggedErrors);

        // withMetaTransformer
        $adapted = $svc->withMetaTransformer(
            static fn(string $role): array => ['isAdmin' => $role === 'admin'],
        );
        $rAdapted = $adapted->handleRequest('OptEcho:201::"hello"', 'guest');
        self::assertSame(200, $rAdapted->statusCode);
        self::assertSame('"ok:hello"', $rAdapted->data);
    }

    public function testSimpleRpcClientDeadlinesAndLiveRoundTrip(): void
    {
        $echo = new Method('Echo', 301, Serializers::string(), Serializers::string());
        $expiredClient = new SimpleRpcClient('http://127.0.0.1:9/rpc');

        try {
            $expiredClient->invokeRemote(
                $echo,
                'hi',
                deadline: Timestamp::fromUnixMillis(1000),
            );
            self::fail('Expected DeadlineExceeded');
        } catch (RpcError $e) {
            self::assertSame(RpcErrorCode::DeadlineExceeded, $e->errorCode);
        }

        // Start a lightweight single-request PHP stream_socket_server in a background PHP subprocess
        $serverCode = <<<'PHP'
        <?php
        require $argv[1];
        use SkirClient\Method;
        use SkirClient\RpcError;
        use SkirClient\RpcErrorCode;
        use SkirClient\Serializers;
        use SkirClient\Service;

        $method = new Method('Echo', 301, Serializers::string(), Serializers::string());
        $svc = new Service();
        $svc->addMethod($method, static function (string $req, array $hdrs): string {
            if ($req === 'missing') {
                throw new RpcError(RpcErrorCode::NotFound, 'item missing');
            }
            return $req . ':' . ($hdrs['x-auth'] ?? 'none');
        });

        $sock = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
        $name = stream_socket_get_name($sock, false);
        fwrite(STDOUT, "READY http://{$name}/rpc\n");
        fflush(STDOUT);

        for ($i = 0; $i < 3; $i++) {
            $conn = @stream_socket_accept($sock, 5);
            if ($conn === false) {
                break;
            }
            $raw = '';
            while (!str_contains($raw, "\r\n\r\n")) {
                $chunk = fread($conn, 8192);
                if ($chunk === '' || $chunk === false) {
                    break;
                }
                $raw .= $chunk;
            }
            [$head, $rest] = explode("\r\n\r\n", $raw, 2);
            $lines = explode("\r\n", $head);
            [$httpMethod, $target] = explode(' ', $lines[0]);
            $hdrs = [];
            $contentLen = 0;
            foreach (array_slice($lines, 1) as $line) {
                if (str_contains($line, ':')) {
                    [$k, $v] = explode(':', $line, 2);
                    $k = strtolower(trim($k));
                    $hdrs[$k] = trim($v);
                    if ($k === 'content-length') {
                        $contentLen = (int) trim($v);
                    }
                }
            }
            while (strlen($rest) < $contentLen) {
                $chunk = fread($conn, $contentLen - strlen($rest));
                if ($chunk === '' || $chunk === false) {
                    break;
                }
                $rest .= $chunk;
            }
            if ($httpMethod === 'GET') {
                $qPos = strpos($target, '?');
                $body = $qPos !== false ? rawurldecode(substr($target, $qPos + 1)) : '';
            } else {
                $body = substr($rest, 0, $contentLen);
            }
            $resp = $svc->handleRequest($body, $hdrs);
            $out = "HTTP/1.1 {$resp->statusCode} OK\r\n"
                . "Content-Type: {$resp->contentType}\r\n"
                . "X-Server-Tag: php-test\r\n"
                . 'Content-Length: ' . strlen($resp->data) . "\r\n"
                . "Connection: close\r\n\r\n"
                . $resp->data;
            fwrite($conn, $out);
            fclose($conn);
        }
        fclose($sock);
        PHP;

        $tmpScript = \tempnam(\sys_get_temp_dir(), 'skir_h1_test_');
        \assert(\is_string($tmpScript));
        \file_put_contents($tmpScript, $serverCode);
        $autoloadPath = \dirname(__DIR__) . '/vendor/autoload.php';
        $cmd = [\PHP_BINARY, $tmpScript, $autoloadPath];
        $pipes = [];
        $proc = \proc_open(
            $cmd,
            [
                0 => ['pipe', 'r'],
                1 => ['pipe', 'w'],
                2 => ['pipe', 'w'],
            ],
            $pipes,
        );
        self::assertIsResource($proc);

        try {
            $readyLine = \fgets($pipes[1]);
            self::assertIsString($readyLine);
            self::assertStringStartsWith('READY ', $readyLine);
            $url = \trim(\substr($readyLine, 6));

            $client = new SimpleRpcClient(
                $url,
                headers: static fn(Method $m): array => ['x-auth' => 'token-' . $m->name],
                defaultTimeoutSecs: 5.0,
            );

            $capturedHeader = null;
            $res1 = $client->invokeRemote(
                $echo,
                'hello',
                onHeaders: static function (Headers $h) use (&$capturedHeader): void {
                    $capturedHeader = $h->get('x-server-tag');
                },
            );
            self::assertSame('hello:token-Echo', $res1);
            self::assertSame('php-test', $capturedHeader);

            $res2 = $client->invokeRemote(
                $echo,
                'cached',
                headers: Headers::builder()->set('x-auth', 'override'),
            );
            self::assertSame('cached:override', $res2);

            try {
                $client->invokeRemote($echo, 'missing');
                self::fail('Expected NotFound RpcError');
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::NotFound, $e->errorCode);
                self::assertSame('item missing', $e->getMessage());
                self::assertSame('php-test', $e->headers->get('x-server-tag'));
            }

            $client->close();
        } finally {
            foreach ($pipes as $p) {
                if (\is_resource($p)) {
                    @\fclose($p);
                }
            }
            @\proc_close($proc);
            @\unlink($tmpScript);
        }
    }

    public function testServiceMaxNestingDepth(): void
    {
        $nestedSer = Serializers::array(Serializers::array(Serializers::int32()));
        $method = new Method('EchoNested', 2002, $nestedSer, $nestedSer);
        /** @var Service<mixed> $service */
        $service = new Service(maxNestingDepth: 2);
        $service->addMethod($method, static fn(array $req): array => $req);

        // Colon-separated: depth 2 accepted
        $okColon = $service->handleRequest('EchoNested:2002::[[1,2]]');
        self::assertSame(200, $okColon->statusCode);
        self::assertSame('[[1,2]]', $okColon->data);

        // Colon-separated: depth 3 rejected with 400
        $deepColon = $service->handleRequest('EchoNested:2002::[[[1]]]');
        self::assertSame(400, $deepColon->statusCode);
        self::assertStringContainsString('Maximum JSON nesting depth', $deepColon->data);

        // JSON object format: request depth 2 accepted
        $okJson = $service->handleRequest('{"method":"EchoNested","request":[[1,2]]}');
        self::assertSame(200, $okJson->statusCode);

        // JSON object format: request depth 3 rejected with 400
        $deepJson = $service->handleRequest('{"method":"EchoNested","request":[[[1]]]}');
        self::assertSame(400, $deepJson->statusCode);
        self::assertStringContainsString('Maximum JSON nesting depth', $deepJson->data);
    }
}
