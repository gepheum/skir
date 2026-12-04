<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Serializes and deserializes values of type T across dense JSON, readable JSON, and Skir binary wire format.
 *
 * @template T
 */
final class Serializer
{
    private ?TypeDescriptor $cachedTypeDescriptor = null;

    /**
     * @param \Closure(): mixed $defaultFn
     * @param \Closure(T): bool $isDefaultFn
     * @param \Closure(T, bool): mixed $toJsonFn
     * @param \Closure(mixed, bool): T $fromJsonFn
     * @param \Closure(T, string&): void $encodeFn
     * @param \Closure(BinaryReader, bool): T $decodeFn
     * @param \Closure(): TypeSignature $typeSigFn
     * @param \Closure(array<string, true>&, list<RecordDescriptor>&): void $collectRecordsFn
     */
    public function __construct(
        private readonly \Closure $defaultFn,
        private readonly \Closure $isDefaultFn,
        private readonly \Closure $toJsonFn,
        private readonly \Closure $fromJsonFn,
        private readonly \Closure $encodeFn,
        private readonly \Closure $decodeFn,
        private readonly \Closure $typeSigFn,
        private readonly \Closure $collectRecordsFn,
    ) {}

    /**
     * @return T
     */
    public function defaultValue(): mixed
    {
        return ($this->defaultFn)();
    }

    /**
     * @param T $value
     */
    public function isDefault(mixed $value): bool
    {
        return ($this->isDefaultFn)($value);
    }

    /**
     * @param T $value
     */
    public function toJson(mixed $value, bool $readable = false): mixed
    {
        return ($this->toJsonFn)($value, $readable);
    }

    /**
     * @param T $value
     */
    public function toJsonCode(mixed $value, bool $readable = false): string
    {
        return JsonFormatter::format($this->toJson($value, $readable), pretty: $readable);
    }

    /**
     * @return T
     */
    public function fromJson(mixed $json, bool $keepUnrecognizedValues = false): mixed
    {
        return ($this->fromJsonFn)($json, $keepUnrecognizedValues);
    }

    /**
     * @return T
     */
    public function fromJsonCode(string $jsonCode, bool $keepUnrecognizedValues = false): mixed
    {
        try {
            $parsed = \json_decode($jsonCode, false, 512, \JSON_BIGINT_AS_STRING | \JSON_INVALID_UTF8_SUBSTITUTE | \JSON_THROW_ON_ERROR);
        } catch (\JsonException $e) {
            throw new \InvalidArgumentException('Invalid JSON: ' . $e->getMessage(), 0, $e);
        }
        return $this->fromJson($parsed, $keepUnrecognizedValues);
    }

    /**
     * @param T $value
     */
    public function encode(mixed $value, string &$buf): void
    {
        ($this->encodeFn)($value, $buf);
    }

    /**
     * @return T
     */
    public function decode(BinaryReader $reader, bool $keepUnrecognizedValues = false): mixed
    {
        return ($this->decodeFn)($reader, $keepUnrecognizedValues);
    }

    /**
     * @param T $value
     */
    public function toBytes(mixed $value): ByteString
    {
        $buf = 'skir';
        $this->encode($value, $buf);
        return ByteString::fromBytes($buf);
    }

    /**
     * @return T
     */
    public function fromBytes(ByteString|string $bytes, bool $keepUnrecognizedValues = false): mixed
    {
        $raw = $bytes instanceof ByteString ? $bytes->bytes : $bytes;
        if (\str_starts_with($raw, 'skir')) {
            $reader = new BinaryReader($raw, 4);
            $val = $this->decode($reader, $keepUnrecognizedValues);
            if ($reader->remaining() !== 0) {
                throw new \InvalidArgumentException('Trailing bytes after Skir binary value');
            }
            return $val;
        }
        return $this->fromJsonCode($raw, $keepUnrecognizedValues);
    }

    public function typeSignature(): TypeSignature
    {
        return ($this->typeSigFn)();
    }

    /**
     * @param array<string, true> $visited
     * @param list<RecordDescriptor> $records
     */
    public function collectRecords(array &$visited, array &$records): void
    {
        ($this->collectRecordsFn)($visited, $records);
    }

    public function typeDescriptor(): TypeDescriptor
    {
        if ($this->cachedTypeDescriptor !== null) {
            return $this->cachedTypeDescriptor;
        }
        /** @var array<string, true> $visited */
        $visited = [];
        /** @var list<RecordDescriptor> $records */
        $records = [];
        $this->collectRecords($visited, $records);
        return $this->cachedTypeDescriptor = new TypeDescriptor($this->typeSignature(), $records);
    }
}
