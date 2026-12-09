<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Serializes and deserializes values of type T across dense JSON, readable JSON, and Skir binary wire format.
 *
 * Do NOT create custom implementations of this interface; only use serializers provided by Skir.
 *
 * @template T
 */
interface Serializer
{
    /**
     * @param T $value
     */
    public function toJson(mixed $value, bool $readable = false): mixed;

    /**
     * @param T $value
     */
    public function toJsonCode(mixed $value, bool $readable = false): string;

    /**
     * @return T
     */
    public function fromJson(mixed $json, bool $keepUnrecognizedValues = false): mixed;

    /**
     * @return T
     */
    public function fromJsonCode(string $jsonCode, bool $keepUnrecognizedValues = false, int $maxNestingDepth = -1): mixed;

    /**
     * @param T $value
     */
    public function toBytes(mixed $value): ByteString;

    /**
     * @return T
     */
    public function fromBytes(ByteString|string $bytes, bool $keepUnrecognizedValues = false, int $maxNestingDepth = -1): mixed;

    public function typeDescriptor(): TypeDescriptor;
}
