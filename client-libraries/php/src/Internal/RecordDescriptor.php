<?php

declare(strict_types=1);

namespace SkirClient\Internal;

/**
 * @internal
 */
final readonly class RecordDescriptor
{
    /**
     * @param list<FieldOrVariantDescriptor> $entries
     * @param list<int> $removedNumbers
     */
    public function __construct(
        private bool $isEnum,
        private string $id,
        private string $doc,
        private array $entries,
        private array $removedNumbers = [],
    ) {}

    /**
     * @return array<string, mixed>
     */
    public function toArray(): array
    {
        $res = [
            'kind' => $this->isEnum ? 'enum' : 'struct',
            'id' => $this->id,
        ];
        if ($this->doc !== '') {
            $res['doc'] = $this->doc;
        }
        $entryList = [];
        foreach ($this->entries as $entry) {
            $entryList[] = $entry->toArray();
        }
        $res[$this->isEnum ? 'variants' : 'fields'] = $entryList;
        if ($this->removedNumbers !== []) {
            $res['removed_numbers'] = $this->removedNumbers;
        }
        return $res;
    }

    /**
     * @param array<string, mixed> $arr
     */
    public static function fromArray(array $arr): self
    {
        $kind = $arr['kind'] ?? null;
        $id = $arr['id'] ?? null;
        if (!\is_string($kind) || !\is_string($id)) {
            throw new \InvalidArgumentException('Invalid RecordDescriptor');
        }
        $doc = isset($arr['doc']) && \is_string($arr['doc']) ? $arr['doc'] : '';
        $removed = [];
        if (isset($arr['removed_numbers'])) {
            if (!\is_array($arr['removed_numbers'])) {
                throw new \InvalidArgumentException('removed_numbers must be array');
            }
            foreach ($arr['removed_numbers'] as $num) {
                if (!\is_int($num)) {
                    throw new \InvalidArgumentException('removed_number must be int');
                }
                $removed[] = $num;
            }
        }
        $entries = [];
        if ($kind === 'struct') {
            $fields = $arr['fields'] ?? null;
            if (!\is_array($fields)) {
                throw new \InvalidArgumentException('Struct RecordDescriptor missing fields');
            }
            foreach ($fields as $f) {
                if (!\is_array($f)) {
                    throw new \InvalidArgumentException('Invalid struct field');
                }
                /** @var array<string, mixed> $f */
                $entries[] = FieldOrVariantDescriptor::fromArray($f, true);
            }
            return new self(false, $id, $doc, $entries, $removed);
        }
        if ($kind === 'enum') {
            $variants = $arr['variants'] ?? null;
            if (!\is_array($variants)) {
                throw new \InvalidArgumentException('Enum RecordDescriptor missing variants');
            }
            foreach ($variants as $v) {
                if (!\is_array($v)) {
                    throw new \InvalidArgumentException('Invalid enum variant');
                }
                /** @var array<string, mixed> $v */
                $entries[] = FieldOrVariantDescriptor::fromArray($v, false);
            }
            return new self(true, $id, $doc, $entries, $removed);
        }
        throw new \InvalidArgumentException("Unknown record kind: {$kind}");
    }
}
