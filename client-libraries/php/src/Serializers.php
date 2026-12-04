<?php

declare(strict_types=1);

namespace SkirClient;

final class Serializers
{
    public const int MIN_SAFE_JS_INT = -9_007_199_254_740_991;
    public const int MAX_SAFE_JS_INT = 9_007_199_254_740_991;

    /** @var ?Serializer<bool> */
    private static ?Serializer $boolSer = null;

    /** @var ?Serializer<int> */
    private static ?Serializer $int32Ser = null;

    /** @var ?Serializer<int> */
    private static ?Serializer $int64Ser = null;

    /** @var ?Serializer<string> */
    private static ?Serializer $hash64Ser = null;

    /** @var ?Serializer<float> */
    private static ?Serializer $float32Ser = null;

    /** @var ?Serializer<float> */
    private static ?Serializer $float64Ser = null;

    /** @var ?Serializer<Timestamp> */
    private static ?Serializer $timestampSer = null;

    /** @var ?Serializer<string> */
    private static ?Serializer $stringSer = null;

    /** @var ?Serializer<ByteString> */
    private static ?Serializer $bytesSer = null;

    /**
     * @return Serializer<bool>
     */
    public static function bool(): Serializer
    {
        return self::$boolSer ??= new Serializer(
            defaultFn: static fn(): bool => false,
            isDefaultFn: static fn(bool $v): bool => !$v,
            toJsonFn: static fn(bool $v, bool $readable): bool|int => $readable ? $v : ($v ? 1 : 0),
            fromJsonFn: static function (mixed $j, bool $keep): bool {
                if (\is_bool($j)) {
                    return $j;
                }
                if (\is_int($j)) {
                    return $j !== 0;
                }
                if (\is_float($j)) {
                    return $j != 0.0 && !\is_nan($j);
                }
                if (\is_string($j)) {
                    if ($j === '' || $j === '0' || $j === '0.0' || $j === '-0' || $j === '-0.0' || $j === 'false' || $j === 'FALSE') {
                        return false;
                    }
                    return true;
                }
                return false;
            },
            encodeFn: static function (bool $v, string &$buf): void {
                $buf .= $v ? "\x01" : "\x00";
            },
            decodeFn: static function (BinaryReader $r, bool $keep): bool {
                $f = BinaryCodec::decodeFloat64($r);
                return $f != 0.0 && !\is_nan($f);
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('bool'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<int>
     */
    public static function int32(): Serializer
    {
        return self::$int32Ser ??= new Serializer(
            defaultFn: static fn(): int => 0,
            isDefaultFn: static fn(int $v): bool => $v === 0,
            toJsonFn: static fn(int $v, bool $readable): int => BinaryCodec::clampInt32($v),
            fromJsonFn: static function (mixed $j, bool $keep): int {
                if (\is_int($j) || \is_float($j) || \is_string($j) || \is_bool($j)) {
                    return BinaryCodec::parseInt32($j);
                }
                return 0;
            },
            encodeFn: static function (int $v, string &$buf): void {
                BinaryCodec::encodeInt32($v, $buf);
            },
            decodeFn: static fn(BinaryReader $r, bool $keep): int => BinaryCodec::decodeInt32($r),
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('int32'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<int>
     */
    public static function int64(): Serializer
    {
        return self::$int64Ser ??= new Serializer(
            defaultFn: static fn(): int => 0,
            isDefaultFn: static fn(int $v): bool => $v === 0,
            toJsonFn: static fn(int $v, bool $readable): int|string => ($v >= self::MIN_SAFE_JS_INT && $v <= self::MAX_SAFE_JS_INT)
                ? $v
                : (string) $v,
            fromJsonFn: static function (mixed $j, bool $keep): int {
                if (\is_int($j) || \is_float($j) || \is_string($j) || \is_bool($j)) {
                    return BinaryCodec::parseInt64($j);
                }
                return 0;
            },
            encodeFn: static function (int $v, string &$buf): void {
                BinaryCodec::encodeInt64($v, $buf);
            },
            decodeFn: static fn(BinaryReader $r, bool $keep): int => BinaryCodec::decodeNumber($r),
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('int64'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<string>
     */
    public static function hash64(): Serializer
    {
        return self::$hash64Ser ??= new Serializer(
            defaultFn: static fn(): string => '0',
            isDefaultFn: static function (string $v): bool {
                [$dec] = BinaryCodec::parseUint64($v);
                return $dec === '0';
            },
            toJsonFn: static function (string $v, bool $readable): int|string {
                [$dec, $bits] = BinaryCodec::parseUint64($v);
                if ($bits >= 0 && $bits <= self::MAX_SAFE_JS_INT) {
                    return $bits;
                }
                return $dec;
            },
            fromJsonFn: static function (mixed $j, bool $keep): string {
                if (\is_int($j) || \is_float($j) || \is_string($j) || \is_bool($j)) {
                    [$dec] = BinaryCodec::parseUint64($j);
                    return $dec;
                }
                return '0';
            },
            encodeFn: static function (string $v, string &$buf): void {
                BinaryCodec::encodeHash64($v, $buf);
            },
            decodeFn: static fn(BinaryReader $r, bool $keep): string => BinaryCodec::decodeHash64($r),
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('hash64'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<float>
     */
    public static function float32(): Serializer
    {
        return self::$float32Ser ??= new Serializer(
            defaultFn: static fn(): float => 0.0,
            isDefaultFn: static fn(float $v): bool => $v == 0.0,
            toJsonFn: static function (float $v, bool $readable): float|int|string {
                $f32 = BinaryCodec::roundFloat32($v);
                if (\is_nan($f32)) {
                    return 'NaN';
                }
                if (\is_infinite($f32)) {
                    return $f32 > 0 ? 'Infinity' : '-Infinity';
                }
                if ($f32 == 0.0) {
                    return 0;
                }
                return $f32;
            },
            fromJsonFn: static function (mixed $j, bool $keep): float {
                if (\is_int($j) || \is_float($j) || \is_string($j) || \is_bool($j)) {
                    $f = BinaryCodec::parseFloat64($j);
                    return BinaryCodec::roundFloat32($f);
                }
                return 0.0;
            },
            encodeFn: static function (float $v, string &$buf): void {
                BinaryCodec::encodeFloat32($v, $buf);
            },
            decodeFn: static function (BinaryReader $r, bool $keep): float {
                $f = BinaryCodec::decodeFloat64($r);
                return BinaryCodec::roundFloat32($f);
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('float32'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<float>
     */
    public static function float64(): Serializer
    {
        return self::$float64Ser ??= new Serializer(
            defaultFn: static fn(): float => 0.0,
            isDefaultFn: static fn(float $v): bool => $v == 0.0,
            toJsonFn: static function (float $v, bool $readable): float|int|string {
                if (\is_nan($v)) {
                    return 'NaN';
                }
                if (\is_infinite($v)) {
                    return $v > 0 ? 'Infinity' : '-Infinity';
                }
                if ($v == 0.0) {
                    return 0;
                }
                return $v;
            },
            fromJsonFn: static function (mixed $j, bool $keep): float {
                if (\is_int($j) || \is_float($j) || \is_string($j) || \is_bool($j)) {
                    return BinaryCodec::parseFloat64($j);
                }
                return 0.0;
            },
            encodeFn: static function (float $v, string &$buf): void {
                BinaryCodec::encodeFloat64($v, $buf);
            },
            decodeFn: static fn(BinaryReader $r, bool $keep): float => BinaryCodec::decodeFloat64($r),
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('float64'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<Timestamp>
     */
    public static function timestamp(): Serializer
    {
        return self::$timestampSer ??= new Serializer(
            defaultFn: static fn(): Timestamp => Timestamp::unixEpoch(),
            isDefaultFn: static fn(Timestamp $v): bool => $v->unixMillis === 0,
            toJsonFn: static function (Timestamp $v, bool $readable): int|array {
                if ($readable) {
                    return [
                        'unix_millis' => $v->unixMillis,
                        'formatted' => $v->toIso8601(),
                    ];
                }
                return $v->unixMillis;
            },
            fromJsonFn: static function (mixed $j, bool $keep): Timestamp {
                if (\is_int($j) || \is_float($j) || \is_string($j)) {
                    return Timestamp::fromUnixMillis(BinaryCodec::parseInt64($j));
                }
                if ($j instanceof \stdClass && isset($j->unix_millis)) {
                    $um = $j->unix_millis;
                    if (\is_int($um) || \is_float($um) || \is_string($um)) {
                        return Timestamp::fromUnixMillis(BinaryCodec::parseInt64($um));
                    }
                }
                if (\is_array($j) && isset($j['unix_millis'])) {
                    $um = $j['unix_millis'];
                    if (\is_int($um) || \is_float($um) || \is_string($um)) {
                        return Timestamp::fromUnixMillis(BinaryCodec::parseInt64($um));
                    }
                }
                return Timestamp::unixEpoch();
            },
            encodeFn: static function (Timestamp $v, string &$buf): void {
                if ($v->unixMillis === 0) {
                    $buf .= "\x00";
                } else {
                    $buf .= "\xEF" . \pack('P', $v->unixMillis);
                }
            },
            decodeFn: static function (BinaryReader $r, bool $keep): Timestamp {
                $wire = $r->readU8();
                if ($wire === 240) {
                    $f = BinaryCodec::unpackF32Le($r->readBytes(4));
                    return Timestamp::fromUnixMillis(BinaryCodec::floatToInt64Clamped($f));
                }
                if ($wire === 241) {
                    $d = BinaryCodec::unpackF64Le($r->readBytes(8));
                    return Timestamp::fromUnixMillis(BinaryCodec::floatToInt64Clamped($d));
                }
                return Timestamp::fromUnixMillis(BinaryCodec::decodeNumberBody($wire, $r));
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('timestamp'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<string>
     */
    public static function string(): Serializer
    {
        return self::$stringSer ??= new Serializer(
            defaultFn: static fn(): string => '',
            isDefaultFn: static fn(string $v): bool => $v === '',
            toJsonFn: static fn(string $v, bool $readable): string => $v,
            fromJsonFn: static function (mixed $j, bool $keep): string {
                if (\is_string($j)) {
                    return $j;
                }
                return '';
            },
            encodeFn: static function (string $v, string &$buf): void {
                if ($v === '') {
                    $buf .= "\xF2";
                } else {
                    $scrubbed = BinaryCodec::scrubUtf8($v);
                    $buf .= "\xF3";
                    BinaryCodec::encodeLength(\strlen($scrubbed), $buf);
                    $buf .= $scrubbed;
                }
            },
            decodeFn: static function (BinaryReader $r, bool $keep): string {
                $wire = $r->readU8();
                if ($wire === 0 || $wire === 242) {
                    return '';
                }
                if ($wire !== 243) {
                    throw new \InvalidArgumentException("Expected string wire; got {$wire}");
                }
                $len = BinaryCodec::decodeNumber($r);
                if ($len < 0 || $len > $r->remaining()) {
                    throw new \InvalidArgumentException("Invalid string length: {$len}");
                }
                return $r->readBytes($len);
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('string'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @return Serializer<ByteString>
     */
    public static function bytes(): Serializer
    {
        return self::$bytesSer ??= new Serializer(
            defaultFn: static fn(): ByteString => ByteString::empty(),
            isDefaultFn: static fn(ByteString $v): bool => $v->isEmpty(),
            toJsonFn: static fn(ByteString $v, bool $readable): string => $readable
                ? ('hex:' . $v->toHex())
                : $v->toBase64(),
            fromJsonFn: static function (mixed $j, bool $keep): ByteString {
                if (!\is_string($j) || $j === '') {
                    return ByteString::empty();
                }
                if (\str_starts_with($j, 'hex:')) {
                    return ByteString::fromHex(\substr($j, 4));
                }
                return ByteString::fromBase64($j);
            },
            encodeFn: static function (ByteString $v, string &$buf): void {
                if ($v->isEmpty()) {
                    $buf .= "\xF4";
                } else {
                    $buf .= "\xF5";
                    BinaryCodec::encodeLength($v->length(), $buf);
                    $buf .= $v->bytes;
                }
            },
            decodeFn: static function (BinaryReader $r, bool $keep): ByteString {
                $wire = $r->readU8();
                if ($wire === 0 || $wire === 244) {
                    return ByteString::empty();
                }
                if ($wire !== 245) {
                    throw new \InvalidArgumentException("Expected bytes wire; got {$wire}");
                }
                $len = BinaryCodec::decodeNumber($r);
                if ($len < 0 || $len > $r->remaining()) {
                    throw new \InvalidArgumentException("Invalid bytes length: {$len}");
                }
                return ByteString::fromBytes($r->readBytes($len));
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::primitive('bytes'),
            collectRecordsFn: static function (array &$visited, array &$records): void {},
        );
    }

    /**
     * @template T
     * @param Serializer<T> $other
     * @return Serializer<?T>
     */
    public static function optional(Serializer $other): Serializer
    {
        /** @var Serializer<?T> */
        return new Serializer(
            defaultFn: static fn(): mixed => null,
            isDefaultFn: static fn(mixed $v): bool => $v === null,
            toJsonFn: static fn(mixed $v, bool $readable): mixed => $v === null ? null : $other->toJson($v, $readable),
            fromJsonFn: static fn(mixed $j, bool $keep): mixed => $j === null ? null : $other->fromJson($j, $keep),
            encodeFn: static function (mixed $v, string &$buf) use ($other): void {
                if ($v === null) {
                    $buf .= "\xFF";
                } else {
                    $other->encode($v, $buf);
                }
            },
            decodeFn: static function (BinaryReader $r, bool $keep) use ($other): mixed {
                if ($r->remaining() <= 0) {
                    throw new \InvalidArgumentException('Unexpected EOF in optional decode');
                }
                if (\ord($r->data[$r->pos]) === 255) {
                    $r->pos += 1;
                    return null;
                }
                return $other->decode($r, $keep);
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::optional($other->typeSignature()),
            collectRecordsFn: static function (array &$visited, array &$records) use ($other): void {
                $other->collectRecords($visited, $records);
            },
        );
    }

    /**
     * @template T
     * @param Serializer<T> $item
     * @return Serializer<list<T>>
     */
    public static function array(Serializer $item, string $keyExtractor = ''): Serializer
    {
        /** @var Serializer<list<T>> */
        return new Serializer(
            defaultFn: static fn(): array => [],
            isDefaultFn: static fn(array $v): bool => $v === [],
            toJsonFn: static function (array $v, bool $readable) use ($item): array {
                $res = [];
                foreach ($v as $el) {
                    $res[] = $item->toJson($el, $readable);
                }
                return $res;
            },
            fromJsonFn: static function (mixed $j, bool $keep) use ($item): array {
                if (!\is_array($j)) {
                    return [];
                }
                $res = [];
                foreach ($j as $el) {
                    $res[] = $item->fromJson($el, $keep);
                }
                return $res;
            },
            encodeFn: static function (array $v, string &$buf) use ($item): void {
                $n = \count($v);
                if ($n <= 3) {
                    $buf .= \chr(246 + $n);
                } else {
                    $buf .= "\xFA";
                    BinaryCodec::encodeLength($n, $buf);
                }
                foreach ($v as $el) {
                    $item->encode($el, $buf);
                }
            },
            decodeFn: static function (BinaryReader $r, bool $keep) use ($item): array {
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
                    $res[] = $item->decode($r, $keep);
                }
                return $res;
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::array($item->typeSignature(), $keyExtractor),
            collectRecordsFn: static function (array &$visited, array &$records) use ($item): void {
                $item->collectRecords($visited, $records);
            },
        );
    }

    /**
     * @template T
     * @template K
     * @param Serializer<T> $item
     * @param \Closure(T): K $keyFn
     * @param ?T $defaultItem
     * @return Serializer<KeyedItems<T, K>>
     */
    public static function keyedArray(Serializer $item, string $keyExtractor, \Closure $keyFn, mixed $defaultItem = null): Serializer
    {
        $def = $defaultItem ?? $item->defaultValue();
        /** @var Serializer<KeyedItems<T, K>> */
        return new Serializer(
            defaultFn: static fn(): KeyedItems => KeyedItems::empty(),
            isDefaultFn: static fn(KeyedItems $v): bool => $v->isEmpty(),
            toJsonFn: static function (KeyedItems $v, bool $readable) use ($item): array {
                $res = [];
                foreach ($v->toArray() as $el) {
                    $res[] = $item->toJson($el, $readable);
                }
                return $res;
            },
            fromJsonFn: static function (mixed $j, bool $keep) use ($item, $keyFn, $def): KeyedItems {
                if (!\is_array($j) || $j === []) {
                    return KeyedItems::empty();
                }
                $res = [];
                foreach ($j as $el) {
                    $res[] = $item->fromJson($el, $keep);
                }
                return new KeyedItems($res, $keyFn, $def);
            },
            encodeFn: static function (KeyedItems $v, string &$buf) use ($item): void {
                $arr = $v->toArray();
                $n = \count($arr);
                if ($n <= 3) {
                    $buf .= \chr(246 + $n);
                } else {
                    $buf .= "\xFA";
                    BinaryCodec::encodeLength($n, $buf);
                }
                foreach ($arr as $el) {
                    $item->encode($el, $buf);
                }
            },
            decodeFn: static function (BinaryReader $r, bool $keep) use ($item, $keyFn, $def): KeyedItems {
                $wire = $r->readU8();
                if ($wire === 0 || $wire === 246) {
                    return KeyedItems::empty();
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
                if ($count === 0) {
                    return KeyedItems::empty();
                }
                $res = [];
                for ($i = 0; $i < $count; $i++) {
                    $res[] = $item->decode($r, $keep);
                }
                return new KeyedItems($res, $keyFn, $def);
            },
            typeSigFn: static fn(): TypeSignature => TypeSignature::array($item->typeSignature(), $keyExtractor),
            collectRecordsFn: static function (array &$visited, array &$records) use ($item): void {
                $item->collectRecords($visited, $records);
            },
        );
    }
}
