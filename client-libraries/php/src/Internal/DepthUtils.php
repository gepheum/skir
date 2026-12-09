<?php

declare(strict_types=1);

namespace SkirClient\Internal;

/**
 * @internal
 */
final class DepthUtils
{
    private function __construct() {}

    /**
     * Rejects JSON whose container nesting exceeds $maxNestingDepth, without recursive parsing.
     * Scalars have depth 0; arrays and objects add one level, even when empty.
     * This is a depth check, not a full JSON validator.
     */
    public static function expectJsonDepthWithinLimit(string $jsonCode, int $maxNestingDepth): void
    {
        if ($maxNestingDepth < 0) {
            throw new \InvalidArgumentException('maxNestingDepth must be non-negative');
        }
        $depth = 0;
        $inString = false;
        $escaped = false;
        $len = \strlen($jsonCode);
        for ($i = 0; $i < $len; $i++) {
            $ch = $jsonCode[$i];
            if ($inString) {
                if ($escaped) {
                    $escaped = false;
                } elseif ($ch === '\\') {
                    $escaped = true;
                } elseif ($ch === '"') {
                    $inString = false;
                }
            } else {
                if ($ch === '"') {
                    $inString = true;
                } elseif ($ch === '[' || $ch === '{') {
                    $depth++;
                    if ($depth > $maxNestingDepth) {
                        throw new \InvalidArgumentException("Maximum JSON nesting depth {$maxNestingDepth} exceeded");
                    }
                } elseif ($ch === ']' || $ch === '}') {
                    $depth--;
                    if ($depth < 0) {
                        throw new \InvalidArgumentException('Unmatched JSON closing delimiter');
                    }
                }
            }
        }
        if ($inString || $depth !== 0) {
            throw new \InvalidArgumentException('Unterminated JSON string or container');
        }
    }

    /**
     * Checks Skir binary data positioned after the "skir" prefix.
     * Leaves $bytes unchanged. Binary arrays and value-bearing enum wrappers add
     * one nesting level; scalar values have depth 0.
     */
    public static function expectBinaryDepthWithinLimit(string $bytes, int $maxNestingDepth, int $startPos = 0): void
    {
        if ($maxNestingDepth < 0) {
            throw new \InvalidArgumentException('maxNestingDepth must be non-negative');
        }
        $reader = new BinaryReader($bytes, $startPos);
        /** @var list<int> $remaining */
        $remaining = [1];
        while ($remaining !== []) {
            $topIdx = \count($remaining) - 1;
            if ($remaining[$topIdx] === 0) {
                \array_pop($remaining);
                continue;
            }
            $remaining[$topIdx]--;
            $wire = $reader->readU8();
            $children = 0;
            switch ($wire) {
                case 232:
                case 236:
                    $reader->advance(2);
                    break;
                case 233:
                case 237:
                case 240:
                    $reader->advance(4);
                    break;
                case 234:
                case 238:
                case 239:
                case 241:
                    $reader->advance(8);
                    break;
                case 235:
                    $reader->advance(1);
                    break;
                case 243:
                case 245:
                    $length = BinaryCodec::decodeNumber($reader);
                    if ($length < 0) {
                        throw new \InvalidArgumentException('Negative binary byte length');
                    }
                    $reader->advance($length);
                    break;
                case 247:
                case 251:
                case 252:
                case 253:
                case 254:
                    $children = 1;
                    break;
                case 248:
                    $children = 2;
                    break;
                case 249:
                    $children = 3;
                    break;
                case 250:
                    $count = BinaryCodec::decodeNumber($reader);
                    if ($count < 0) {
                        throw new \InvalidArgumentException('Negative binary element count');
                    }
                    $children = $count;
                    break;
            }
            if ($wire >= 246 && $wire <= 254 && \count($remaining) > $maxNestingDepth) {
                throw new \InvalidArgumentException("Maximum binary nesting depth {$maxNestingDepth} exceeded");
            }
            if ($children > 0) {
                $remaining[] = $children;
            }
        }
        if ($reader->remaining() !== 0) {
            throw new \InvalidArgumentException('Extra bytes after binary value');
        }
    }
}
