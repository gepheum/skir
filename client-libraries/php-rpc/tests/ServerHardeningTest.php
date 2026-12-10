<?php

declare(strict_types=1);

namespace SkirRpc\Tests;

use PHPUnit\Framework\TestCase;
use SkirRpc\Internal\H2Constants;
use SkirRpc\Internal\Hpack;

final class ServerHardeningTest extends TestCase
{
    /**
     * Spawns a standalone RpcServer subprocess with custom hardening options.
     *
     * @return array{proc: resource, pipes: array<int, resource>, tmpFile: string, host: string, port: int, url: string}
     */
    private static function startHardenedServer(
        int $maxReceiveMessageBytes = 256,
        int $maxConcurrentStreams = 2,
        int $maxRapidResets = 5,
        int $headerReadTimeoutMs = 2000,
        int $idleTimeoutMs = 2000,
    ): array {
        $script = <<<PHP
        <?php
        declare(strict_types=1);
        require \$argv[1];

        use SkirClient\\Method;
        use SkirClient\\Serializers;
        use SkirRpc\\Internal\\EventLoop;
        use SkirRpc\\RpcServer;
        use SkirRpc\\ServerCallContext;

        \$echo = new Method('Echo', 701, Serializers::string(), Serializers::string());
        \$slow = new Method('Slow', 702, Serializers::string(), Serializers::string());

        \$server = new RpcServer(
            maxReceiveMessageBytes: {$maxReceiveMessageBytes},
            maxConcurrentStreams: {$maxConcurrentStreams},
            headerReadTimeoutMs: {$headerReadTimeoutMs},
            idleTimeoutMs: {$idleTimeoutMs},
            maxRapidResets: {$maxRapidResets},
        );
        \$server->addMethod(\$echo, static fn(string \$req): string => "ok:{\$req}");
        \$server->addMethod(\$slow, static function (string \$req, ServerCallContext \$ctx): string {
            EventLoop::current()->sleep(5.0);
            return "slow:{\$req}";
        });

        \$addr = \$server->listen(0, '127.0.0.1');
        fwrite(STDOUT, "READY {\$addr->host} {\$addr->port} {\$addr->url}\\n");
        fflush(STDOUT);
        \$server->serve();
        PHP;

        $tmpFile = \tempnam(\sys_get_temp_dir(), 'skir_rpc_harden_');
        \assert(\is_string($tmpFile));
        \file_put_contents($tmpFile, $script);
        $autoload = \dirname(__DIR__) . '/vendor/autoload.php';

        $pipes = [];
        $proc = \proc_open(
            [\PHP_BINARY, $tmpFile, $autoload],
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
        );
        self::assertIsResource($proc);

        $ready = \fgets($pipes[1]);
        self::assertIsString($ready, 'Server failed to print READY line');
        self::assertStringStartsWith('READY ', $ready);
        $parts = \explode(' ', \trim($ready));
        self::assertCount(4, $parts);

        return [
            'proc' => $proc,
            'pipes' => $pipes,
            'tmpFile' => $tmpFile,
            'host' => $parts[1],
            'port' => (int) $parts[2],
            'url' => $parts[3],
        ];
    }

    /**
     * @param array{proc: resource, pipes: array<int, resource>, tmpFile: string, host: string, port: int, url: string} $srv
     */
    private static function stopHardenedServer(array $srv): void
    {
        \proc_terminate($srv['proc']);
        foreach ($srv['pipes'] as $p) {
            @\fclose($p);
        }
        \proc_close($srv['proc']);
        @\unlink($srv['tmpFile']);
    }

    private static function buildH2Frame(int $type, int $flags, int $streamId, string $payload): string
    {
        $len = \strlen($payload);
        return \chr(($len >> 16) & 0xff)
            . \chr(($len >> 8) & 0xff)
            . \chr($len & 0xff)
            . \chr($type & 0xff)
            . \chr($flags & 0xff)
            . \pack('N', $streamId & 0x7fffffff)
            . $payload;
    }

    /**
     * Reads exactly `$len` bytes from a blocking socket with timeout.
     *
     * @param resource $sock
     */
    private static function readExact(mixed $sock, int $len): ?string
    {
        $buf = '';
        while (\strlen($buf) < $len) {
            $rem = $len - \strlen($buf);
            \assert($rem >= 1);
            $chunk = @\fread($sock, $rem);
            if ($chunk === false || $chunk === '') {
                $meta = \stream_get_meta_data($sock);
                if ($meta['timed_out'] || $meta['eof']) {
                    return null;
                }
                return null;
            }
            $buf .= $chunk;
        }
        return $buf;
    }

    /**
     * Reads one HTTP/2 frame from a blocking socket.
     *
     * @param resource $sock
     * @return ?array{type: int, flags: int, streamId: int, payload: string}
     */
    private static function readH2Frame(mixed $sock): ?array
    {
        $hdr = self::readExact($sock, 9);
        if ($hdr === null) {
            return null;
        }
        $len = (\ord($hdr[0]) << 16) | (\ord($hdr[1]) << 8) | \ord($hdr[2]);
        $type = \ord($hdr[3]);
        $flags = \ord($hdr[4]);
        /** @var array{1: int} $sid */
        $sid = \unpack('N', \substr($hdr, 5, 4));
        $streamId = $sid[1] & 0x7fffffff;
        $payload = $len > 0 ? self::readExact($sock, $len) : '';
        if ($payload === null) {
            return null;
        }
        return [
            'type' => $type,
            'flags' => $flags,
            'streamId' => $streamId,
            'payload' => $payload,
        ];
    }

    /**
     * Sends a raw HTTP/1.1 request and returns the full response string.
     */
    private static function rawHttp1Exchange(string $host, int $port, string $rawRequest): string
    {
        $sock = \stream_socket_client("tcp://{$host}:{$port}", $errno, $errstr, 2.0);
        self::assertIsResource($sock, "Failed to connect: {$errstr}");
        \stream_set_timeout($sock, 2);
        \fwrite($sock, $rawRequest);
        $resp = '';
        while (!\feof($sock)) {
            $chunk = @\fread($sock, 8192);
            if ($chunk === false || $chunk === '') {
                break;
            }
            $resp .= $chunk;
        }
        \fclose($sock);
        return $resp;
    }

    public function testHttp1UnaryBodySizeCapAndHeaderLimit(): void
    {
        $srv = self::startHardenedServer(maxReceiveMessageBytes: 128);
        try {
            // 1. POST within maxReceiveMessageBytes -> 200
            $smallBody = 'Echo:701:dense:"hi"';
            $reqOk = "POST / HTTP/1.1\r\n"
                . "Host: localhost\r\n"
                . "Content-Type: text/plain\r\n"
                . 'Content-Length: ' . \strlen($smallBody) . "\r\n"
                . "Connection: close\r\n\r\n"
                . $smallBody;
            $respOk = self::rawHttp1Exchange($srv['host'], $srv['port'], $reqOk);
            self::assertStringStartsWith('HTTP/1.1 200 ', $respOk);
            self::assertStringContainsString('"ok:hi"', $respOk);

            // 2. Oversized Content-Length -> immediate 413 without needing body bytes
            $reqCl413 = "POST / HTTP/1.1\r\n"
                . "Host: localhost\r\n"
                . "Content-Type: text/plain\r\n"
                . "Content-Length: 999999\r\n"
                . "Connection: keep-alive\r\n\r\n";
            $respCl413 = self::rawHttp1Exchange($srv['host'], $srv['port'], $reqCl413);
            self::assertStringStartsWith('HTTP/1.1 413 Payload Too Large', $respCl413);
            self::assertStringContainsString("connection: close\r\n", \strtolower($respCl413));

            // 3. Oversized chunked POST (chunk size declared > 128) -> immediate 413 before reading chunk
            $reqChunked413 = "POST / HTTP/1.1\r\n"
                . "Host: localhost\r\n"
                . "Content-Type: text/plain\r\n"
                . "Transfer-Encoding: chunked\r\n"
                . "Connection: keep-alive\r\n\r\n"
                . "100\r\n"; // 256 bytes > 128
            $respChunked413 = self::rawHttp1Exchange($srv['host'], $srv['port'], $reqChunked413);
            self::assertStringStartsWith('HTTP/1.1 413 Payload Too Large', $respChunked413);
            self::assertStringContainsString("connection: close\r\n", \strtolower($respChunked413));

            // 4. Multi-chunk POST whose cumulative size exceeds 128 -> 413
            $chunkA = \str_repeat('a', 80);
            $chunkB = \str_repeat('b', 80);
            $reqMultiChunk413 = "POST / HTTP/1.1\r\n"
                . "Host: localhost\r\n"
                . "Content-Type: text/plain\r\n"
                . "Transfer-Encoding: chunked\r\n"
                . "Connection: close\r\n\r\n"
                . \dechex(\strlen($chunkA)) . "\r\n{$chunkA}\r\n"
                . \dechex(\strlen($chunkB)) . "\r\n{$chunkB}\r\n"
                . "0\r\n\r\n";
            $respMultiChunk413 = self::rawHttp1Exchange($srv['host'], $srv['port'], $reqMultiChunk413);
            self::assertStringStartsWith('HTTP/1.1 413 Payload Too Large', $respMultiChunk413);

            // 5. Oversized HTTP/1.1 header block (> 64 KiB) -> 431
            $hugeHeader = "GET / HTTP/1.1\r\nHost: localhost\r\nX-Pad: " . \str_repeat('A', 70_000) . "\r\n\r\n";
            $resp431 = self::rawHttp1Exchange($srv['host'], $srv['port'], $hugeHeader);
            self::assertStringStartsWith('HTTP/1.1 431 ', $resp431);
        } finally {
            self::stopHardenedServer($srv);
        }
    }

    public function testHttp2SimpleUnaryPostBodySizeCap(): void
    {
        $srv = self::startHardenedServer(maxReceiveMessageBytes: 64);
        try {
            $sock = \stream_socket_client("tcp://{$srv['host']}:{$srv['port']}", $errno, $errstr, 2.0);
            self::assertIsResource($sock);
            \stream_set_timeout($sock, 2);

            $hpack = new Hpack(4096);
            $decoder = new Hpack(4096);

            \fwrite($sock, H2Constants::CLIENT_PREFACE . self::buildH2Frame(H2Constants::FRAME_SETTINGS, 0, 0, ''));

            // Stream 1: Simple unary POST with Content-Length: 9999 -> immediate 413
            $hdr1 = $hpack->encode([
                [':method', 'POST'],
                [':path', '/'],
                [':scheme', 'http'],
                [':authority', 'localhost'],
                ['content-type', 'text/plain'],
                ['content-length', '9999'],
            ]);
            \fwrite($sock, self::buildH2Frame(
                H2Constants::FRAME_HEADERS,
                H2Constants::FLAG_END_HEADERS,
                1,
                $hdr1,
            ));

            // Stream 3: Simple unary POST without Content-Length, streaming > 64 bytes -> 413
            $hdr3 = $hpack->encode([
                [':method', 'POST'],
                [':path', '/'],
                [':scheme', 'http'],
                [':authority', 'localhost'],
                ['content-type', 'text/plain'],
            ]);
            \fwrite($sock, self::buildH2Frame(
                H2Constants::FRAME_HEADERS,
                H2Constants::FLAG_END_HEADERS,
                3,
                $hdr3,
            ));
            \fwrite($sock, self::buildH2Frame(
                H2Constants::FRAME_DATA,
                H2Constants::FLAG_END_STREAM,
                3,
                \str_repeat('x', 100),
            ));

            $statuses = [];
            while (\count($statuses) < 2) {
                $frame = self::readH2Frame($sock);
                self::assertNotNull($frame, 'Expected HTTP/2 HEADERS responses');
                if ($frame['type'] === H2Constants::FRAME_HEADERS) {
                    $decoded = $decoder->decode($frame['payload']);
                    foreach ($decoded as [$k, $v]) {
                        if ($k === ':status') {
                            $statuses[$frame['streamId']] = $v;
                        }
                    }
                }
            }

            self::assertSame('413', $statuses[1] ?? null);
            self::assertSame('413', $statuses[3] ?? null);
            \fclose($sock);
        } finally {
            self::stopHardenedServer($srv);
        }
    }

    public function testHttp2MaxConcurrentStreamsAndRapidReset(): void
    {
        $srv = self::startHardenedServer(maxConcurrentStreams: 2, maxRapidResets: 5);
        try {
            // --- Part A: MAX_CONCURRENT_STREAMS = 2 ---
            $sock = \stream_socket_client("tcp://{$srv['host']}:{$srv['port']}", $errno, $errstr, 2.0);
            self::assertIsResource($sock);
            \stream_set_timeout($sock, 2);

            $hpack = new Hpack(4096);
            \fwrite($sock, H2Constants::CLIENT_PREFACE . self::buildH2Frame(H2Constants::FRAME_SETTINGS, 0, 0, ''));

            // Open 2 streams (IDs 1 and 3) without END_STREAM so they stay open
            foreach ([1, 3, 5] as $sid) {
                $hdr = $hpack->encode([
                    [':method', 'POST'],
                    [':path', '/Slow:702'],
                    [':scheme', 'http'],
                    [':authority', 'localhost'],
                    ['content-type', 'application/skir'],
                ]);
                \fwrite($sock, self::buildH2Frame(H2Constants::FRAME_HEADERS, H2Constants::FLAG_END_HEADERS, $sid, $hdr));
            }

            // Expect RST_STREAM(streamId=5, REFUSED_STREAM = 0x07)
            $refusedCode = null;
            for ($i = 0; $i < 10; $i++) {
                $frame = self::readH2Frame($sock);
                self::assertNotNull($frame, 'Expected RST_STREAM(REFUSED_STREAM)');
                if ($frame['type'] === H2Constants::FRAME_RST_STREAM && $frame['streamId'] === 5) {
                    /** @var array{1: int} $u */
                    $u = \unpack('N', $frame['payload']);
                    $refusedCode = $u[1];
                    break;
                }
            }
            self::assertSame(H2Constants::REFUSED_STREAM, $refusedCode);
            \fclose($sock);

            // --- Part B: Rapid Reset (RST_STREAM flood > 5 -> GOAWAY(ENHANCE_YOUR_CALM) + close) ---
            $sock2 = \stream_socket_client("tcp://{$srv['host']}:{$srv['port']}", $errno, $errstr, 2.0);
            self::assertIsResource($sock2);
            \stream_set_timeout($sock2, 2);

            $hpack2 = new Hpack(4096);
            \fwrite($sock2, H2Constants::CLIENT_PREFACE . self::buildH2Frame(H2Constants::FRAME_SETTINGS, 0, 0, ''));

            // Open and immediately reset 6 streams (threshold = 5, 6th triggers GOAWAY)
            for ($i = 0; $i < 6; $i++) {
                $sid = 1 + ($i * 2);
                $hdr = $hpack2->encode([
                    [':method', 'POST'],
                    [':path', '/Slow:702'],
                    [':scheme', 'http'],
                    [':authority', 'localhost'],
                    ['content-type', 'application/skir'],
                ]);
                \fwrite($sock2, self::buildH2Frame(H2Constants::FRAME_HEADERS, H2Constants::FLAG_END_HEADERS, $sid, $hdr));
                \fwrite($sock2, self::buildH2Frame(H2Constants::FRAME_RST_STREAM, 0, $sid, \pack('N', H2Constants::CANCEL)));
            }

            $goawayCode = null;
            for ($i = 0; $i < 20; $i++) {
                $frame = self::readH2Frame($sock2);
                if ($frame === null) {
                    break;
                }
                if ($frame['type'] === H2Constants::FRAME_GOAWAY) {
                    /** @var array{lastId: int, err: int} $u */
                    $u = \unpack('NlastId/Nerr', \substr($frame['payload'], 0, 8));
                    $goawayCode = $u['err'];
                    break;
                }
            }
            self::assertSame(H2Constants::ENHANCE_YOUR_CALM, $goawayCode);
            // Connection should be closed right after GOAWAY
            $next = self::readH2Frame($sock2);
            self::assertNull($next);
            \fclose($sock2);
        } finally {
            self::stopHardenedServer($srv);
        }
    }

    public function testSlowlorisHeaderReadTimeoutAndH2IdleTimeout(): void
    {
        $srv = self::startHardenedServer(headerReadTimeoutMs: 150, idleTimeoutMs: 150);
        try {
            // 1. Slowloris HTTP/1.1 partial header -> server closes cleanly within timeout
            $sock1 = \stream_socket_client("tcp://{$srv['host']}:{$srv['port']}", $errno, $errstr, 2.0);
            self::assertIsResource($sock1);
            \stream_set_timeout($sock1, 1);
            \fwrite($sock1, "POST / HTTP/1.1\r\nHost: localhost\r\n");

            $t0 = \microtime(true);
            $data = @\fread($sock1, 1024);
            $elapsed = \microtime(true) - $t0;
            self::assertTrue($data === '' || $data === false, 'Expected EOF on slowloris peer');
            self::assertTrue(\feof($sock1), 'Expected server to close slowloris connection');
            self::assertLessThan(0.9, $elapsed);
            \fclose($sock1);

            // 2. HTTP/2 idle connection (0 active streams) -> GOAWAY(NO_ERROR) + clean close
            $sock2 = \stream_socket_client("tcp://{$srv['host']}:{$srv['port']}", $errno, $errstr, 2.0);
            self::assertIsResource($sock2);
            \stream_set_timeout($sock2, 1);
            \fwrite($sock2, H2Constants::CLIENT_PREFACE . self::buildH2Frame(H2Constants::FRAME_SETTINGS, 0, 0, ''));

            $goawayCode = null;
            for ($i = 0; $i < 10; $i++) {
                $frame = self::readH2Frame($sock2);
                if ($frame === null) {
                    break;
                }
                if ($frame['type'] === H2Constants::FRAME_GOAWAY) {
                    /** @var array{lastId: int, err: int} $u */
                    $u = \unpack('NlastId/Nerr', \substr($frame['payload'], 0, 8));
                    $goawayCode = $u['err'];
                    break;
                }
            }
            self::assertSame(H2Constants::NO_ERROR, $goawayCode);
            \fclose($sock2);
        } finally {
            self::stopHardenedServer($srv);
        }
    }
}
