<?php

declare(strict_types=1);

namespace SkirClient;

final class BinaryCodec
{
    public const int MIN_INT32 = -2_147_483_648;
    public const int MAX_INT32 = 2_147_483_647;
    public const int MIN_INT64 = \PHP_INT_MIN;
    public const int MAX_INT64 = \PHP_INT_MAX;
    public const string MAX_UINT64_STR = '18446744073709551615';

    private const string INVALID_UTF8_REGEX =
        '/(?:[\x00-\x7F]++'
        . '|[\xC2-\xDF][\x80-\xBF]'
        . '|\xE0[\xA0-\xBF][\x80-\xBF]'
        . '|[\xE1-\xEC\xEE\xEF][\x80-\xBF]{2}'
        . '|\xED[\x80-\x9F][\x80-\xBF]'
        . '|\xF0[\x90-\xBF][\x80-\xBF]{2}'
        . '|[\xF1-\xF3][\x80-\xBF]{3}'
        . '|\xF4[\x80-\x8F][\x80-\xBF]{2})++(*SKIP)(*FAIL)'
        . '|./s';

    /**
     * Replaces every invalid UTF-8 byte in $s with U+FFFD (\xEF\xBF\xBD) using PCRE2 in C.
     */
    public static function scrubUtf8(string $s): string
    {
        if (\preg_match('//u', $s) === 1) {
            return $s;
        }
        return (string) \preg_replace(self::INVALID_UTF8_REGEX, "\xEF\xBF\xBD", $s);
    }

    public static function clampInt32(int $val): int
    {
        if ($val < self::MIN_INT32) {
            return self::MIN_INT32;
        }
        if ($val > self::MAX_INT32) {
            return self::MAX_INT32;
        }
        return $val;
    }

    public static function floatToInt64Clamped(float $f): int
    {
        if (\is_nan($f)) {
            return 0;
        }
        if ($f >= 9223372036854775807.0) {
            return self::MAX_INT64;
        }
        if ($f <= -9223372036854775808.0) {
            return self::MIN_INT64;
        }
        return (int) $f;
    }

    public static function floatToInt32Clamped(float $f): int
    {
        if (\is_nan($f)) {
            return 0;
        }
        if ($f >= 2147483647.0) {
            return self::MAX_INT32;
        }
        if ($f <= -2147483648.0) {
            return self::MIN_INT32;
        }
        return (int) $f;
    }

    public static function floatToUint64StrClamped(float $f): string
    {
        if (\is_nan($f) || $f <= 0.0) {
            return '0';
        }
        if ($f >= 18446744073709551615.0) {
            return self::MAX_UINT64_STR;
        }
        if ($f < 9223372036854775807.0) {
            return (string) ((int) $f);
        }
        // For [2^63, 2^64), divide by 2
        $half = (int) ($f * 0.5);
        return self::uint64BitsToDecStr($half << 1);
    }

    /**
     * Converts a 64-bit PHP integer (interpreted as unsigned 64-bit bits) to a decimal string.
     */
    public static function uint64BitsToDecStr(int $bits): string
    {
        if ($bits >= 0) {
            return (string) $bits;
        }
        // $bits < 0 means top bit (2^63) is set.
        // Unsigned value = ($bits & 0x7FFFFFFFFFFFFFFF) + 9223372036854775808
        $hi = ($bits >> 1) & 0x7FFFFFFFFFFFFFFF;
        $lo = $bits & 1;
        // $hi * 2 + $lo using decimal division by 5:
        // ($hi / 5) * 10 + (($hi % 5) * 2 + $lo)
        $q = \intdiv($hi, 5);
        $r = ($hi % 5) * 2 + $lo;
        return (string) $q . (string) $r;
    }

    /**
     * Parses a decimal or float string/int/float into a clamped uint64 decimal string
     * and its 64-bit two's complement integer bits.
     *
     * @return array{string, int} [decimalString, rawInt64Bits]
     */
    public static function parseUint64(int|float|string|bool $input): array
    {
        if (\is_bool($input)) {
            return $input ? ['1', 1] : ['0', 0];
        }
        if (\is_int($input)) {
            if ($input <= 0) {
                return ['0', 0];
            }
            return [(string) $input, $input];
        }
        if (\is_float($input)) {
            $s = self::floatToUint64StrClamped($input);
            return self::parseUint64DecStr($s);
        }
        $trimmed = \trim($input);
        if ($trimmed === '' || $trimmed[0] === '-') {
            return ['0', 0];
        }
        if (\strpbrk($trimmed, '.eEINn') !== false) {
            $f = self::parseFloat64($trimmed);
            $s = self::floatToUint64StrClamped($f);
            return self::parseUint64DecStr($s);
        }
        return self::parseUint64DecStr($trimmed);
    }

    /**
     * @return array{string, int}
     */
    public static function parseUint64DecStr(string $s): array
    {
        $len = \strlen($s);
        if ($len === 0 || $s[0] === '-') {
            return ['0', 0];
        }
        $start = $s[0] === '+' ? 1 : 0;
        $digits = '';
        for ($i = $start; $i < $len; $i++) {
            $c = $s[$i];
            if ($c < '0' || $c > '9') {
                break;
            }
            $digits .= $c;
        }
        $digits = \ltrim($digits, '0');
        if ($digits === '') {
            return ['0', 0];
        }
        if (\strlen($digits) > 20 || (\strlen($digits) === 20 && \strcmp($digits, self::MAX_UINT64_STR) >= 0)) {
            return [self::MAX_UINT64_STR, -1];
        }
        if (\strlen($digits) < 19 || (\strlen($digits) === 19 && \strcmp($digits, '9223372036854775807') <= 0)) {
            $val = (int) $digits;
            return [(string) $val, $val];
        }
        // Value is in [9223372036854775808, 18446744073709551615]
        // Split into prefix (all but last digit) and last digit
        $prefix = (int) \substr($digits, 0, -1);
        $last = \ord($digits[\strlen($digits) - 1]) - 48;
        // Compute ($prefix * 10 + $last) mod 2^64 via 32-bit limbs
        $lo32 = ($prefix & 0xFFFFFFFF) * 10 + $last;
        $hi32 = (($prefix >> 32) & 0xFFFFFFFF) * 10 + ($lo32 >> 32);
        $lo32 &= 0xFFFFFFFF;
        $hi32 &= 0xFFFFFFFF;
        $bits = ($hi32 << 32) | $lo32;
        return [$digits, $bits];
    }

    public static function parseInt64(int|float|string|bool $input): int
    {
        if (\is_int($input)) {
            return $input;
        }
        if (\is_bool($input)) {
            return $input ? 1 : 0;
        }
        if (\is_float($input)) {
            return self::floatToInt64Clamped($input);
        }
        $s = \trim($input);
        if ($s === '') {
            return 0;
        }
        if (\strpbrk($s, '.eEINn') !== false) {
            return self::floatToInt64Clamped(self::parseFloat64($s));
        }
        $neg = $s[0] === '-';
        $start = ($neg || $s[0] === '+') ? 1 : 0;
        $digits = '';
        $len = \strlen($s);
        for ($i = $start; $i < $len; $i++) {
            $c = $s[$i];
            if ($c < '0' || $c > '9') {
                break;
            }
            $digits .= $c;
        }
        $digits = \ltrim($digits, '0');
        if ($digits === '') {
            return 0;
        }
        if (!$neg) {
            if (\strlen($digits) > 19 || (\strlen($digits) === 19 && \strcmp($digits, '9223372036854775807') >= 0)) {
                return self::MAX_INT64;
            }
            return (int) $digits;
        } else {
            if (\strlen($digits) > 19 || (\strlen($digits) === 19 && \strcmp($digits, '9223372036854775808') >= 0)) {
                return self::MIN_INT64;
            }
            return -((int) $digits);
        }
    }

    public static function parseInt32(int|float|string|bool $input): int
    {
        return self::clampInt32(self::parseInt64($input));
    }

    public static function parseFloat64(int|float|string|bool $input): float
    {
        if (\is_float($input)) {
            return $input;
        }
        if (\is_int($input)) {
            return (float) $input;
        }
        if (\is_bool($input)) {
            return $input ? 1.0 : 0.0;
        }
        if ($input === 'NaN') {
            return \NAN;
        }
        if ($input === 'Infinity' || $input === '+Infinity') {
            return \INF;
        }
        if ($input === '-Infinity') {
            return -\INF;
        }
        return (float) $input;
    }

    public static function encodeInt32(int $val, string &$buf): void
    {
        $v = self::clampInt32($val);
        if ($v >= 0) {
            if ($v <= 231) {
                $buf .= \chr($v);
            } elseif ($v <= 65535) {
                $buf .= "\xE8" . \pack('v', $v);
            } else {
                $buf .= "\xE9" . \pack('V', $v);
            }
        } else {
            if ($v >= -256) {
                $buf .= "\xEB" . \chr($v + 256);
            } elseif ($v >= -65536) {
                $buf .= "\xEC" . \pack('v', $v + 65536);
            } else {
                $buf .= "\xED" . \pack('V', $v & 0xFFFFFFFF);
            }
        }
    }

    public static function encodeInt64(int $val, string &$buf): void
    {
        if ($val >= self::MIN_INT32 && $val <= self::MAX_INT32) {
            self::encodeInt32($val, $buf);
        } else {
            $buf .= "\xEE" . \pack('P', $val);
        }
    }

    public static function encodeHash64(int|string $val, string &$buf): void
    {
        [, $bits] = self::parseUint64($val);
        if ($bits >= 0) {
            if ($bits <= 231) {
                $buf .= \chr($bits);
            } elseif ($bits <= 65535) {
                $buf .= "\xE8" . \pack('v', $bits);
            } elseif ($bits <= 4294967295) {
                $buf .= "\xE9" . \pack('V', $bits);
            } else {
                $buf .= "\xEA" . \pack('P', $bits);
            }
        } else {
            $buf .= "\xEA" . \pack('P', $bits);
        }
    }

    public static function encodeLength(int $len, string &$buf): void
    {
        if ($len <= 0) {
            $buf .= "\x00";
        } elseif ($len <= 231) {
            $buf .= \chr($len);
        } elseif ($len <= 65535) {
            $buf .= "\xE8" . \pack('v', $len);
        } elseif ($len <= 4294967295) {
            $buf .= "\xE9" . \pack('V', $len);
        } else {
            $buf .= "\xEA" . \pack('P', $len);
        }
    }

    public static function unpackU16Le(string $bytes): int
    {
        $arr = \unpack('v', $bytes);
        \assert(\is_array($arr));
        return (int) $arr[1];
    }

    public static function unpackU32Le(string $bytes): int
    {
        $arr = \unpack('V', $bytes);
        \assert(\is_array($arr));
        return (int) $arr[1];
    }

    public static function unpackU64Le(string $bytes): int
    {
        $arr = \unpack('P', $bytes);
        \assert(\is_array($arr));
        return (int) $arr[1];
    }

    public static function unpackF32Le(string $bytes): float
    {
        $arr = \unpack('g', $bytes);
        \assert(\is_array($arr));
        return (float) $arr[1];
    }

    public static function unpackF64Le(string $bytes): float
    {
        $arr = \unpack('e', $bytes);
        \assert(\is_array($arr));
        return (float) $arr[1];
    }

    public static function roundFloat32(float $v): float
    {
        return self::unpackF32Le(\pack('g', $v));
    }

    public static function encodeFloat32(float $val, string &$buf): void
    {
        if ($val == 0.0) {
            $buf .= "\x00";
        } else {
            $buf .= "\xF0" . \pack('g', $val);
        }
    }

    public static function encodeFloat64(float $val, string &$buf): void
    {
        if ($val == 0.0) {
            $buf .= "\x00";
        } else {
            $buf .= "\xF1" . \pack('e', $val);
        }
    }

    public static function decodeNumberBody(int $wire, BinaryReader $r): int
    {
        if ($wire <= 231) {
            return $wire;
        }
        return match ($wire) {
            232 => self::unpackU16Le($r->readBytes(2)),
            233 => self::unpackU32Le($r->readBytes(4)),
            234, 238, 239 => self::unpackU64Le($r->readBytes(8)),
            235 => $r->readU8() - 256,
            236 => self::unpackU16Le($r->readBytes(2)) - 65536,
            237 => self::signExtend32(self::unpackU32Le($r->readBytes(4))),
            240 => self::floatToInt64Clamped(self::unpackF32Le($r->readBytes(4))),
            241 => self::floatToInt64Clamped(self::unpackF64Le($r->readBytes(8))),
            default => throw new \InvalidArgumentException("Expected number wire; got {$wire}"),
        };
    }

    public static function decodeNumber(BinaryReader $r): int
    {
        return self::decodeNumberBody($r->readU8(), $r);
    }

    public static function decodeInt32(BinaryReader $r): int
    {
        $wire = $r->readU8();
        if ($wire === 240) {
            return self::floatToInt32Clamped(self::unpackF32Le($r->readBytes(4)));
        }
        if ($wire === 241) {
            return self::floatToInt32Clamped(self::unpackF64Le($r->readBytes(8)));
        }
        $n = self::decodeNumberBody($wire, $r);
        return self::signExtend32($n & 0xFFFFFFFF);
    }

    public static function decodeHash64(BinaryReader $r): string
    {
        $wire = $r->readU8();
        if ($wire === 240) {
            return self::floatToUint64StrClamped(self::unpackF32Le($r->readBytes(4)));
        }
        if ($wire === 241) {
            return self::floatToUint64StrClamped(self::unpackF64Le($r->readBytes(8)));
        }
        $bits = self::decodeNumberBody($wire, $r);
        return self::uint64BitsToDecStr($bits);
    }

    public static function decodeFloat64(BinaryReader $r): float
    {
        $wire = $r->readU8();
        if ($wire <= 231) {
            return (float) $wire;
        }
        return match ($wire) {
            232 => (float) self::unpackU16Le($r->readBytes(2)),
            233 => (float) self::unpackU32Le($r->readBytes(4)),
            234 => (float) self::uint64BitsToDecStr(self::unpackU64Le($r->readBytes(8))),
            235 => (float) ($r->readU8() - 256),
            236 => (float) (self::unpackU16Le($r->readBytes(2)) - 65536),
            237 => (float) self::signExtend32(self::unpackU32Le($r->readBytes(4))),
            238, 239 => (float) self::unpackU64Le($r->readBytes(8)),
            240 => self::unpackF32Le($r->readBytes(4)),
            241 => self::unpackF64Le($r->readBytes(8)),
            default => throw new \InvalidArgumentException("Expected float wire; got {$wire}"),
        };
    }

    public static function skipValue(BinaryReader $r): void
    {
        $wire = $r->readU8();
        if ($wire <= 231 || $wire === 242 || $wire === 244 || $wire === 246 || $wire === 255) {
            return;
        }
        match ($wire) {
            235 => $r->advance(1),
            232, 236 => $r->advance(2),
            233, 237, 240 => $r->advance(4),
            234, 238, 239, 241 => $r->advance(8),
            243, 245 => (function () use ($r): void {
                $len = self::decodeNumber($r);
                if ($len < 0 || $len > $r->remaining()) {
                    throw new \InvalidArgumentException("Invalid length in skipValue: {$len}");
                }
                $r->advance($len);
            })(),
            247, 248, 249 => (function () use ($r, $wire): void {
                $count = $wire - 246;
                for ($i = 0; $i < $count; $i++) {
                    self::skipValue($r);
                }
            })(),
            250 => (function () use ($r): void {
                $count = self::decodeNumber($r);
                if ($count < 0 || $count > $r->remaining()) {
                    throw new \InvalidArgumentException("Invalid array count in skipValue: {$count}");
                }
                for ($i = 0; $i < $count; $i++) {
                    self::skipValue($r);
                }
            })(),
            251, 252, 253, 254 => self::skipValue($r),
            default => throw new \InvalidArgumentException("Unknown wire tag in skipValue: {$wire}"),
        };
    }

    private static function signExtend32(int $u32): int
    {
        $u = $u32 & 0xFFFFFFFF;
        return ($u & 0x80000000) !== 0 ? ($u - 0x100000000) : $u;
    }
}
