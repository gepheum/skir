<?php

declare(strict_types=1);

namespace SkirClient\Tests;

use PHPUnit\Framework\TestCase;
use SkirClient\ByteString;
use SkirClient\Internal\DepthUtils;
use SkirClient\Serializers;

final class DepthUtilsTest extends TestCase
{
    public function testJsonDepthCountsContainersRatherThanScalarValues(): void
    {
        foreach (['0', 'true', 'null', '"text"'] as $json) {
            DepthUtils::expectJsonDepthWithinLimit($json, 0);
        }
        foreach (['[]', '{}', '[0]', '{"key":0}', '[0,1,2]'] as $json) {
            DepthUtils::expectJsonDepthWithinLimit($json, 1);
            $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectJsonDepthWithinLimit($json, 0));
        }
        foreach (['[[0]]', '{"key":[]}', '[{},[]]'] as $json) {
            DepthUtils::expectJsonDepthWithinLimit($json, 2);
            $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectJsonDepthWithinLimit($json, 1));
        }
        self::addToAssertionCount(1);
    }

    public function testJsonStringsIgnoreDelimitersAndHandleEscapes(): void
    {
        $strSer = Serializers::string();
        $arrSer = Serializers::array($strSer);
        $value = '[{]}"\\"\\\\';
        DepthUtils::expectJsonDepthWithinLimit($strSer->toJsonCode($value), 0);
        DepthUtils::expectJsonDepthWithinLimit($arrSer->toJsonCode([$value]), 1);
        DepthUtils::expectJsonDepthWithinLimit('{"[\\"{" :0}', 1);
        $this->assertThrowsInvalidArgument(
            static fn() => DepthUtils::expectJsonDepthWithinLimit('[' . $strSer->toJsonCode($value) . ',[]]', 1)
        );
    }

    public function testJsonUnmatchedAndUnterminatedFail(): void
    {
        foreach ([']', '}', '[', '"unterminated'] as $json) {
            $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectJsonDepthWithinLimit($json, 10));
        }
    }

    public function testBinaryBufferStartsAtValueAndRemainsUnchanged(): void
    {
        $buffer = "\xF7\x00";
        $original = $buffer;
        DepthUtils::expectBinaryDepthWithinLimit($buffer, 1);
        $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectBinaryDepthWithinLimit($buffer, 0));
        self::assertSame($original, $buffer);
    }

    public function testBinaryDepthCountsArraysIncludingEmptyArrays(): void
    {
        $i32Ser = Serializers::int32();
        $arrSer = Serializers::array($i32Ser);
        $nestedSer = Serializers::array($arrSer);

        $scalar = \substr($i32Ser->toBytes(42)->toBytes(), 4);
        DepthUtils::expectBinaryDepthWithinLimit($scalar, 0);

        foreach ([[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3]] as $values) {
            $payload = \substr($arrSer->toBytes($values)->toBytes(), 4);
            DepthUtils::expectBinaryDepthWithinLimit($payload, 1);
            $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectBinaryDepthWithinLimit($payload, 0));
        }

        foreach ([[[]], [[0]]] as $values) {
            $payload = \substr($nestedSer->toBytes($values)->toBytes(), 4);
            DepthUtils::expectBinaryDepthWithinLimit($payload, 2);
            $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectBinaryDepthWithinLimit($payload, 1));
        }
    }

    public function testBinarySkipsScalarPayloadsRatherThanInterpretingAsNesting(): void
    {
        $payloads = [
            Serializers::int32()->toBytes(-1),
            Serializers::int32()->toBytes(-1000),
            Serializers::int32()->toBytes(-2_147_483_648),
            Serializers::int32()->toBytes(1000),
            Serializers::int32()->toBytes(2_147_483_647),
            Serializers::int64()->toBytes(\PHP_INT_MIN),
            Serializers::hash64()->toBytes('18446744073709551615'),
            Serializers::float32()->toBytes(1.5),
            Serializers::float64()->toBytes(1.5),
            Serializers::string()->toBytes('[[[{'),
            Serializers::bytes()->toBytes(ByteString::fromBytes("\xF7\xFA")),
        ];
        foreach ($payloads as $payload) {
            DepthUtils::expectBinaryDepthWithinLimit(\substr($payload->toBytes(), 4), 0);
        }
        self::addToAssertionCount(1);
    }

    public function testBinaryEnumWrappersAddNestingLevels(): void
    {
        for ($wire = 251; $wire <= 254; $wire++) {
            $buffer = \chr($wire) . "\xF7\x00";
            DepthUtils::expectBinaryDepthWithinLimit($buffer, 2);
            $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectBinaryDepthWithinLimit($buffer, 1));
        }
    }

    public function testDepthChecksAreIterativeForDeeplyNestedInputs(): void
    {
        $depth = 10_000;
        $json = \str_repeat('[', $depth) . '0' . \str_repeat(']', $depth);
        DepthUtils::expectJsonDepthWithinLimit($json, $depth);
        $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectJsonDepthWithinLimit($json, $depth - 1));

        $binary = \str_repeat("\xF7", $depth) . "\x00";
        DepthUtils::expectBinaryDepthWithinLimit($binary, $depth);
        $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectBinaryDepthWithinLimit($binary, $depth - 1));
    }

    public function testNegativeDepthLimitsAreRejectedByDirectUtils(): void
    {
        $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectJsonDepthWithinLimit('0', -1));
        $this->assertThrowsInvalidArgument(static fn() => DepthUtils::expectBinaryDepthWithinLimit("\x00", -1));
    }

    public function testSerializerEnforcesDepthLimitsInJsonAndBinaryFormats(): void
    {
        $serializer = Serializers::array(Serializers::array(Serializers::int32()));
        $value = [[42]];
        $json = $serializer->toJsonCode($value);
        $binary = $serializer->toBytes($value);

        foreach ([false, true] as $keep) {
            self::assertSame($value, $serializer->fromJsonCode($json, $keep, 2));
            $this->assertThrowsInvalidArgument(static fn() => $serializer->fromJsonCode($json, $keep, 1));
            foreach ([$binary, $binary->toBytes(), $json, ByteString::fromBytes($json)] as $bytes) {
                self::assertSame($value, $serializer->fromBytes($bytes, $keep, 2));
                $this->assertThrowsInvalidArgument(static fn() => $serializer->fromBytes($bytes, $keep, 1));
            }
        }
        self::assertSame($value, $serializer->fromJsonCode($json, maxNestingDepth: 2));
        self::assertSame($value, $serializer->fromBytes($binary, maxNestingDepth: 2));
    }

    public function testSerializerNegativeDepthLimitsDisableChecks(): void
    {
        $serializer = Serializers::array(Serializers::int32());
        $value = [42];
        $json = $serializer->toJsonCode($value);
        $binary = $serializer->toBytes($value);

        foreach ([-1, -2] as $maxNestingDepth) {
            self::assertSame($value, $serializer->fromJsonCode($json, maxNestingDepth: $maxNestingDepth));
            foreach ([$binary, $binary->toBytes(), $json, ByteString::fromBytes($json)] as $bytes) {
                self::assertSame($value, $serializer->fromBytes($bytes, maxNestingDepth: $maxNestingDepth));
            }
        }
    }

    public function testSerializerZeroDepthAllowsScalarsButRejectsContainers(): void
    {
        $i32Ser = Serializers::int32();
        self::assertSame(42, $i32Ser->fromJsonCode('42', maxNestingDepth: 0));
        foreach ([$i32Ser->toBytes(42), $i32Ser->toBytes(42)->toBytes(), '42', ByteString::fromBytes('42')] as $bytes) {
            self::assertSame(42, $i32Ser->fromBytes($bytes, maxNestingDepth: 0));
        }

        $arrSer = Serializers::array($i32Ser);
        $this->assertThrowsInvalidArgument(static fn() => $arrSer->fromJsonCode('[]', maxNestingDepth: 0));
        foreach ([$arrSer->toBytes([]), $arrSer->toBytes([])->toBytes(), '[]', ByteString::fromBytes('[]')] as $bytes) {
            $this->assertThrowsInvalidArgument(static fn() => $arrSer->fromBytes($bytes, maxNestingDepth: 0));
        }
    }

    /**
     * @param \Closure(): mixed $fn
     */
    private function assertThrowsInvalidArgument(\Closure $fn): void
    {
        try {
            $fn();
            self::fail('Expected InvalidArgumentException to be thrown');
        } catch (\InvalidArgumentException) {
            self::addToAssertionCount(1);
        }
    }
}
