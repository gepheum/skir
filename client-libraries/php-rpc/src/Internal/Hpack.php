<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Pure-PHP RFC 7541 HPACK header compressor and decompressor with full
 * 61-entry static table, dynamic table eviction, dynamic table size updates,
 * prefix integer coding, and Huffman string support.
 *
 * @internal
 */
final class Hpack
{
    /**
     * RFC 7541 Appendix A Static Table (1-indexed `1..61`).
     *
     * @var array<int, array{0: string, 1: string}>
     */
    public const array STATIC_TABLE = [
        1 => [':authority', ''],
        2 => [':method', 'GET'],
        3 => [':method', 'POST'],
        4 => [':path', '/'],
        5 => [':path', '/index.html'],
        6 => [':scheme', 'http'],
        7 => [':scheme', 'https'],
        8 => [':status', '200'],
        9 => [':status', '204'],
        10 => [':status', '206'],
        11 => [':status', '304'],
        12 => [':status', '400'],
        13 => [':status', '404'],
        14 => [':status', '500'],
        15 => ['accept-charset', ''],
        16 => ['accept-encoding', 'gzip, deflate'],
        17 => ['accept-language', ''],
        18 => ['accept-ranges', ''],
        19 => ['accept', ''],
        20 => ['access-control-allow-origin', ''],
        21 => ['age', ''],
        22 => ['allow', ''],
        23 => ['authorization', ''],
        24 => ['cache-control', ''],
        25 => ['content-disposition', ''],
        26 => ['content-encoding', ''],
        27 => ['content-language', ''],
        28 => ['content-length', ''],
        29 => ['content-location', ''],
        30 => ['content-range', ''],
        31 => ['content-type', ''],
        32 => ['cookie', ''],
        33 => ['date', ''],
        34 => ['etag', ''],
        35 => ['expect', ''],
        36 => ['expires', ''],
        37 => ['from', ''],
        38 => ['host', ''],
        39 => ['if-match', ''],
        40 => ['if-modified-since', ''],
        41 => ['if-none-match', ''],
        42 => ['if-range', ''],
        43 => ['if-unmodified-since', ''],
        44 => ['last-modified', ''],
        45 => ['link', ''],
        46 => ['location', ''],
        47 => ['max-forwards', ''],
        48 => ['proxy-authenticate', ''],
        49 => ['proxy-authorization', ''],
        50 => ['range', ''],
        51 => ['referer', ''],
        52 => ['refresh', ''],
        53 => ['retry-after', ''],
        54 => ['server', ''],
        55 => ['set-cookie', ''],
        56 => ['strict-transport-security', ''],
        57 => ['transfer-encoding', ''],
        58 => ['user-agent', ''],
        59 => ['vary', ''],
        60 => ['via', ''],
        61 => ['www-authenticate', ''],
    ];

    private const int STATIC_TABLE_COUNT = 61;

    /** @var array<string, int>|null */
    private static ?array $staticExactMap = null;

    /** @var array<string, int>|null */
    private static ?array $staticNameMap = null;

    /**
     * Dynamic table entries ordered newest-first (`0` => index `62`).
     *
     * @var list<array{0: string, 1: string, 2: int}>
     */
    private array $dynamicTable = [];

    private int $dynamicSize = 0;
    private int $maxTableSize;
    private int $protocolMaxTableSize;

    /** @var list<int> */
    private array $pendingEncoderSizeUpdates = [];

    public function __construct(int $maxTableSize = 4096)
    {
        $this->maxTableSize = \max(0, $maxTableSize);
        $this->protocolMaxTableSize = $this->maxTableSize;
    }

    public function dynamicTableSize(): int
    {
        return $this->dynamicSize;
    }

    public function maxTableSize(): int
    {
        return $this->maxTableSize;
    }

    /**
     * Updates the protocol maximum dynamic table size advertised via `SETTINGS_HEADER_TABLE_SIZE`.
     */
    public function setProtocolMaxTableSize(int $size, bool $isEncoder = false): void
    {
        $clamped = \max(0, $size);
        $this->protocolMaxTableSize = $clamped;
        if ($isEncoder) {
            if ($clamped < $this->maxTableSize) {
                $this->maxTableSize = $clamped;
                $this->evictToSize($this->maxTableSize);
            } else {
                $this->maxTableSize = $clamped;
            }
            $this->pendingEncoderSizeUpdates[] = $this->maxTableSize;
        } elseif ($this->maxTableSize > $clamped) {
            $this->maxTableSize = $clamped;
            $this->evictToSize($this->maxTableSize);
        }
    }

    /**
     * Encodes a list of `[name, value]` header pairs into an RFC 7541 HPACK header block.
     *
     * @param list<array{0: string, 1: string}> $headers
     */
    public function encode(array $headers, bool $useHuffman = true): string
    {
        self::initStaticLookups();
        \assert(self::$staticExactMap !== null && self::$staticNameMap !== null);

        $out = '';
        if ($this->pendingEncoderSizeUpdates !== []) {
            $minSeen = \min($this->pendingEncoderSizeUpdates);
            $last = $this->pendingEncoderSizeUpdates[\count($this->pendingEncoderSizeUpdates) - 1];
            $this->pendingEncoderSizeUpdates = [];
            if ($minSeen < $last) {
                $out .= self::encodeInt($minSeen, 5, 0x20);
            }
            $out .= self::encodeInt($last, 5, 0x20);
        }

        foreach ($headers as [$rawName, $value]) {
            $name = \strtolower($rawName);
            $exactKey = $name . "\x00" . $value;

            // 1. Check exact match in static table or dynamic table
            $exactIdx = self::$staticExactMap[$exactKey] ?? null;
            if ($exactIdx === null) {
                foreach ($this->dynamicTable as $offset => [$dName, $dVal]) {
                    if ($dName === $name && $dVal === $value) {
                        $exactIdx = self::STATIC_TABLE_COUNT + 1 + $offset;
                        break;
                    }
                }
            }
            if ($exactIdx !== null) {
                $out .= self::encodeInt($exactIdx, 7, 0x80);
                continue;
            }

            // 2. Check name match in static table or dynamic table
            $nameIdx = self::$staticNameMap[$name] ?? null;
            if ($nameIdx === null) {
                foreach ($this->dynamicTable as $offset => [$dName]) {
                    if ($dName === $name) {
                        $nameIdx = self::STATIC_TABLE_COUNT + 1 + $offset;
                        break;
                    }
                }
            }

            $sensitive = $name === 'authorization' || $name === 'cookie' || $name === 'set-cookie' || $name === 'proxy-authorization';
            if ($sensitive) {
                // Never indexed: 0001xxxx (4-bit prefix)
                $out .= self::encodeInt($nameIdx ?? 0, 4, 0x10);
                if ($nameIdx === null) {
                    $out .= self::encodeString($name, $useHuffman);
                }
                $out .= self::encodeString($value, $useHuffman);
            } elseif (\strlen($name) + \strlen($value) + 32 <= $this->maxTableSize && $name !== ':path') {
                // Literal with incremental indexing: 01xxxxxx (6-bit prefix)
                $out .= self::encodeInt($nameIdx ?? 0, 6, 0x40);
                if ($nameIdx === null) {
                    $out .= self::encodeString($name, $useHuffman);
                }
                $out .= self::encodeString($value, $useHuffman);
                $this->insertDynamic($name, $value);
            } else {
                // Literal without indexing: 0000xxxx (4-bit prefix)
                $out .= self::encodeInt($nameIdx ?? 0, 4, 0x00);
                if ($nameIdx === null) {
                    $out .= self::encodeString($name, $useHuffman);
                }
                $out .= self::encodeString($value, $useHuffman);
            }
        }

        return $out;
    }

    /**
     * Decodes an RFC 7541 HPACK header block into `[name, value]` pairs.
     *
     * @return list<array{0: string, 1: string}>
     * @throws HpackException
     */
    public function decode(string $block, int $maxHeaderListSize = 1_048_576): array
    {
        $end = \strlen($block);
        $offset = 0;
        $headers = [];
        $headerListBytes = 0;
        $sawHeaderField = false;

        while ($offset < $end) {
            $first = \ord($block[$offset]);

            if (($first & 0x80) !== 0) {
                // 6.1 Indexed Header Field Representation (1xxxxxxx)
                $sawHeaderField = true;
                $index = self::decodeInt($block, $offset, $end, 7);
                if ($index === 0) {
                    throw new HpackException('Indexed header field with index 0');
                }
                [$name, $value] = $this->lookupIndex($index);
                $headerListBytes += \strlen($name) + \strlen($value) + 32;
                if ($headerListBytes > $maxHeaderListSize) {
                    throw new HpackException('Decoded header list exceeds SETTINGS_MAX_HEADER_LIST_SIZE');
                }
                $headers[] = [$name, $value];
            } elseif (($first & 0x40) !== 0) {
                // 6.2.1 Literal Header Field with Incremental Indexing (01xxxxxx)
                $sawHeaderField = true;
                $nameIdx = self::decodeInt($block, $offset, $end, 6);
                $name = $nameIdx > 0 ? $this->lookupIndex($nameIdx)[0] : self::decodeString($block, $offset, $end);
                $value = self::decodeString($block, $offset, $end);
                $this->insertDynamic($name, $value);
                $headerListBytes += \strlen($name) + \strlen($value) + 32;
                if ($headerListBytes > $maxHeaderListSize) {
                    throw new HpackException('Decoded header list exceeds SETTINGS_MAX_HEADER_LIST_SIZE');
                }
                $headers[] = [$name, $value];
            } elseif (($first & 0x20) !== 0) {
                // 6.3 Dynamic Table Size Update (001xxxxx) — MUST occur at start of header block
                if ($sawHeaderField) {
                    throw new HpackException('Dynamic table size update after header field');
                }
                $newSize = self::decodeInt($block, $offset, $end, 5);
                if ($newSize > $this->protocolMaxTableSize) {
                    throw new HpackException("Dynamic table size update ({$newSize}) exceeds protocol limit ({$this->protocolMaxTableSize})");
                }
                $this->maxTableSize = $newSize;
                $this->evictToSize($newSize);
            } else {
                // 6.2.2 Literal without Indexing (0000xxxx) or 6.2.3 Never Indexed (0001xxxx)
                $sawHeaderField = true;
                $nameIdx = self::decodeInt($block, $offset, $end, 4);
                $name = $nameIdx > 0 ? $this->lookupIndex($nameIdx)[0] : self::decodeString($block, $offset, $end);
                $value = self::decodeString($block, $offset, $end);
                $headerListBytes += \strlen($name) + \strlen($value) + 32;
                if ($headerListBytes > $maxHeaderListSize) {
                    throw new HpackException('Decoded header list exceeds SETTINGS_MAX_HEADER_LIST_SIZE');
                }
                $headers[] = [$name, $value];
            }
        }

        return $headers;
    }

    /**
     * RFC 7541 §5.1 Prefix Integer Encoder.
     */
    public static function encodeInt(int $value, int $prefixBits, int $firstByteMask): string
    {
        $maxPrefix = (1 << $prefixBits) - 1;
        if ($value < $maxPrefix) {
            return \chr($firstByteMask | $value);
        }
        $out = \chr($firstByteMask | $maxPrefix);
        $rem = $value - $maxPrefix;
        while ($rem >= 128) {
            $out .= \chr(($rem & 0x7f) | 0x80);
            $rem >>= 7;
        }
        $out .= \chr($rem);
        return $out;
    }

    /**
     * RFC 7541 §5.1 Prefix Integer Decoder.
     *
     * @throws HpackException
     */
    public static function decodeInt(string $buf, int &$offset, int $end, int $prefixBits): int
    {
        if ($offset >= $end) {
            throw new HpackException('Unexpected EOF decoding HPACK integer');
        }
        $maxPrefix = (1 << $prefixBits) - 1;
        $val = \ord($buf[$offset]) & $maxPrefix;
        $offset++;
        if ($val < $maxPrefix) {
            return $val;
        }
        $shift = 0;
        while (true) {
            if ($offset >= $end) {
                throw new HpackException('Truncated multi-byte HPACK integer');
            }
            if ($shift > 56) {
                throw new HpackException('HPACK integer overflow');
            }
            $b = \ord($buf[$offset]);
            $offset++;
            $val += ($b & 0x7f) << $shift;
            if (($b & 0x80) === 0) {
                return $val;
            }
            $shift += 7;
        }
    }

    public static function encodeString(string $str, bool $useHuffman = true): string
    {
        if ($useHuffman && $str !== '') {
            $huff = HpackHuffman::encode($str);
            if (\strlen($huff) < \strlen($str)) {
                return self::encodeInt(\strlen($huff), 7, 0x80) . $huff;
            }
        }
        return self::encodeInt(\strlen($str), 7, 0x00) . $str;
    }

    /**
     * @throws HpackException
     */
    public static function decodeString(string $buf, int &$offset, int $end): string
    {
        if ($offset >= $end) {
            throw new HpackException('Unexpected EOF decoding HPACK string');
        }
        $isHuffman = (\ord($buf[$offset]) & 0x80) !== 0;
        $len = self::decodeInt($buf, $offset, $end, 7);
        if ($len < 0 || $offset + $len > $end) {
            throw new HpackException('Truncated HPACK string literal');
        }
        $raw = \substr($buf, $offset, $len);
        $offset += $len;
        return $isHuffman ? HpackHuffman::decode($raw) : $raw;
    }

    /**
     * @return array{0: string, 1: string}
     * @throws HpackException
     */
    private function lookupIndex(int $index): array
    {
        if ($index <= self::STATIC_TABLE_COUNT) {
            $entry = self::STATIC_TABLE[$index] ?? null;
            if ($entry === null) {
                throw new HpackException("Invalid static table index {$index}");
            }
            return $entry;
        }
        $dynOffset = $index - self::STATIC_TABLE_COUNT - 1;
        $dynEntry = $this->dynamicTable[$dynOffset] ?? null;
        if ($dynEntry === null) {
            throw new HpackException("Out-of-bounds dynamic table index {$index}");
        }
        return [$dynEntry[0], $dynEntry[1]];
    }

    private function insertDynamic(string $name, string $value): void
    {
        $entrySize = \strlen($name) + \strlen($value) + 32;
        if ($entrySize > $this->maxTableSize) {
            $this->dynamicTable = [];
            $this->dynamicSize = 0;
            return;
        }
        $this->evictToSize($this->maxTableSize - $entrySize);
        \array_unshift($this->dynamicTable, [$name, $value, $entrySize]);
        $this->dynamicSize += $entrySize;
    }

    private function evictToSize(int $targetMaxSize): void
    {
        while ($this->dynamicSize > $targetMaxSize && $this->dynamicTable !== []) {
            $evicted = \array_pop($this->dynamicTable);
            $this->dynamicSize -= $evicted[2];
        }
        if ($this->dynamicTable === []) {
            $this->dynamicSize = 0;
        }
    }

    private static function initStaticLookups(): void
    {
        if (self::$staticExactMap !== null) {
            return;
        }
        $exact = [];
        $names = [];
        foreach (self::STATIC_TABLE as $idx => [$name, $val]) {
            $exact[$name . "\x00" . $val] ??= $idx;
            $names[$name] ??= $idx;
        }
        self::$staticExactMap = $exact;
        self::$staticNameMap = $names;
    }
}
