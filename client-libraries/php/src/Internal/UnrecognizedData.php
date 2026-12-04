<?php

declare(strict_types=1);

namespace SkirClient\Internal;

/**
 * Stores unrecognized trailing fields of a struct or an unrecognized enum variant
 * so it can be re-serialized without data loss when keepUnrecognizedValues is true.
 *
 * @internal
 */
final readonly class UnrecognizedData
{
    private const int FORMAT_NONE = 0;
    public const int FORMAT_DENSE_JSON = 1;
    public const int FORMAT_BYTES = 2;

    /**
     * @param list<mixed> $jsonTail
     */
    private function __construct(
        public int $format = self::FORMAT_NONE,
        public int $totalSlots = 0,
        public array $jsonTail = [],
        public mixed $jsonVariant = null,
        public string $rawBytes = '',
    ) {}

    public static function none(): self
    {
        static $none = null;
        return $none ??= new self();
    }

    /**
     * @param list<mixed> $jsonTail
     */
    public static function fromDenseJsonTail(int $totalSlots, array $jsonTail): self
    {
        return new self(
            format: self::FORMAT_DENSE_JSON,
            totalSlots: $totalSlots,
            jsonTail: $jsonTail,
        );
    }

    public static function fromDenseJsonVariant(mixed $jsonVariant): self
    {
        return new self(
            format: self::FORMAT_DENSE_JSON,
            jsonVariant: $jsonVariant,
        );
    }

    public static function fromBytesTail(int $totalSlots, string $rawBytes): self
    {
        return new self(
            format: self::FORMAT_BYTES,
            totalSlots: $totalSlots,
            rawBytes: $rawBytes,
        );
    }

    public static function fromBytesVariant(string $rawBytes): self
    {
        return new self(
            format: self::FORMAT_BYTES,
            rawBytes: $rawBytes,
        );
    }

    public function isPresent(): bool
    {
        return $this->format !== self::FORMAT_NONE;
    }
}
