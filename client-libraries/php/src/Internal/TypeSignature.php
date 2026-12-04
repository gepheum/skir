<?php

declare(strict_types=1);

namespace SkirClient\Internal;

/**
 * @internal
 */
final readonly class TypeSignature
{
    private const string KIND_PRIMITIVE = 'primitive';
    private const string KIND_OPTIONAL = 'optional';
    private const string KIND_ARRAY = 'array';
    private const string KIND_RECORD = 'record';

    private function __construct(
        private string $kind,
        private string $strValue = '',
        private ?self $childType = null,
        private string $keyExtractor = '',
    ) {}

    public static function primitive(string $name): self
    {
        return new self(self::KIND_PRIMITIVE, strValue: $name);
    }

    public static function optional(self $inner): self
    {
        return new self(self::KIND_OPTIONAL, childType: $inner);
    }

    public static function array(self $item, string $keyExtractor = ''): self
    {
        return new self(self::KIND_ARRAY, childType: $item, keyExtractor: $keyExtractor);
    }

    public static function record(string $recordId): self
    {
        return new self(self::KIND_RECORD, strValue: $recordId);
    }

    /**
     * @return array<string, mixed>
     */
    public function toArray(): array
    {
        if ($this->kind === self::KIND_PRIMITIVE || $this->kind === self::KIND_RECORD) {
            return [
                'kind' => $this->kind,
                'value' => $this->strValue,
            ];
        }
        if ($this->kind === self::KIND_OPTIONAL) {
            \assert($this->childType !== null);
            return [
                'kind' => 'optional',
                'value' => $this->childType->toArray(),
            ];
        }
        \assert($this->childType !== null);
        $val = ['item' => $this->childType->toArray()];
        if ($this->keyExtractor !== '') {
            $val['key_extractor'] = $this->keyExtractor;
        }
        return [
            'kind' => 'array',
            'value' => $val,
        ];
    }

    /**
     * @param array<string, mixed> $arr
     */
    public static function fromArray(array $arr): self
    {
        $kind = $arr['kind'] ?? null;
        $val = $arr['value'] ?? null;
        if (!\is_string($kind)) {
            throw new \InvalidArgumentException('TypeSignature missing kind');
        }
        if ($kind === self::KIND_PRIMITIVE) {
            if (!\is_string($val)) {
                throw new \InvalidArgumentException('Primitive TypeSignature value must be string');
            }
            return self::primitive($val);
        }
        if ($kind === self::KIND_RECORD) {
            if (!\is_string($val)) {
                throw new \InvalidArgumentException('Record TypeSignature value must be string');
            }
            return self::record($val);
        }
        if ($kind === self::KIND_OPTIONAL) {
            if (!\is_array($val)) {
                throw new \InvalidArgumentException('Optional TypeSignature value must be object');
            }
            /** @var array<string, mixed> $val */
            return self::optional(self::fromArray($val));
        }
        if ($kind === self::KIND_ARRAY) {
            if (!\is_array($val) || !isset($val['item']) || !\is_array($val['item'])) {
                throw new \InvalidArgumentException('Array TypeSignature value must contain item');
            }
            /** @var array<string, mixed> $itemArr */
            $itemArr = $val['item'];
            $ke = isset($val['key_extractor']) && \is_string($val['key_extractor'])
                ? $val['key_extractor']
                : '';
            return self::array(self::fromArray($itemArr), $ke);
        }
        throw new \InvalidArgumentException("Unknown TypeSignature kind: {$kind}");
    }
}
