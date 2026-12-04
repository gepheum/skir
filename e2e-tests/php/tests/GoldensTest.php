<?php

declare(strict_types=1);

namespace SkirE2eTests;

use PHPUnit\Framework\TestCase;
use SkirClient\ByteString;
use SkirClient\Serializer;
use SkirClient\Serializers;
use SkirClient\TypeDescriptor;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Assertion;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Assertion_Kind;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Assertion_ReserializeLargeArray;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Assertion_ReserializeLargeString;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Assertion_ReserializeValue;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\BytesExpression;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\BytesExpression_Kind;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Color;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Consts;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\EnumA;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\EnumA_Kind;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\EnumB;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\EnumB_Kind;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\KeyedArrays;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\MyEnum;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\Point;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\RecEnum;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\RecStruct;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\StringExpression;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\StringExpression_Kind;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\TypedValue;
use Skirout\External\Gepheum\SkirGoldenTests\Goldens\TypedValue_Kind;

final class GoldenAssertionException extends \RuntimeException
{
    public function __construct(string $message, ?\Throwable $previous = null)
    {
        parent::__construct($message, 0, $previous);
    }

    public function addContext(string $context): void
    {
        $this->message = $this->message !== '' ? ($this->message . "\n" . $context) : $context;
    }
}

final class EvaluatedTypedValue
{
    /**
     * @param mixed $value
     * @param Serializer<mixed> $serializer
     */
    public function __construct(
        public readonly mixed $value,
        public readonly Serializer $serializer,
    ) {}
}

final class GoldensTest extends TestCase
{
    public function testGoldens(): void
    {
        $unitTests = Consts::unitTests();
        $this->assertNotEmpty($unitTests);
        foreach ($unitTests as $unitTest) {
            try {
                $this->verifyAssertion($unitTest->assertion);
            } catch (GoldenAssertionException $e) {
                $e->addContext("While evaluating test #{$unitTest->testNumber}");
                throw $e;
            }
        }
    }

    private function verifyAssertion(Assertion $assertion): void
    {
        match ($assertion->kind) {
            Assertion_Kind::BytesEqualWrapper => $this->verifyBytesEqual($assertion),
            Assertion_Kind::BytesInWrapper => $this->verifyBytesIn($assertion),
            Assertion_Kind::StringEqualWrapper => $this->verifyStringEqual($assertion),
            Assertion_Kind::StringInWrapper => $this->verifyStringIn($assertion),
            Assertion_Kind::ReserializeValueWrapper => $this->reserializeValueAndVerify($assertion->asReserializeValue()),
            Assertion_Kind::ReserializeLargeStringWrapper => $this->reserializeLargeStringAndVerify($assertion->asReserializeLargeString()),
            Assertion_Kind::ReserializeLargeArrayWrapper => $this->reserializeLargeArrayAndVerify($assertion->asReserializeLargeArray()),
            Assertion_Kind::EnumAFromJsonIsConstantWrapper => $this->verifyEnumAFromJsonIsConstant($assertion),
            Assertion_Kind::EnumAFromBytesIsConstantWrapper => $this->verifyEnumAFromBytesIsConstant($assertion),
            Assertion_Kind::EnumBFromJsonIsWrapperBWrapper => $this->verifyEnumBFromJsonIsWrapperB($assertion),
            Assertion_Kind::EnumBFromBytesIsWrapperBWrapper => $this->verifyEnumBFromBytesIsWrapperB($assertion),
            Assertion_Kind::Unknown => throw new GoldenAssertionException('Unexpected unknown assertion kind'),
        };
    }

    private function verifyBytesEqual(Assertion $assertion): void
    {
        $v = $assertion->asBytesEqual();
        $actual = $this->evaluateBytes($v->actual)->toBase16();
        $expected = $this->evaluateBytes($v->expected)->toBase16();
        if ($actual !== $expected) {
            throw new GoldenAssertionException("Actual: hex:{$actual}, Expected: hex:{$expected}");
        }
    }

    private function verifyBytesIn(Assertion $assertion): void
    {
        $v = $assertion->asBytesIn();
        $actualHex = $this->evaluateBytes($v->actual)->toBase16();
        $found = false;
        $expectedList = [];
        foreach ($v->expected as $b) {
            $hex = $b->toBase16();
            $expectedList[] = "hex:{$hex}";
            if ($hex === $actualHex) {
                $found = true;
                break;
            }
        }
        if (!$found) {
            throw new GoldenAssertionException(
                "Actual: hex:{$actualHex}, Expected: " . \implode(' or ', $expectedList)
            );
        }
    }

    private function verifyStringEqual(Assertion $assertion): void
    {
        $v = $assertion->asStringEqual();
        $actual = $this->evaluateString($v->actual);
        $expected = $this->evaluateString($v->expected);
        if ($actual !== $expected) {
            throw new GoldenAssertionException(
                'Actual: ' . \json_encode($actual) . ', Expected: ' . \json_encode($expected)
            );
        }
    }

    private function verifyStringIn(Assertion $assertion): void
    {
        $v = $assertion->asStringIn();
        $actual = $this->evaluateString($v->actual);
        if (!\in_array($actual, $v->expected, true)) {
            throw new GoldenAssertionException(
                "Actual: {$actual}, Expected: " . \implode(' or ', $v->expected)
            );
        }
    }

    private function verifyEnumAFromJsonIsConstant(Assertion $assertion): void
    {
        $v = $assertion->asEnumAFromJsonIsConstant();
        $jsonCode = $this->evaluateString($v->actual);
        $val = EnumA::serializer()->fromJsonCode($jsonCode, keepUnrecognizedValues: $v->keepUnrecognized);
        if ($val->kind !== EnumA_Kind::A) {
            throw new GoldenAssertionException(
                "Expected EnumA from JSON to be constant A, but got kind={$val->kind->value}"
            );
        }
    }

    private function verifyEnumAFromBytesIsConstant(Assertion $assertion): void
    {
        $v = $assertion->asEnumAFromBytesIsConstant();
        $bytes = $this->evaluateBytes($v->actual);
        $val = EnumA::serializer()->fromBytes($bytes->toBytes(), keepUnrecognizedValues: $v->keepUnrecognized);
        if ($val->kind !== EnumA_Kind::A) {
            throw new GoldenAssertionException(
                "Expected EnumA from bytes to be constant A, but got kind={$val->kind->value}"
            );
        }
    }

    private function verifyEnumBFromJsonIsWrapperB(Assertion $assertion): void
    {
        $v = $assertion->asEnumBFromJsonIsWrapperB();
        $jsonCode = $this->evaluateString($v->actual);
        $val = EnumB::serializer()->fromJsonCode($jsonCode, keepUnrecognizedValues: $v->keepUnrecognized);
        if ($val->kind !== EnumB_Kind::BWrapper) {
            throw new GoldenAssertionException(
                "Expected EnumB from JSON to be wrapper b, but got kind={$val->kind->value}"
            );
        }
        if ($val->asB() !== $v->expected) {
            throw new GoldenAssertionException(
                "Expected EnumB.b from JSON to wrap {$v->expected}, but got {$val->asB()}"
            );
        }
    }

    private function verifyEnumBFromBytesIsWrapperB(Assertion $assertion): void
    {
        $v = $assertion->asEnumBFromBytesIsWrapperB();
        $bytes = $this->evaluateBytes($v->actual);
        $val = EnumB::serializer()->fromBytes($bytes->toBytes(), keepUnrecognizedValues: $v->keepUnrecognized);
        if ($val->kind !== EnumB_Kind::BWrapper) {
            throw new GoldenAssertionException(
                "Expected EnumB from bytes to be wrapper b, but got kind={$val->kind->value}"
            );
        }
        if ($val->asB() !== $v->expected) {
            throw new GoldenAssertionException(
                "Expected EnumB.b from bytes to wrap {$v->expected}, but got {$val->asB()}"
            );
        }
    }

    private function reserializeValueAndVerify(Assertion_ReserializeValue $inputValue): void
    {
        $typedValues = [
            $inputValue->value,
            TypedValue::wrapRoundTripDenseJson($inputValue->value),
            TypedValue::wrapRoundTripReadableJson($inputValue->value),
            TypedValue::wrapRoundTripBytes($inputValue->value),
        ];
        foreach ($typedValues as $tvInput) {
            try {
                $this->verifyAssertion(
                    Assertion::createBytesIn(
                        actual: BytesExpression::wrapToBytes($tvInput),
                        expected: $inputValue->expectedBytes,
                    )
                );
                $this->verifyAssertion(
                    Assertion::createStringIn(
                        actual: StringExpression::wrapToDenseJson($tvInput),
                        expected: $inputValue->expectedDenseJson,
                    )
                );
                $this->verifyAssertion(
                    Assertion::createStringIn(
                        actual: StringExpression::wrapToReadableJson($tvInput),
                        expected: $inputValue->expectedReadableJson,
                    )
                );
            } catch (GoldenAssertionException $e) {
                $e->addContext("input value: {$tvInput}");
                throw $e;
            }
        }

        // Make sure the encoded value can be skipped
        foreach ($inputValue->expectedBytes as $expectedBytes) {
            $raw = $expectedBytes->toBytes();
            $payload = \substr($raw, 4);
            $buf = "skir\xF8" . $payload . "\x01";
            $point = Point::serializer()->fromBytes($buf);
            if ($point->x !== 1) {
                throw new GoldenAssertionException(
                    "Failed to skip value: got point.x={$point->x}, expected 1"
                );
            }
        }

        $typedValue = $this->evaluateTypedValue($inputValue->value);
        foreach ($inputValue->alternativeJsons as $altJson) {
            $altJsonStr = $this->evaluateString($altJson);
            try {
                $roundTripJson = $typedValue->serializer->toJsonCode(
                    $typedValue->serializer->fromJsonCode($altJsonStr, keepUnrecognizedValues: true)
                );
                $this->verifyAssertion(
                    Assertion::createStringIn(
                        actual: StringExpression::wrapLiteral($roundTripJson),
                        expected: $inputValue->expectedDenseJson,
                    )
                );
            } catch (GoldenAssertionException $e) {
                $e->addContext("while processing alternative JSON: {$altJsonStr}");
                throw $e;
            }
        }

        $allExpectedJson = \array_merge($inputValue->expectedDenseJson, $inputValue->expectedReadableJson);
        foreach ($allExpectedJson as $altJsonStr) {
            try {
                $roundTripJson = $typedValue->serializer->toJsonCode(
                    $typedValue->serializer->fromJsonCode($altJsonStr, keepUnrecognizedValues: true)
                );
                $this->verifyAssertion(
                    Assertion::createStringIn(
                        actual: StringExpression::wrapLiteral($roundTripJson),
                        expected: $inputValue->expectedDenseJson,
                    )
                );
            } catch (GoldenAssertionException $e) {
                $e->addContext("while processing expected JSON: {$altJsonStr}");
                throw $e;
            }
        }

        foreach ($inputValue->alternativeBytes as $altBytesExpr) {
            $altBytes = $this->evaluateBytes($altBytesExpr);
            try {
                $roundTripBytes = $typedValue->serializer->toBytes(
                    $typedValue->serializer->fromBytes($altBytes->toBytes(), keepUnrecognizedValues: false)
                );
                $this->verifyAssertion(
                    Assertion::createBytesIn(
                        actual: BytesExpression::wrapLiteral($roundTripBytes),
                        expected: $inputValue->expectedBytes,
                    )
                );
            } catch (GoldenAssertionException $e) {
                $e->addContext("while processing alternative bytes: {$altBytes->toBase16()}");
                throw $e;
            }
        }

        foreach ($inputValue->expectedBytes as $altBytes) {
            try {
                $roundTripBytes = $typedValue->serializer->toBytes(
                    $typedValue->serializer->fromBytes($altBytes->toBytes(), keepUnrecognizedValues: false)
                );
                $this->verifyAssertion(
                    Assertion::createBytesIn(
                        actual: BytesExpression::wrapLiteral($roundTripBytes),
                        expected: $inputValue->expectedBytes,
                    )
                );
            } catch (GoldenAssertionException $e) {
                $e->addContext("while processing expected bytes: {$altBytes->toBase16()}");
                throw $e;
            }
        }

        if ($inputValue->expectedTypeDescriptor !== null) {
            $actual = $typedValue->serializer->typeDescriptor()->asJsonCode();
            $this->verifyAssertion(
                Assertion::createStringEqual(
                    actual: StringExpression::wrapLiteral($actual),
                    expected: StringExpression::wrapLiteral($inputValue->expectedTypeDescriptor),
                )
            );
            $this->verifyAssertion(
                Assertion::createStringEqual(
                    actual: StringExpression::wrapLiteral(
                        TypeDescriptor::fromJsonCode($actual)->asJsonCode()
                    ),
                    expected: StringExpression::wrapLiteral($actual),
                )
            );
        }
    }

    private function reserializeLargeStringAndVerify(Assertion_ReserializeLargeString $inputValue): void
    {
        $str = \str_repeat('a', \max(0, $inputValue->numChars));
        $ser = Serializers::string();

        $jsonDense = $ser->toJsonCode($str);
        $roundTrip = $ser->fromJsonCode($jsonDense);
        if ($roundTrip !== $str) {
            throw new GoldenAssertionException('Large string dense JSON roundtrip mismatch');
        }

        $jsonReadable = $ser->toJsonCode($str, readable: true);
        $roundTrip = $ser->fromJsonCode($jsonReadable);
        if ($roundTrip !== $str) {
            throw new GoldenAssertionException('Large string readable JSON roundtrip mismatch');
        }

        $bytes = $ser->toBytes($str);
        $prefixHex = $inputValue->expectedBytePrefix->toBase16();
        $actualHex = $bytes->toBase16();
        if (!\str_starts_with($actualHex, $prefixHex)) {
            throw new GoldenAssertionException("Actual: hex:{$actualHex}, Expected prefix: hex:{$prefixHex}");
        }
        $roundTrip = $ser->fromBytes($bytes);
        if ($roundTrip !== $str) {
            throw new GoldenAssertionException('Large string binary roundtrip mismatch');
        }
    }

    private function reserializeLargeArrayAndVerify(Assertion_ReserializeLargeArray $inputValue): void
    {
        $arr = \array_fill(0, \max(0, $inputValue->numItems), 1);
        $ser = Serializers::array(Serializers::int32());

        $jsonDense = $ser->toJsonCode($arr);
        $roundTrip = $ser->fromJsonCode($jsonDense);
        if ($roundTrip !== $arr) {
            throw new GoldenAssertionException('Large array dense JSON roundtrip mismatch');
        }

        $jsonReadable = $ser->toJsonCode($arr, readable: true);
        $roundTrip = $ser->fromJsonCode($jsonReadable);
        if ($roundTrip !== $arr) {
            throw new GoldenAssertionException('Large array readable JSON roundtrip mismatch');
        }

        $bytes = $ser->toBytes($arr);
        $prefixHex = $inputValue->expectedBytePrefix->toBase16();
        $actualHex = $bytes->toBase16();
        if (!\str_starts_with($actualHex, $prefixHex)) {
            throw new GoldenAssertionException("Actual: hex:{$actualHex}, Expected prefix: hex:{$prefixHex}");
        }
        $roundTrip = $ser->fromBytes($bytes);
        if ($roundTrip !== $arr) {
            throw new GoldenAssertionException('Large array binary roundtrip mismatch');
        }
    }

    private function evaluateBytes(BytesExpression $expr): ByteString
    {
        return match ($expr->kind) {
            BytesExpression_Kind::LiteralWrapper => $expr->asLiteral(),
            BytesExpression_Kind::ToBytesWrapper => (function () use ($expr): ByteString {
                $lit = $this->evaluateTypedValue($expr->asToBytes());
                return $lit->serializer->toBytes($lit->value);
            })(),
            BytesExpression_Kind::Unknown => throw new GoldenAssertionException('Unexpected unknown BytesExpression'),
        };
    }

    private function evaluateString(StringExpression $expr): string
    {
        return match ($expr->kind) {
            StringExpression_Kind::LiteralWrapper => $expr->asLiteral(),
            StringExpression_Kind::ToDenseJsonWrapper => (function () use ($expr): string {
                $lit = $this->evaluateTypedValue($expr->asToDenseJson());
                return $lit->serializer->toJsonCode($lit->value);
            })(),
            StringExpression_Kind::ToReadableJsonWrapper => (function () use ($expr): string {
                $lit = $this->evaluateTypedValue($expr->asToReadableJson());
                return $lit->serializer->toJsonCode($lit->value, readable: true);
            })(),
            StringExpression_Kind::Unknown => throw new GoldenAssertionException('Unexpected unknown StringExpression'),
        };
    }

    private function evaluateTypedValue(TypedValue $literal): EvaluatedTypedValue
    {
        return match ($literal->kind) {
            TypedValue_Kind::Bool_Wrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::bool();
                return new EvaluatedTypedValue($literal->asBool(), $s);
            })(),
            TypedValue_Kind::Int32Wrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::int32();
                return new EvaluatedTypedValue($literal->asInt32(), $s);
            })(),
            TypedValue_Kind::Int64Wrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::int64();
                return new EvaluatedTypedValue($literal->asInt64(), $s);
            })(),
            TypedValue_Kind::Hash64Wrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::hash64();
                return new EvaluatedTypedValue($literal->asHash64(), $s);
            })(),
            TypedValue_Kind::Float32Wrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::float32();
                return new EvaluatedTypedValue($literal->asFloat32(), $s);
            })(),
            TypedValue_Kind::Float64Wrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::float64();
                return new EvaluatedTypedValue($literal->asFloat64(), $s);
            })(),
            TypedValue_Kind::TimestampWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::timestamp();
                return new EvaluatedTypedValue($literal->asTimestamp(), $s);
            })(),
            TypedValue_Kind::String_Wrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::string();
                return new EvaluatedTypedValue($literal->asString(), $s);
            })(),
            TypedValue_Kind::BytesWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::bytes();
                return new EvaluatedTypedValue($literal->asBytes(), $s);
            })(),
            TypedValue_Kind::BoolOptionalWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::optional(Serializers::bool());
                return new EvaluatedTypedValue($literal->asBoolOptional(), $s);
            })(),
            TypedValue_Kind::IntsWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Serializers::array(Serializers::int32());
                return new EvaluatedTypedValue($literal->asInts(), $s);
            })(),
            TypedValue_Kind::PointWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Point::serializer();
                return new EvaluatedTypedValue($literal->asPoint(), $s);
            })(),
            TypedValue_Kind::ColorWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Color::serializer();
                return new EvaluatedTypedValue($literal->asColor(), $s);
            })(),
            TypedValue_Kind::MyEnumWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = MyEnum::serializer();
                return new EvaluatedTypedValue($literal->asMyEnum(), $s);
            })(),
            TypedValue_Kind::EnumAWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumA::serializer();
                return new EvaluatedTypedValue($literal->asEnumA(), $s);
            })(),
            TypedValue_Kind::EnumBWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumB::serializer();
                return new EvaluatedTypedValue($literal->asEnumB(), $s);
            })(),
            TypedValue_Kind::KeyedArraysWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = KeyedArrays::serializer();
                return new EvaluatedTypedValue($literal->asKeyedArrays(), $s);
            })(),
            TypedValue_Kind::RecStructWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = RecStruct::serializer();
                return new EvaluatedTypedValue($literal->asRecStruct(), $s);
            })(),
            TypedValue_Kind::RecEnumWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = RecEnum::serializer();
                return new EvaluatedTypedValue($literal->asRecEnum(), $s);
            })(),
            TypedValue_Kind::RoundTripDenseJsonWrapper => (function () use ($literal): EvaluatedTypedValue {
                $other = $this->evaluateTypedValue($literal->asRoundTripDenseJson());
                $val = $other->serializer->fromJsonCode($other->serializer->toJsonCode($other->value));
                return new EvaluatedTypedValue($val, $other->serializer);
            })(),
            TypedValue_Kind::RoundTripReadableJsonWrapper => (function () use ($literal): EvaluatedTypedValue {
                $other = $this->evaluateTypedValue($literal->asRoundTripReadableJson());
                $val = $other->serializer->fromJsonCode($other->serializer->toJsonCode($other->value, readable: true));
                return new EvaluatedTypedValue($val, $other->serializer);
            })(),
            TypedValue_Kind::RoundTripBytesWrapper => (function () use ($literal): EvaluatedTypedValue {
                $other = $this->evaluateTypedValue($literal->asRoundTripBytes());
                $val = $other->serializer->fromBytes($other->serializer->toBytes($other->value));
                return new EvaluatedTypedValue($val, $other->serializer);
            })(),
            TypedValue_Kind::PointFromJsonKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Point::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asPointFromJsonKeepUnrecognized()), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::PointFromJsonDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Point::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asPointFromJsonDropUnrecognized())),
                    $s
                );
            })(),
            TypedValue_Kind::PointFromBytesKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Point::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asPointFromBytesKeepUnrecognized())->toBytes(), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::PointFromBytesDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Point::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asPointFromBytesDropUnrecognized())->toBytes()),
                    $s
                );
            })(),
            TypedValue_Kind::ColorFromJsonKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Color::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asColorFromJsonKeepUnrecognized()), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::ColorFromJsonDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Color::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asColorFromJsonDropUnrecognized())),
                    $s
                );
            })(),
            TypedValue_Kind::ColorFromBytesKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Color::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asColorFromBytesKeepUnrecognized())->toBytes(), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::ColorFromBytesDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = Color::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asColorFromBytesDropUnrecognized())->toBytes()),
                    $s
                );
            })(),
            TypedValue_Kind::MyEnumFromJsonKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = MyEnum::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asMyEnumFromJsonKeepUnrecognized()), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::MyEnumFromJsonDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = MyEnum::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asMyEnumFromJsonDropUnrecognized())),
                    $s
                );
            })(),
            TypedValue_Kind::MyEnumFromBytesKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = MyEnum::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asMyEnumFromBytesKeepUnrecognized())->toBytes(), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::MyEnumFromBytesDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = MyEnum::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asMyEnumFromBytesDropUnrecognized())->toBytes()),
                    $s
                );
            })(),
            TypedValue_Kind::EnumAFromJsonKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumA::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asEnumAFromJsonKeepUnrecognized()), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::EnumAFromJsonDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumA::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asEnumAFromJsonDropUnrecognized())),
                    $s
                );
            })(),
            TypedValue_Kind::EnumAFromBytesKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumA::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asEnumAFromBytesKeepUnrecognized())->toBytes(), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::EnumAFromBytesDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumA::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asEnumAFromBytesDropUnrecognized())->toBytes()),
                    $s
                );
            })(),
            TypedValue_Kind::EnumBFromJsonKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumB::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asEnumBFromJsonKeepUnrecognized()), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::EnumBFromJsonDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumB::serializer();
                return new EvaluatedTypedValue(
                    $s->fromJsonCode($this->evaluateString($literal->asEnumBFromJsonDropUnrecognized())),
                    $s
                );
            })(),
            TypedValue_Kind::EnumBFromBytesKeepUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumB::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asEnumBFromBytesKeepUnrecognized())->toBytes(), keepUnrecognizedValues: true),
                    $s
                );
            })(),
            TypedValue_Kind::EnumBFromBytesDropUnrecognizedWrapper => (function () use ($literal): EvaluatedTypedValue {
                /** @var Serializer<mixed> $s */
                $s = EnumB::serializer();
                return new EvaluatedTypedValue(
                    $s->fromBytes($this->evaluateBytes($literal->asEnumBFromBytesDropUnrecognized())->toBytes()),
                    $s
                );
            })(),
            TypedValue_Kind::Unknown => throw new GoldenAssertionException('Unexpected unknown TypedValue'),
        };
    }
}
