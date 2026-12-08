<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\Timestamp;

/**
 * `skir-timeout` header parsing, formatting, and deadline resolution helpers.
 *
 * @internal
 */
final class Timeout
{
    private function __construct() {}

    public static function nowEpochMillis(): int
    {
        return (int) \round(\microtime(true) * 1000.0);
    }

    public static function deadlineToEpochMillis(\DateTimeInterface|Timestamp|float|int $deadline): int
    {
        if ($deadline instanceof Timestamp) {
            return $deadline->unixMillis;
        }
        if ($deadline instanceof \DateTimeInterface) {
            return Timestamp::fromDateTime($deadline)->unixMillis;
        }
        // In PHP API, float/int deadline is Unix epoch seconds (matching microtime(true) and timeoutSecs),
        // unless clearly already in epoch milliseconds (> 100_000_000_000).
        if (\is_int($deadline) && $deadline > 100_000_000_000) {
            return $deadline;
        }
        if (\is_float($deadline) && $deadline > 100_000_000_000.0) {
            return (int) \round($deadline);
        }
        return (int) \round(((float) $deadline) * 1000.0);
    }

    /**
     * Formats a timeout duration in milliseconds into the compact wire format used
     * by `skir-timeout` (up to 8 ASCII digits followed by `n`, `u`, `m`, `S`, `M`, or `H`).
     */
    public static function formatTimeoutHeaderMs(int $timeoutMs): string
    {
        $clampedMs = \max(1, $timeoutMs);
        if ($clampedMs < 100_000_000) {
            return "{$clampedMs}m";
        }
        $seconds = (int) \ceil($clampedMs / 1000.0);
        if ($seconds < 100_000_000) {
            return "{$seconds}S";
        }
        $minutes = (int) \ceil($seconds / 60.0);
        if ($minutes < 100_000_000) {
            return "{$minutes}M";
        }
        $hours = \min(99_999_999, (int) \ceil($minutes / 60.0));
        return "{$hours}H";
    }

    /**
     * Parses a `skir-timeout` (or `grpc-timeout`) wire header value into milliseconds, or `null` if invalid.
     */
    public static function parseTimeoutHeaderMs(?string $raw): ?int
    {
        if ($raw === null || $raw === '') {
            return null;
        }
        if (\preg_match('/^([0-9]{1,8})([HMSmun])$/', \trim($raw), $m) !== 1) {
            return null;
        }
        $val = (int) $m[1];
        return match ($m[2]) {
            'H' => $val * 3_600_000,
            'M' => $val * 60_000,
            'S' => $val * 1_000,
            'm' => $val,
            'u' => \max(1, (int) \ceil($val / 1_000.0)),
            default => \max(1, (int) \ceil($val / 1_000_000.0)),
        };
    }

    public static function resolveEffectiveDeadlineMs(
        ?float $timeoutSecs,
        \DateTimeInterface|Timestamp|float|int|null $deadline,
        ?int $parentDeadlineEpochMs,
    ): ?int {
        $result = $parentDeadlineEpochMs;
        if ($deadline !== null) {
            $d = self::deadlineToEpochMillis($deadline);
            $result = $result === null ? $d : \min($result, $d);
        }
        if ($timeoutSecs !== null) {
            $d = self::nowEpochMillis() + (int) \round($timeoutSecs * 1000.0);
            $result = $result === null ? $d : \min($result, $d);
        }
        return $result;
    }
}
