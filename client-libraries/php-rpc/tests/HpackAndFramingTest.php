<?php

declare(strict_types=1);

namespace SkirRpc\Tests;

use PHPUnit\Framework\TestCase;
use SkirClient\Headers;
use SkirClient\PackedErrorDetail;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\DeflateCodec;
use SkirRpc\GzipCodec;
use SkirRpc\Internal\EndStreamEnvelope;
use SkirRpc\Internal\FrameDecoder;
use SkirRpc\Internal\Framing;
use SkirRpc\Internal\Hpack;
use SkirRpc\Internal\HpackException;
use SkirRpc\Internal\HpackHuffman;
use SkirRpc\Internal\Timeout;

final class HpackAndFramingTest extends TestCase
{
    public function testHuffmanEncodeDecodeAllBytesAndPaddingValidation(): void
    {
        self::assertSame('', HpackHuffman::encode(''));
        self::assertSame('', HpackHuffman::decode(''));

        // RFC 7541 Appendix C.4.1 vector: "www.example.com" -> f1e3 c2e5 f23a 6ba0 ab90 f4ff
        $huffExample = HpackHuffman::encode('www.example.com');
        self::assertSame('f1e3c2e5f23a6ba0ab90f4ff', \bin2hex($huffExample));
        self::assertSame('www.example.com', HpackHuffman::decode($huffExample));

        // Round-trip all 256 byte values (0x00..0xFF)
        $allBytes = '';
        for ($i = 0; $i < 256; $i++) {
            $allBytes .= \chr($i);
        }
        $encodedAll = HpackHuffman::encode($allBytes);
        self::assertSame($allBytes, HpackHuffman::decode($encodedAll));

        // Over-long EOS padding (8 bits of 1s = 0xFF) must throw HpackException
        try {
            HpackHuffman::decode("\xff");
            self::fail('Expected HpackException for >7 bits EOS padding');
        } catch (HpackException) {
            self::addToAssertionCount(1);
        }

        // Explicit 30-bit EOS symbol (0x3fffffff + 2 bits 11 = 0xffffffff) must throw HpackException
        try {
            HpackHuffman::decode("\xff\xff\xff\xff");
            self::fail('Expected HpackException for explicit EOS symbol');
        } catch (HpackException) {
            self::addToAssertionCount(1);
        }

        // Non-1 trailing padding bit ('0' = 00000 in 5 bits, followed by 000 instead of 111 = 0x00)
        try {
            HpackHuffman::decode("\x00");
            self::fail('Expected HpackException for non-1 padding');
        } catch (HpackException) {
            self::addToAssertionCount(1);
        }
    }

    public function testHpackRfc7541VectorsDynamicTableAndSizeUpdates(): void
    {
        // Decode RFC 7541 Appendix C.4.1..C.4.3 (Requests with Huffman)
        $decoder = new Hpack(4096);

        $block1 = \hex2bin('828684418cf1e3c2e5f23a6ba0ab90f4ff');
        \assert(\is_string($block1));
        self::assertSame([
            [':method', 'GET'],
            [':scheme', 'http'],
            [':path', '/'],
            [':authority', 'www.example.com'],
        ], $decoder->decode($block1));

        $block2 = \hex2bin('828684be5886a8eb10649cbf');
        \assert(\is_string($block2));
        self::assertSame([
            [':method', 'GET'],
            [':scheme', 'http'],
            [':path', '/'],
            [':authority', 'www.example.com'],
            ['cache-control', 'no-cache'],
        ], $decoder->decode($block2));

        // Encoder <-> Decoder stateful session with dynamic table eviction and size update
        $enc = new Hpack(256);
        $dec = new Hpack(256);

        for ($round = 0; $round < 20; $round++) {
            $hdrs = [
                [':method', 'POST'],
                [':scheme', 'https'],
                [':authority', 'rpc.skir.build:8443'],
                [':path', "/myapi/Method{$round}:{$round}"],
                ['content-type', 'application/skir'],
                ['authorization', "Bearer secret-token-{$round}"],
                ['x-custom-key', \str_repeat("val-{$round}-", 8)],
            ];
            $wire = $enc->encode($hdrs, useHuffman: ($round % 2) === 0);
            self::assertSame($hdrs, $dec->decode($wire));
            self::assertLessThanOrEqual(256, $enc->dynamicTableSize());
            self::assertLessThanOrEqual(256, $dec->dynamicTableSize());
        }

        // Dynamic table shrink via SETTINGS_HEADER_TABLE_SIZE
        $enc->setProtocolMaxTableSize(64, isEncoder: true);
        $dec->setProtocolMaxTableSize(64, isEncoder: false);
        $afterShrink = [
            [':status', '200'],
            ['x-small', 'ok'],
        ];
        self::assertSame($afterShrink, $dec->decode($enc->encode($afterShrink)));
        self::assertLessThanOrEqual(64, $dec->maxTableSize());
    }

    public function testFramingByteByByteSplitsErrorDetailsAndDataLoss(): void
    {
        $gzip = new GzipCodec();
        $msg1 = '{"hello":"world"}';
        $msg2 = \str_repeat('{"big":"payload-for-gzip"}', 30);

        $details = [
            new PackedErrorDetail('primitive:string', '"quota_detail"'),
            new PackedErrorDetail('record:err.skir:Info', '[42,"limit"]'),
        ];
        $trailers = Headers::from(['x-trl' => ['v1', 'v2']]);
        $endEnv = new EndStreamEnvelope(
            errorCode: RpcErrorCode::ResourceExhausted,
            message: 'Quota exceeded 🚀',
            details: $details,
            trailers: $trailers,
        );

        $streamBytes = Framing::encodeEnvelopeFrame($msg1, $gzip, minCompressionBytes: 256)
            . Framing::encodeEnvelopeFrame($msg2, $gzip, minCompressionBytes: 64)
            . Framing::encodeEndStreamFrame($endEnv, $gzip, minCompressionBytes: 64);

        // Feed 1 byte at a time to verify arbitrary TCP chunk boundary handling
        $decoder = new FrameDecoder(maxReceiveMessageBytes: 65_536, codec: $gzip);
        $decoded = [];
        $len = \strlen($streamBytes);
        for ($i = 0; $i < $len; $i++) {
            foreach ($decoder->push($streamBytes[$i]) as $f) {
                $decoded[] = $f;
            }
        }
        $decoder->finish();

        self::assertCount(3, $decoded);
        self::assertFalse($decoded[0]->isEndStream);
        self::assertSame($msg1, $decoded[0]->payload);
        self::assertFalse($decoded[1]->isEndStream);
        self::assertSame($msg2, $decoded[1]->payload);
        self::assertTrue($decoded[2]->isEndStream);
        self::assertNotNull($decoded[2]->envelope);
        self::assertSame(RpcErrorCode::ResourceExhausted, $decoded[2]->envelope->errorCode);
        self::assertSame('Quota exceeded 🚀', $decoded[2]->envelope->message);
        self::assertSame(['v1', 'v2'], $decoded[2]->envelope->trailers->getAll('x-trl'));
        self::assertCount(2, $decoded[2]->envelope->details);
        self::assertSame('record:err.skir:Info', $decoded[2]->envelope->details[1]->typeId);
        self::assertSame('[42,"limit"]', $decoded[2]->envelope->details[1]->payload);

        // Truncated EOF bytes must raise DataLoss
        $truncDecoder = new FrameDecoder();
        $truncDecoder->push("\x00\x00\x00\x00\x05abc");
        try {
            $truncDecoder->finish();
            self::fail('Expected DataLoss on truncated frame');
        } catch (RpcError $e) {
            self::assertSame(RpcErrorCode::DataLoss, $e->errorCode);
        }
    }

    public function testZipBombDecompressionProtection(): void
    {
        $bombRaw = \str_repeat("\x00", 2 * 1024 * 1024); // 2 MiB of zeros compresses to ~2 KB!
        foreach ([new GzipCodec(), new DeflateCodec()] as $codec) {
            $compressed = $codec->compress($bombRaw);
            self::assertLessThan(16_384, \strlen($compressed));

            try {
                $codec->decompress($compressed, maxOutputBytes: 65_536);
                self::fail("Expected ResourceExhausted zip-bomb rejection for {$codec->name()}");
            } catch (RpcError $e) {
                self::assertSame(RpcErrorCode::ResourceExhausted, $e->errorCode);
            }
        }
    }

    public function testTimeoutFormattingAndParsing(): void
    {
        self::assertSame(7_200_000, Timeout::parseTimeoutHeaderMs('2H'));
        self::assertSame(180_000, Timeout::parseTimeoutHeaderMs('3M'));
        self::assertSame(5_000, Timeout::parseTimeoutHeaderMs('5S'));
        self::assertSame(250, Timeout::parseTimeoutHeaderMs('250m'));
        self::assertSame(2, Timeout::parseTimeoutHeaderMs('1500u'));
        self::assertSame(1, Timeout::parseTimeoutHeaderMs('500n'));
        self::assertNull(Timeout::parseTimeoutHeaderMs('invalid'));
        self::assertSame('1500m', Timeout::formatTimeoutHeaderMs(1500));
        self::assertSame('200000S', Timeout::formatTimeoutHeaderMs(200_000_000));
    }

    public function testFramingSerializeMessageUsesSkirBinaryAndDeserializesJsonFallback(): void
    {
        $strSer = \SkirClient\Serializers::string();
        $bin = Framing::serializeMessage($strSer, 'hello-binary');
        self::assertStringStartsWith('skir', $bin);
        self::assertSame('hello-binary', Framing::deserializeMessage($strSer, $bin, false));
        // Incoming UTF-8 JSON payload is still decoded transparently
        self::assertSame('hello-json', Framing::deserializeMessage($strSer, '"hello-json"', false));
    }
}
