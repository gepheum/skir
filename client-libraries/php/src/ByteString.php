<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Immutable byte sequence.
 */
final class ByteString implements \Stringable
{
    private static ?self $empty = null;

    public readonly string $bytes;

    public function __construct(string $bytes = '')
    {
        $this->bytes = $bytes;
    }

    public static function empty(): self
    {
        return self::$empty ??= new self('');
    }

    public static function fromBytes(string $bytes): self
    {
        if ($bytes === '') {
            return self::empty();
        }
        return new self($bytes);
    }

    public static function fromHex(string $hex): self
    {
        if ($hex === '') {
            return self::empty();
        }
        $decoded = @\hex2bin($hex);
        if ($decoded === false) {
            throw new \InvalidArgumentException("Invalid hex string: {$hex}");
        }
        return self::fromBytes($decoded);
    }

    public static function fromBase64(string $b64): self
    {
        if ($b64 === '') {
            return self::empty();
        }
        $decoded = \base64_decode($b64, true);
        if ($decoded === false) {
            throw new \InvalidArgumentException("Invalid base64 string: {$b64}");
        }
        return self::fromBytes($decoded);
    }

    public function length(): int
    {
        return \strlen($this->bytes);
    }

    public function isEmpty(): bool
    {
        return $this->bytes === '';
    }

    public function toBytes(): string
    {
        return $this->bytes;
    }

    public function toHex(): string
    {
        return \bin2hex($this->bytes);
    }

    public function toBase16(): string
    {
        return $this->toHex();
    }

    public static function fromBase16(string $hex): self
    {
        return self::fromHex($hex);
    }

    public function equals(self $other): bool
    {
        return $this->bytes === $other->bytes;
    }

    public function toBase64(): string
    {
        return \base64_encode($this->bytes);
    }

    public function slice(int $start, ?int $end = null): self
    {
        $len = \strlen($this->bytes);
        $s = \max(0, \min($len, $start));
        $e = $end === null ? $len : \max($s, \min($len, $end));
        return self::fromBytes(\substr($this->bytes, $s, $e - $s));
    }

    public function __toString(): string
    {
        return 'hex:' . $this->toHex();
    }
}
