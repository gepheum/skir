<?php

declare(strict_types=1);

namespace SkirClient\Tests;

use PHPUnit\Framework\TestCase;
use SkirClient\ByteString;
use SkirClient\Internal\EnumSerializer;
use SkirClient\Internal\SerializerImpl;
use SkirClient\Internal\StructSerializer;
use SkirClient\Internal\UnrecognizedData;
use SkirClient\Method;
use SkirClient\Serializers;
use SkirClient\Service;
use SkirClient\ServiceClient;
use SkirClient\ServiceError;
use SkirClient\Timestamp;
use SkirClient\TypeDescriptor;

final class SkirClientTest extends TestCase
{
    public function testBoolSerializer(): void
    {
        $ser = Serializers::bool();
        self::assertFalse(SerializerImpl::of($ser)->defaultValue());
        self::assertTrue(SerializerImpl::isDefault($ser, false));
        self::assertFalse(SerializerImpl::isDefault($ser, true));
        self::assertSame('1', $ser->toJsonCode(true));
        self::assertSame('0', $ser->toJsonCode(false));
        self::assertSame('true', $ser->toJsonCode(true, readable: true));
        self::assertSame('false', $ser->toJsonCode(false, readable: true));
        self::assertTrue($ser->fromJsonCode('1'));
        self::assertTrue($ser->fromJsonCode('2.5'));
        self::assertTrue($ser->fromJsonCode('true'));
        self::assertFalse($ser->fromJsonCode('0'));
        self::assertFalse($ser->fromJsonCode('0.0'));
        self::assertFalse($ser->fromJsonCode('false'));
        self::assertFalse($ser->fromJsonCode('"0"'));
        self::assertTrue($ser->fromBytes($ser->toBytes(true)));
        self::assertFalse($ser->fromBytes($ser->toBytes(false)));
    }

    public function testInt32Serializer(): void
    {
        $ser = Serializers::int32();
        foreach ([0, 1, 231, 232, 65535, 65536, 2147483647, -1, -255, -256, -257, -65536, -65537, -2147483648] as $v) {
            self::assertSame((string) $v, $ser->toJsonCode($v));
            self::assertSame($v, $ser->fromJsonCode($ser->toJsonCode($v)));
            self::assertSame($v, $ser->fromBytes($ser->toBytes($v)));
        }
    }

    public function testInt64Serializer(): void
    {
        $ser = Serializers::int64();
        self::assertSame('9007199254740991', $ser->toJsonCode(9007199254740991));
        self::assertSame('"9007199254740992"', $ser->toJsonCode(9007199254740992));
        self::assertSame('-9007199254740991', $ser->toJsonCode(-9007199254740991));
        self::assertSame('"-9007199254740992"', $ser->toJsonCode(-9007199254740992));
        self::assertSame('"9223372036854775807"', $ser->toJsonCode(\PHP_INT_MAX));
        self::assertSame('"-9223372036854775808"', $ser->toJsonCode(\PHP_INT_MIN));
        self::assertSame(\PHP_INT_MAX, $ser->fromJsonCode('"9223372036854775807"'));
        self::assertSame(\PHP_INT_MIN, $ser->fromJsonCode('"-9223372036854775808"'));
        self::assertSame(\PHP_INT_MAX, $ser->fromBytes($ser->toBytes(\PHP_INT_MAX)));
        self::assertSame(\PHP_INT_MIN, $ser->fromBytes($ser->toBytes(\PHP_INT_MIN)));
    }

    public function testHash64Serializer(): void
    {
        $ser = Serializers::hash64();
        self::assertSame('255', $ser->toJsonCode('255'));
        self::assertSame('"18446744073709551615"', $ser->toJsonCode('18446744073709551615'));
        self::assertSame('18446744073709551615', $ser->fromJsonCode('"18446744073709551615"'));
        self::assertSame('18446744073709551615', $ser->fromBytes($ser->toBytes('18446744073709551615')));
    }

    public function testFloatSerializers(): void
    {
        $f32 = Serializers::float32();
        $f64 = Serializers::float64();
        self::assertSame('2.5', $f32->toJsonCode(2.5));
        self::assertSame('0', $f32->toJsonCode(0.0));
        self::assertSame('"NaN"', $f64->toJsonCode(\NAN));
        self::assertSame('"Infinity"', $f64->toJsonCode(\INF));
        self::assertSame('"-Infinity"', $f64->toJsonCode(-\INF));
        self::assertTrue(\is_nan($f64->fromJsonCode('"NaN"')));
        self::assertTrue(\is_infinite($f64->fromJsonCode('"Infinity"')));
        self::assertSame(-2.5, $f64->fromBytes($f64->toBytes(-2.5)));
    }

    public function testTimestampSerializer(): void
    {
        $ser = Serializers::timestamp();
        $ts = Timestamp::fromUnixMillis(1692999034586);
        self::assertSame('2023-08-25T21:30:34.586Z', $ts->toIso8601());
        self::assertSame('1692999034586', $ser->toJsonCode($ts));
        self::assertSame(
            "{\n  \"unix_millis\": 1692999034586,\n  \"formatted\": \"2023-08-25T21:30:34.586Z\"\n}",
            $ser->toJsonCode($ts, readable: true),
        );
        self::assertEquals($ts, $ser->fromJsonCode('1692999034586'));
        self::assertEquals($ts, $ser->fromJsonCode($ser->toJsonCode($ts, readable: true)));
        self::assertEquals($ts, $ser->fromBytes($ser->toBytes($ts)));
    }

    public function testStringAndUtf8Scrubbing(): void
    {
        $ser = Serializers::string();
        self::assertSame('"Foôbar"', $ser->toJsonCode('Foôbar'));
        self::assertSame('Foôbar', $ser->fromBytes($ser->toBytes('Foôbar')));

        // Invalid UTF-8 bytes (standalone 0xFF, overlong 0xC0 0x80, truncated 0xE2 0x82,
        // and UTF-8 surrogate 0xED 0xA0 0x80) in binary encoding must be replaced by U+FFFD
        $invalid = "a\xFFb\xC0\x80c\xE2\x82d\xED\xA0\x80e";
        $encoded = $ser->toBytes($invalid);
        $decoded = $ser->fromBytes($encoded);
        self::assertSame("a\u{FFFD}b\u{FFFD}\u{FFFD}c\u{FFFD}\u{FFFD}d\u{FFFD}\u{FFFD}\u{FFFD}e", $decoded);
        self::assertSame(1, \preg_match('//u', $decoded));

        // Invalid UTF-8 bytes in raw binary input must also be scrubbed on decode
        self::assertSame("\u{FFFD}z", $ser->fromBytes(ByteString::fromHex('736b6972f302ff7a')));
        self::assertSame("\"\u{FFFD}z\"", $ser->toJsonCode("\xFFz"));

        // Large invalid string does not hit PCRE backtrack limit
        $largeInvalid = \str_repeat("hello 🐘\n", 10_000) . "\xFF" . \str_repeat("world\n", 10_000);
        $largeDecoded = $ser->fromBytes($ser->toBytes($largeInvalid));
        self::assertSame(1, \preg_match('//u', $largeDecoded));
    }

    public function testBytesSerializer(): void
    {
        $ser = Serializers::bytes();
        $b = ByteString::fromHex('f50469b735');
        self::assertSame('"9QRptzU="', $ser->toJsonCode($b));
        self::assertSame('"hex:f50469b735"', $ser->toJsonCode($b, readable: true));
        self::assertEquals($b, $ser->fromJsonCode('"9QRptzU="'));
        self::assertEquals($b, $ser->fromJsonCode('"hex:f50469b735"'));
        self::assertEquals($b, $ser->fromBytes($ser->toBytes($b)));
    }

    public function testCompositeSerializers(): void
    {
        $opt = Serializers::optional(Serializers::bool());
        self::assertSame('null', $opt->toJsonCode(null));
        self::assertSame('1', $opt->toJsonCode(true));
        self::assertNull($opt->fromJsonCode('null'));
        self::assertTrue($opt->fromJsonCode('1'));
        self::assertNull($opt->fromBytes($opt->toBytes(null)));
        self::assertTrue($opt->fromBytes($opt->toBytes(true)));

        $arr = Serializers::array(Serializers::int32());
        self::assertSame('[1,2,3]', $arr->toJsonCode([1, 2, 3]));
        self::assertSame([1, 2, 3], $arr->fromJsonCode('[1,2,3]'));
        self::assertSame([1, 2, 3], $arr->fromBytes($arr->toBytes([1, 2, 3])));
    }

    public function testTypeDescriptorReflection(): void
    {
        $td = Serializers::array(Serializers::optional(Serializers::int32()))->typeDescriptor();
        $code = $td->asJsonCode();
        $parsed = TypeDescriptor::fromJsonCode($code);
        self::assertSame($code, $parsed->asJsonCode());
    }

    public function testService(): void
    {
        $method = new Method(
            'Double',
            100,
            Serializers::int32(),
            Serializers::int32(),
            'Doubles an int',
        );
        /** @var Service<string> $svc */
        $svc = new Service();
        $svc->addMethod($method, static function (int $req, string $meta): int {
            if ($req < 0) {
                throw new ServiceError(400, 'negative input');
            }
            return $req * 2;
        });

        $r1 = $svc->handleRequest('Double:100::21', 'ctx');
        self::assertSame(200, $r1->statusCode);
        self::assertSame('42', $r1->data);

        $r2 = $svc->handleRequest('{"method":"Double","request":21}', 'ctx');
        self::assertSame(200, $r2->statusCode);
        self::assertSame('42', $r2->data);

        $r3 = $svc->handleRequest('Double:100::-5', 'ctx');
        self::assertSame(400, $r3->statusCode);
        self::assertSame('negative input', $r3->data);

        $rList = $svc->handleRequest('list', 'ctx');
        self::assertSame(200, $rList->statusCode);
        self::assertStringContainsString('"Double"', $rList->data);

        $rStudio = $svc->handleRequest('studio', 'ctx');
        self::assertSame(200, $rStudio->statusCode);
        self::assertStringContainsString('skir-studio-app', $rStudio->data);

        $this->expectException(\InvalidArgumentException::class);
        new ServiceClient('http://localhost:8787/api?foo=1');
    }

    public function testStructAndEnumSerializers(): void
    {
        $defaultObj = (object) ['x' => 0, 'y' => '', 'u' => UnrecognizedData::none()];
        /** @var StructSerializer<\stdClass> $structImpl */
        $structImpl = new StructSerializer(
            recordId: 'test.skir:Point',
            doc: 'A point',
            defaultFn: static fn(): \stdClass => $defaultObj,
            getUnrecognizedFn: static fn(\stdClass $v): UnrecognizedData => $v->u,
            constructFn: /** @param array<int, mixed> $s */ static function (array $s, UnrecognizedData $u): \stdClass {
                /** @var array{0: int, 2: string} $s */
                return (object) ['x' => $s[0], 'y' => $s[2], 'u' => $u];
            },
            removedNumbers: [1],
        );
        $structSer = $structImpl->toSerializer();
        $structImpl->addField('y', 2, Serializers::string(), '', static fn(\stdClass $v): string => $v->y);
        $structImpl->addField('x', 0, Serializers::int32(), '', static fn(\stdClass $v): int => $v->x);
        $structImpl->finalize();

        $val = (object) ['x' => 7, 'y' => 'hi', 'u' => UnrecognizedData::none()];
        self::assertSame('[7,0,"hi"]', $structSer->toJsonCode($val));
        self::assertSame("{\n  \"x\": 7,\n  \"y\": \"hi\"\n}", $structSer->toJsonCode($val, readable: true));
        $decoded = $structSer->fromBytes($structSer->toBytes($val));
        self::assertSame(7, $decoded->x);
        self::assertSame('hi', $decoded->y);

        $unknownEnum = (object) ['kind' => 'unknown', 'value' => null, 'u' => UnrecognizedData::none()];
        $okEnum = (object) ['kind' => 'ok', 'value' => null, 'u' => UnrecognizedData::none()];
        /** @var EnumSerializer<\stdClass> $enumImpl */
        $enumImpl = new EnumSerializer(
            recordId: 'test.skir:Status',
            doc: '',
            unknownInstance: $unknownEnum,
            getKindValueFn: static fn(\stdClass $v): string => $v->kind,
            getValueFn: static fn(\stdClass $v): mixed => $v->value,
            getUnrecognizedFn: static fn(\stdClass $v): UnrecognizedData => $v->u,
            wrapUnrecognizedFn: static fn(UnrecognizedData $u): \stdClass => (object) ['kind' => 'unknown', 'value' => null, 'u' => $u],
        );
        $enumSer = $enumImpl->toSerializer();
        $enumImpl->addConstantVariant(1, 'ok', '', $okEnum);
        $enumImpl->addWrapperVariant(
            2,
            'err',
            Serializers::string(),
            '',
            static fn(string $msg): \stdClass => (object) ['kind' => 'err', 'value' => $msg, 'u' => UnrecognizedData::none()],
        );

        self::assertSame('1', $enumSer->toJsonCode($okEnum));
        self::assertSame('"ok"', $enumSer->toJsonCode($okEnum, readable: true));
        $errVal = (object) ['kind' => 'err', 'value' => 'boom', 'u' => UnrecognizedData::none()];
        self::assertSame('[2,"boom"]', $enumSer->toJsonCode($errVal));
        $decodedErr = $enumSer->fromBytes($enumSer->toBytes($errVal));
        self::assertSame('err', $decodedErr->kind);
        self::assertSame('boom', $decodedErr->value);
    }

    public function testServiceExposeSchema(): void
    {
        $echo = new Method('Echo', 101, Serializers::string(), Serializers::string());

        // Default (exposeSchema: true)
        /** @var Service<null> $defaultSvc */
        $defaultSvc = new Service();
        $defaultSvc->addMethod($echo, static fn(string $req): string => "echo:{$req}");
        foreach (['list', 'studio', ''] as $query) {
            $resp = $defaultSvc->handleRequest($query, null);
            self::assertSame(200, $resp->statusCode);
        }

        // exposeSchema: false
        /** @var Service<null> $hiddenSvc */
        $hiddenSvc = new Service(exposeSchema: false);
        $hiddenSvc->addMethod($echo, static fn(string $req): string => "echo:{$req}");
        foreach (['list', 'studio', ''] as $query) {
            $resp = $hiddenSvc->handleRequest($query, null);
            self::assertSame(404, $resp->statusCode);
            self::assertSame('text/plain; charset=utf-8', $resp->contentType);
            self::assertSame('not found', $resp->data);
        }

        // Normal RPC still succeeds
        $rpcResp = $hiddenSvc->handleRequest('Echo:101::"hi"', null);
        self::assertSame(200, $rpcResp->statusCode);
        self::assertSame('"echo:hi"', $rpcResp->data);
    }
}
