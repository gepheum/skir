<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Immutable timestamp with millisecond precision, clamped to
 * [-8_640_000_000_000_000, +8_640_000_000_000_000] milliseconds from the Unix epoch.
 */
final class Timestamp implements \Stringable
{
    private const int MIN_UNIX_MILLIS = -8_640_000_000_000_000;
    private const int MAX_UNIX_MILLIS = 8_640_000_000_000_000;

    private static ?self $epoch = null;

    public readonly int $unixMillis;

    private function __construct(int $unixMillis)
    {
        if ($unixMillis < self::MIN_UNIX_MILLIS) {
            $this->unixMillis = self::MIN_UNIX_MILLIS;
        } elseif ($unixMillis > self::MAX_UNIX_MILLIS) {
            $this->unixMillis = self::MAX_UNIX_MILLIS;
        } else {
            $this->unixMillis = $unixMillis;
        }
    }

    public static function unixEpoch(): self
    {
        return self::$epoch ??= new self(0);
    }

    public static function fromUnixMillis(int $unixMillis): self
    {
        if ($unixMillis === 0) {
            return self::unixEpoch();
        }
        return new self($unixMillis);
    }

    public static function fromUnixSeconds(int|float $unixSeconds): self
    {
        if (\is_float($unixSeconds) && !\is_finite($unixSeconds)) {
            return self::unixEpoch();
        }
        return self::fromUnixMillis((int) \round($unixSeconds * 1000.0));
    }

    public static function now(): self
    {
        return self::fromUnixMillis((int) \round(\microtime(true) * 1000.0));
    }

    public static function fromDateTime(\DateTimeInterface $dt): self
    {
        $sec = (int) $dt->format('U');
        $millis = (int) $dt->format('v');
        return self::fromUnixMillis($sec * 1000 + $millis);
    }

    public function toUnixSeconds(): float
    {
        return $this->unixMillis / 1000.0;
    }

    public function toIso8601(): string
    {
        $ms = $this->unixMillis;
        $days = \intdiv($ms, 86_400_000);
        $remMs = $ms % 86_400_000;
        if ($remMs < 0) {
            $days -= 1;
            $remMs += 86_400_000;
        }

        $hours = \intdiv($remMs, 3_600_000);
        $remMs %= 3_600_000;
        $minutes = \intdiv($remMs, 60_000);
        $remMs %= 60_000;
        $seconds = \intdiv($remMs, 1000);
        $millis = $remMs % 1000;

        // Howard Hinnant's civil_from_days algorithm
        $z = $days + 719468;
        $era = \intdiv($z >= 0 ? $z : $z - 146096, 146097);
        $doe = $z - $era * 146097;
        $yoe = \intdiv($doe - \intdiv($doe, 1460) + \intdiv($doe, 36524) - \intdiv($doe, 146096), 365);
        $y = $yoe + $era * 400;
        $doy = $doe - (365 * $yoe + \intdiv($yoe, 4) - \intdiv($yoe, 100));
        $mp = \intdiv(5 * $doy + 2, 153);
        $d = $doy - \intdiv(153 * $mp + 2, 5) + 1;
        $m = $mp + ($mp < 10 ? 3 : -9);
        if ($m <= 2) {
            $y += 1;
        }

        if ($y < 0) {
            $yearStr = \sprintf('-%04d', -$y);
        } elseif ($y > 9999) {
            $yearStr = \sprintf('+%d', $y);
        } else {
            $yearStr = \sprintf('%04d', $y);
        }

        return \sprintf(
            '%s-%02d-%02dT%02d:%02d:%02d.%03dZ',
            $yearStr,
            $m,
            $d,
            $hours,
            $minutes,
            $seconds,
            $millis,
        );
    }

    public function equals(self $other): bool
    {
        return $this->unixMillis === $other->unixMillis;
    }

    public function __toString(): string
    {
        return $this->toIso8601();
    }
}
