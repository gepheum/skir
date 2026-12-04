<?php

declare(strict_types=1);

namespace SkirClient\Internal;

/**
 * @internal
 */
final class BinaryReader
{
    private int $pos;
    private readonly int $len;

    public function __construct(
        private readonly string $data,
        int $pos = 0,
    ) {
        $this->pos = $pos;
        $this->len = \strlen($data);
    }

    public function position(): int
    {
        return $this->pos;
    }

    public function remaining(): int
    {
        return $this->len - $this->pos;
    }

    public function peekU8(): int
    {
        if ($this->pos >= $this->len) {
            throw new \InvalidArgumentException('Unexpected EOF in Skir binary stream');
        }
        return \ord($this->data[$this->pos]);
    }

    public function readU8(): int
    {
        if ($this->pos >= $this->len) {
            throw new \InvalidArgumentException('Unexpected EOF in Skir binary stream');
        }
        $b = \ord($this->data[$this->pos]);
        $this->pos += 1;
        return $b;
    }

    public function readBytes(int $count): string
    {
        if ($count < 0 || $this->pos + $count > $this->len) {
            throw new \InvalidArgumentException('Unexpected EOF in Skir binary stream');
        }
        $slice = \substr($this->data, $this->pos, $count);
        $this->pos += $count;
        return $slice;
    }

    public function advance(int $count): void
    {
        if ($count < 0 || $this->pos + $count > $this->len) {
            throw new \InvalidArgumentException('Unexpected EOF in Skir binary stream');
        }
        $this->pos += $count;
    }

    public function sliceFrom(int $startPos): string
    {
        return \substr($this->data, $startPos, $this->pos - $startPos);
    }
}
