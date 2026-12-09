<?php

declare(strict_types=1);

namespace SkirClient\Internal;

use SkirClient\ByteString;
use SkirClient\Serializer;
use SkirClient\TypeDescriptor;

/**
 * Concrete runtime implementation of {@see Serializer}.
 *
 * @template T
 * @implements Serializer<T>
 * @internal
 */
final class SerializerImpl implements Serializer
{
    private ?TypeDescriptor $cachedTypeDescriptor = null;

    /**
     * @param \Closure(): mixed $defaultFn
     * @param \Closure(T): bool $isDefaultFn
     * @param \Closure(T, bool): mixed $toJsonFn
     * @param \Closure(mixed, bool): T $fromJsonFn
     * @param \Closure(T, string&): void $encodeFn
     * @param \Closure(BinaryReader, bool): T $decodeFn
     * @param \Closure(): TypeSignature $typeSigFn
     * @param \Closure(array<string, true>&, list<RecordDescriptor>&): void $collectRecordsFn
     */
    public function __construct(
        private readonly \Closure $defaultFn,
        private readonly \Closure $isDefaultFn,
        private readonly \Closure $toJsonFn,
        private readonly \Closure $fromJsonFn,
        private readonly \Closure $encodeFn,
        private readonly \Closure $decodeFn,
        private readonly \Closure $typeSigFn,
        private readonly \Closure $collectRecordsFn,
    ) {}

    /**
     * @template U
     * @param Serializer<U> $serializer
     * @return self<U>
     */
    public static function of(Serializer $serializer): self
    {
        if (!$serializer instanceof self) {
            throw new \InvalidArgumentException('Custom Serializer implementations are not supported');
        }
        return $serializer;
    }

    /**
     * @template U
     * @param Serializer<U> $item
     * @return Serializer<list<U>>
     */
    public static function array(Serializer $item, string $keyExtractor = ''): Serializer
    {
        $itemImpl = self::of($item);
        /** @var self<list<U>> */
        return new self(
            defaultFn: static fn(): array => [],
            isDefaultFn: static fn(array $v): bool => $v === [],
            toJsonFn: static function (array $v, bool $readable) use ($itemImpl): array {
                $res = [];
                foreach ($v as $el) {
                    $res[] = $itemImpl->toJson($el, $readable);
                }
                return $res;
            },
            fromJsonFn: static function (mixed $j, bool $keep) use ($itemImpl): array {
                if (!\is_array($j)) {
                    return [];
                }
                $res = [];
                foreach ($j as $el) {
                    $res[] = $itemImpl->fromJson($el, $keep);
                }
                return $res;
            },
            encodeFn: static function (array $v, string &$buf) use ($itemImpl): void {
                $n = \count($v);
                if ($n <= 3) {
                    $buf .= \chr(246 + $n);
                } else {
                    $buf .= "\xFA";
                    BinaryCodec::encodeLength($n, $buf);
                }
                foreach ($v as $el) {
                    $itemImpl->encode($el, $buf);
                }
            },
            decodeFn: static function (BinaryReader $r, bool $keep) use ($itemImpl): array {
                $wire = $r->readU8();
                if ($wire === 0 || $wire === 246) {
                    return [];
                }
                if ($wire >= 247 && $wire <= 249) {
                    $count = $wire - 246;
                } elseif ($wire === 250) {
                    $count = BinaryCodec::decodeNumber($r);
                } else {
                    throw new \InvalidArgumentException("Expected array wire; got {$wire}");
                }
                if ($count < 0 || $count > $r->remaining()) {
                    throw new \InvalidArgumentException("Invalid array count: {$count}");
                }
                $res = [];
                for ($i = 0; $i < $count; $i++) {
                    $res[] = $itemImpl->decode($r, $keep);
                }
                return $res;
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::array($itemImpl->typeSignature(), $keyExtractor),
            collectRecordsFn: static function (array &$visited, array &$records) use ($itemImpl): void {
                $itemImpl->collectRecords($visited, $records);
            },
        );
    }

    /**
     * @return T
     */
    public function defaultValue(): mixed
    {
        return ($this->defaultFn)();
    }

    /**
     * @param T $value
     */
    public function isDefaultValue(mixed $value): bool
    {
        return ($this->isDefaultFn)($value);
    }

    /**
     * @template U
     * @param Serializer<U> $serializer
     * @param U $value
     */
    public static function isDefault(Serializer $serializer, mixed $value): bool
    {
        return self::of($serializer)->isDefaultValue($value);
    }

    public function toJson(mixed $value, bool $readable = false): mixed
    {
        return ($this->toJsonFn)($value, $readable);
    }

    public function toJsonCode(mixed $value, bool $readable = false): string
    {
        return JsonFormatter::format($this->toJson($value, $readable), pretty: $readable);
    }

    public function fromJson(mixed $json, bool $keepUnrecognizedValues = false): mixed
    {
        return ($this->fromJsonFn)($json, $keepUnrecognizedValues);
    }

    public function fromJsonCode(string $jsonCode, bool $keepUnrecognizedValues = false, int $maxNestingDepth = -1): mixed
    {
        if ($maxNestingDepth >= 0) {
            DepthUtils::expectJsonDepthWithinLimit($jsonCode, $maxNestingDepth);
        }
        try {
            $parsed = \json_decode($jsonCode, false, 512, \JSON_BIGINT_AS_STRING | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new \InvalidArgumentException('Invalid JSON: ' . $e->getMessage(), 0, $e);
        }
        return $this->fromJson($parsed, $keepUnrecognizedValues);
    }

    /**
     * @param T $value
     */
    public function encode(mixed $value, string &$buf): void
    {
        ($this->encodeFn)($value, $buf);
    }

    /**
     * @return T
     */
    public function decode(BinaryReader $reader, bool $keepUnrecognizedValues = false): mixed
    {
        return ($this->decodeFn)($reader, $keepUnrecognizedValues);
    }

    public function toBytes(mixed $value): ByteString
    {
        $buf = 'skir';
        $this->encode($value, $buf);
        return ByteString::fromBytes($buf);
    }

    public function fromBytes(ByteString|string $bytes, bool $keepUnrecognizedValues = false, int $maxNestingDepth = -1): mixed
    {
        $raw = $bytes instanceof ByteString ? $bytes->toBytes() : $bytes;
        if (\str_starts_with($raw, 'skir')) {
            if ($maxNestingDepth >= 0) {
                DepthUtils::expectBinaryDepthWithinLimit($raw, $maxNestingDepth, 4);
            }
            $reader = new BinaryReader($raw, 4);
            $val = $this->decode($reader, $keepUnrecognizedValues);
            if ($reader->remaining() !== 0) {
                throw new \InvalidArgumentException('Trailing bytes after Skir binary value');
            }
            return $val;
        }
        return $this->fromJsonCode($raw, $keepUnrecognizedValues, $maxNestingDepth);
    }

    public function typeSignature(): TypeSignature
    {
        return ($this->typeSigFn)();
    }

    /**
     * @param array<string, true> $visited
     * @param list<RecordDescriptor> $records
     */
    public function collectRecords(array &$visited, array &$records): void
    {
        ($this->collectRecordsFn)($visited, $records);
    }

    public function typeDescriptor(): TypeDescriptor
    {
        if ($this->cachedTypeDescriptor !== null) {
            return $this->cachedTypeDescriptor;
        }
        /** @var array<string, true> $visited */
        $visited = [];
        /** @var list<RecordDescriptor> $records */
        $records = [];
        $this->collectRecords($visited, $records);
        return $this->cachedTypeDescriptor = new TypeDescriptor($this->typeSignature(), $records);
    }
}
