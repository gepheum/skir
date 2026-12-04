<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Formats PHP values (stdClass for JSON objects, list for JSON arrays, scalars)
 * into Skir dense (compact) or readable (2-space indented) JSON strings.
 */
final class JsonFormatter
{
    public static function format(mixed $val, bool $pretty = false, int $indentLevel = 0): string
    {
        if ($val === null) {
            return 'null';
        }
        if (\is_bool($val)) {
            return $val ? 'true' : 'false';
        }
        if (\is_int($val)) {
            return (string) $val;
        }
        if (\is_float($val)) {
            if (\is_nan($val)) {
                return '"NaN"';
            }
            if (\is_infinite($val)) {
                return $val > 0 ? '"Infinity"' : '"-Infinity"';
            }
            if ($val == 0.0) {
                return '0';
            }
            $s = \json_encode($val);
            if ($s === false) {
                return '0';
            }
            if (\str_ends_with($s, '.0') && \strpbrk($s, 'eE') === false) {
                return \substr($s, 0, -2);
            }
            return $s;
        }
        if (\is_string($val)) {
            $s = \json_encode($val, \JSON_UNESCAPED_UNICODE | \JSON_UNESCAPED_SLASHES);
            if ($s === false) {
                // Fallback if string has invalid UTF-8 bytes
                $scrubbed = BinaryCodec::scrubUtf8($val);
                $s = \json_encode($scrubbed, \JSON_UNESCAPED_UNICODE | \JSON_UNESCAPED_SLASHES);
            }
            return $s !== false ? $s : '""';
        }
        if ($val instanceof \stdClass) {
            $props = \get_object_vars($val);
            return self::formatObject($props, $pretty, $indentLevel);
        }
        if (\is_array($val)) {
            if ($val === []) {
                return '[]';
            }
            if (\array_is_list($val)) {
                return self::formatList($val, $pretty, $indentLevel);
            }
            /** @var array<string, mixed> $val */
            return self::formatObject($val, $pretty, $indentLevel);
        }
        return 'null';
    }

    /**
     * @param list<mixed> $list
     */
    private static function formatList(array $list, bool $pretty, int $indentLevel): string
    {
        if ($list === []) {
            return '[]';
        }
        if (!$pretty) {
            $parts = [];
            foreach ($list as $item) {
                $parts[] = self::format($item, false, 0);
            }
            return '[' . \implode(',', $parts) . ']';
        }
        $childIndent = \str_repeat('  ', $indentLevel + 1);
        $closeIndent = \str_repeat('  ', $indentLevel);
        $parts = [];
        foreach ($list as $item) {
            $parts[] = $childIndent . self::format($item, true, $indentLevel + 1);
        }
        return "[\n" . \implode(",\n", $parts) . "\n" . $closeIndent . ']';
    }

    /**
     * @param array<string, mixed> $obj
     */
    private static function formatObject(array $obj, bool $pretty, int $indentLevel): string
    {
        if ($obj === []) {
            return '{}';
        }
        if (!$pretty) {
            $parts = [];
            foreach ($obj as $k => $v) {
                $keyJson = self::format((string) $k, false, 0);
                $valJson = self::format($v, false, 0);
                $parts[] = $keyJson . ':' . $valJson;
            }
            return '{' . \implode(',', $parts) . '}';
        }
        $childIndent = \str_repeat('  ', $indentLevel + 1);
        $closeIndent = \str_repeat('  ', $indentLevel);
        $parts = [];
        foreach ($obj as $k => $v) {
            $keyJson = self::format((string) $k, false, 0);
            $valJson = self::format($v, true, $indentLevel + 1);
            $parts[] = $childIndent . $keyJson . ': ' . $valJson;
        }
        return "{\n" . \implode(",\n", $parts) . "\n" . $closeIndent . '}';
    }
}
