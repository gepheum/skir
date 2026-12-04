<?php

declare(strict_types=1);

namespace SkirClient\Internal;

/**
 * @internal
 */
final readonly class FieldOrVariantDescriptor
{
    private function __construct(
        private string $name,
        private int $number,
        private ?TypeSignature $type = null,
        private string $doc = '',
    ) {}

    public static function structField(
        string $name,
        int $number,
        TypeSignature $type,
        string $doc = '',
    ): self {
        return new self($name, $number, $type, $doc);
    }

    public static function constantVariant(
        string $name,
        int $number,
        string $doc = '',
    ): self {
        return new self($name, $number, null, $doc);
    }

    public static function wrapperVariant(
        string $name,
        int $number,
        TypeSignature $type,
        string $doc = '',
    ): self {
        return new self($name, $number, $type, $doc);
    }

    /**
     * @return array<string, mixed>
     */
    public function toArray(): array
    {
        $res = [
            'name' => $this->name,
            'number' => $this->number,
        ];
        if ($this->type !== null) {
            $res['type'] = $this->type->toArray();
        }
        if ($this->doc !== '') {
            $res['doc'] = $this->doc;
        }
        return $res;
    }

    /**
     * @param array<string, mixed> $arr
     */
    public static function fromArray(array $arr, bool $requireType): self
    {
        $name = $arr['name'] ?? null;
        $number = $arr['number'] ?? null;
        if (!\is_string($name) || !\is_int($number)) {
            throw new \InvalidArgumentException('Invalid FieldOrVariantDescriptor');
        }
        $type = null;
        if (isset($arr['type'])) {
            if (!\is_array($arr['type'])) {
                throw new \InvalidArgumentException('Invalid type in FieldOrVariantDescriptor');
            }
            /** @var array<string, mixed> $typeArr */
            $typeArr = $arr['type'];
            $type = TypeSignature::fromArray($typeArr);
        } elseif ($requireType) {
            throw new \InvalidArgumentException('Struct field descriptor missing type');
        }
        $doc = isset($arr['doc']) && \is_string($arr['doc']) ? $arr['doc'] : '';
        return new self($name, $number, $type, $doc);
    }
}
