<?php

declare(strict_types=1);

namespace SkirClient\Internal;

/**
 * @internal
 */
final class JsonFormatter
{
    private const int FLAGS = \JSON_UNESCAPED_UNICODE | \JSON_UNESCAPED_SLASHES | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR;

    private function __construct() {}

    public static function format(mixed $val, bool $pretty = false): string
    {
        if (!$pretty) {
            return \json_encode($val, self::FLAGS);
        }
        $json = \json_encode($val, self::FLAGS | \JSON_PRETTY_PRINT);
        // PHP's JSON_PRETTY_PRINT uses 4-space indentation; halve leading spaces to 2-space indentation.
        // JSON strings never contain literal newlines, so leading spaces on lines are always structural.
        return (string) \preg_replace('/^((?:  )+)\\1/m', '$1', $json);
    }
}
