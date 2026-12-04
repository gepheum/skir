<?php

declare(strict_types=1);

namespace SkirClient\Internal;

use SkirClient\Serializer;

/**
 * Runtime serializer implementation for generated Skir structs.
 *
 * @template T of object
 * @internal
 */
final class StructSerializer
{
    /**
     * @var list<array{
     *   name: string,
     *   number: int,
     *   serializer: SerializerImpl<mixed>,
     *   doc: string,
     *   getter: \Closure(T): mixed,
     *   isHardRecursive: bool
     * }>
     */
    private array $fields = [];

    /**
     * @var array<int, array{
     *   name: string,
     *   number: int,
     *   serializer: SerializerImpl<mixed>,
     *   doc: string,
     *   getter: \Closure(T): mixed,
     *   isHardRecursive: bool
     * }>
     */
    private array $fieldsBySlot = [];

    /**
     * Fields sorted by slot number ascending (for deterministic readable JSON output).
     *
     * @var list<array{
     *   name: string,
     *   number: int,
     *   serializer: SerializerImpl<mixed>,
     *   doc: string,
     *   getter: \Closure(T): mixed,
     *   isHardRecursive: bool
     * }>
     */
    private array $fieldsAsc = [];

    /**
     * Fields sorted by slot number descending (for fast active-slot scan).
     *
     * @var list<array{
     *   name: string,
     *   number: int,
     *   serializer: SerializerImpl<mixed>,
     *   doc: string,
     *   getter: \Closure(T): mixed,
     *   isHardRecursive: bool
     * }>
     */
    private array $fieldsDesc = [];

    /** @var list<int> */
    private readonly array $removedNumbers;

    private int $numSlots = 0;

    /** @var ?array<int, mixed> */
    private ?array $defaultSlots = null;

    /**
     * @param \Closure(): T $defaultFn
     * @param \Closure(T): UnrecognizedData $getUnrecognizedFn
     * @param \Closure(array<int, mixed>, UnrecognizedData): T $constructFn
     * @param list<int> $removedNumbers
     */
    public function __construct(
        private readonly string $recordId,
        private readonly string $doc,
        private readonly \Closure $defaultFn,
        private readonly \Closure $getUnrecognizedFn,
        private readonly \Closure $constructFn,
        array $removedNumbers = [],
    ) {
        $this->removedNumbers = $removedNumbers;
    }

    /**
     * @template V
     * @param Serializer<V> $serializer
     * @param \Closure(T): (V|null) $getter
     */
    public function addField(
        string $name,
        int $number,
        Serializer $serializer,
        string $doc,
        \Closure $getter,
        bool $isHardRecursive = false,
    ): void {
        /** @var SerializerImpl<mixed> $erasedSer */
        $erasedSer = SerializerImpl::of($serializer);
        /** @var \Closure(T): mixed $erasedGetter */
        $erasedGetter = $getter;
        $entry = [
            'name' => $name,
            'number' => $number,
            'serializer' => $erasedSer,
            'doc' => $doc,
            'getter' => $erasedGetter,
            'isHardRecursive' => $isHardRecursive,
        ];
        $this->fields[] = $entry;
        $this->fieldsBySlot[$number] = $entry;
    }

    public function finalize(): void
    {
        $maxSlot = -1;
        foreach ($this->fields as $f) {
            if ($f['number'] > $maxSlot) {
                $maxSlot = $f['number'];
            }
        }
        foreach ($this->removedNumbers as $rem) {
            if ($rem > $maxSlot) {
                $maxSlot = $rem;
            }
        }
        $this->numSlots = $maxSlot + 1;

        $sortedAsc = $this->fields;
        \usort($sortedAsc, static fn(array $a, array $b): int => $a['number'] <=> $b['number']);
        $this->fieldsAsc = $sortedAsc;
        $this->fieldsDesc = \array_reverse($sortedAsc);
    }

    /**
     * @return Serializer<T>
     */
    public function toSerializer(): Serializer
    {
        /** @var SerializerImpl<T> */
        return new SerializerImpl(
            defaultFn: $this->defaultFn,
            isDefaultFn: $this->isDefault(...),
            toJsonFn: $this->toJson(...),
            fromJsonFn: $this->fromJson(...),
            encodeFn: $this->encode(...),
            decodeFn: $this->decode(...),
            typeSigFn: fn(): TypeSignature => TypeSignature::record($this->recordId),
            collectRecordsFn: $this->collectRecords(...),
        );
    }

    /**
     * @param T $v
     */
    private function activeSlots(object $v): int
    {
        foreach ($this->fieldsDesc as $f) {
            $val = ($f['getter'])($v);
            if ($f['isHardRecursive']) {
                if ($val !== null) {
                    return $f['number'] + 1;
                }
            } elseif (!$f['serializer']->isDefaultValue($val)) {
                return $f['number'] + 1;
            }
        }
        return 0;
    }

    /**
     * @param T $v
     */
    private function isDefault(object $v): bool
    {
        $unrec = ($this->getUnrecognizedFn)($v);
        return !$unrec->isPresent() && $this->activeSlots($v) === 0;
    }

    /**
     * @return array<int, mixed>
     */
    private function getDefaultSlots(): array
    {
        if ($this->defaultSlots !== null) {
            return $this->defaultSlots;
        }
        $slots = [];
        foreach ($this->fields as $f) {
            $slots[$f['number']] = $f['isHardRecursive'] ? null : $f['serializer']->defaultValue();
        }
        return $this->defaultSlots = $slots;
    }

    /**
     * @param T $v
     */
    private function toJson(object $v, bool $readable): mixed
    {
        if ($readable) {
            $obj = new \stdClass();
            foreach ($this->fieldsAsc as $f) {
                $val = ($f['getter'])($v);
                if ($f['isHardRecursive']) {
                    if ($val !== null) {
                        $obj->{$f['name']} = $f['serializer']->toJson($val, true);
                    }
                } elseif (!$f['serializer']->isDefaultValue($val)) {
                    $obj->{$f['name']} = $f['serializer']->toJson($val, true);
                }
            }
            return $obj;
        }

        $unrec = ($this->getUnrecognizedFn)($v);
        $hasUnrec = $unrec->format === UnrecognizedData::FORMAT_DENSE_JSON && $unrec->jsonTail !== [];
        $slots = $hasUnrec ? $this->numSlots : $this->activeSlots($v);
        $arr = [];
        for ($slot = 0; $slot < $slots; $slot++) {
            $f = $this->fieldsBySlot[$slot] ?? null;
            if ($f !== null) {
                $val = ($f['getter'])($v);
                if ($f['isHardRecursive']) {
                    $arr[] = $val === null ? [] : $f['serializer']->toJson($val, false);
                } else {
                    $arr[] = $f['serializer']->toJson($val, false);
                }
            } else {
                $arr[] = 0;
            }
        }
        if ($hasUnrec) {
            foreach ($unrec->jsonTail as $tailItem) {
                $arr[] = $tailItem;
            }
        }
        return $arr;
    }

    /**
     * @return T
     */
    private function fromJson(mixed $j, bool $keep): object
    {
        $slots = $this->getDefaultSlots();
        $unrec = UnrecognizedData::none();

        if (\is_array($j) && \array_is_list($j)) {
            $n = \count($j);
            foreach ($this->fields as $f) {
                $num = $f['number'];
                if ($num < $n && \array_key_exists($num, $j)) {
                    $slots[$num] = $f['serializer']->fromJson($j[$num], $keep);
                }
            }
            if ($keep && $n > $this->numSlots) {
                $tail = \array_slice($j, $this->numSlots);
                $unrec = UnrecognizedData::fromDenseJsonTail($n, $tail);
            }
        } elseif ($j instanceof \stdClass) {
            foreach ($this->fields as $f) {
                $name = $f['name'];
                if (\property_exists($j, $name)) {
                    $slots[$f['number']] = $f['serializer']->fromJson($j->{$name}, $keep);
                }
            }
        } elseif (\is_array($j)) {
            foreach ($this->fields as $f) {
                $name = $f['name'];
                if (\array_key_exists($name, $j)) {
                    $slots[$f['number']] = $f['serializer']->fromJson($j[$name], $keep);
                }
            }
        }

        return ($this->constructFn)($slots, $unrec);
    }

    /**
     * @param T $v
     */
    private function encode(object $v, string &$buf): void
    {
        $unrec = ($this->getUnrecognizedFn)($v);
        $hasUnrec = $unrec->format === UnrecognizedData::FORMAT_BYTES && $unrec->rawBytes !== '';
        $totalSlots = $hasUnrec ? $unrec->totalSlots : $this->activeSlots($v);
        $knownSlots = $hasUnrec ? $this->numSlots : $totalSlots;

        if ($totalSlots <= 0) {
            $buf .= "\xF6";
        } elseif ($totalSlots === 1) {
            $buf .= "\xF7";
        } elseif ($totalSlots === 2) {
            $buf .= "\xF8";
        } elseif ($totalSlots === 3) {
            $buf .= "\xF9";
        } else {
            $buf .= "\xFA";
            BinaryCodec::encodeLength($totalSlots, $buf);
        }

        for ($slot = 0; $slot < $knownSlots; $slot++) {
            $f = $this->fieldsBySlot[$slot] ?? null;
            if ($f !== null) {
                $val = ($f['getter'])($v);
                if ($f['isHardRecursive'] && $val === null) {
                    $buf .= "\xF6";
                } else {
                    $f['serializer']->encode($val, $buf);
                }
            } else {
                $buf .= "\x00";
            }
        }

        if ($hasUnrec) {
            $buf .= $unrec->rawBytes;
        }
    }

    /**
     * @return T
     */
    private function decode(BinaryReader $r, bool $keep): object
    {
        $wire = $r->readU8();
        if ($wire === 0 || $wire === 246) {
            return ($this->defaultFn)();
        }
        if ($wire >= 247 && $wire <= 249) {
            $slotCount = $wire - 246;
        } elseif ($wire === 250) {
            $slotCount = BinaryCodec::decodeNumber($r);
        } else {
            throw new \InvalidArgumentException("Expected struct wire; got {$wire}");
        }
        if ($slotCount < 0 || $slotCount > $r->remaining()) {
            throw new \InvalidArgumentException("Invalid struct slot count: {$slotCount}");
        }

        $slots = $this->getDefaultSlots();
        $knownLimit = \min($slotCount, $this->numSlots);
        for ($slot = 0; $slot < $knownLimit; $slot++) {
            $f = $this->fieldsBySlot[$slot] ?? null;
            if ($f !== null) {
                $slots[$slot] = $f['serializer']->decode($r, $keep);
            } else {
                BinaryCodec::skipValue($r);
            }
        }

        $unrec = UnrecognizedData::none();
        if ($slotCount > $this->numSlots) {
            $startPos = $r->position();
            for ($i = $this->numSlots; $i < $slotCount; $i++) {
                BinaryCodec::skipValue($r);
            }
            if ($keep) {
                $unrec = UnrecognizedData::fromBytesTail($slotCount, $r->sliceFrom($startPos));
            }
        }

        return ($this->constructFn)($slots, $unrec);
    }

    /**
     * @param array<string, true> $visited
     * @param list<RecordDescriptor> $records
     */
    private function collectRecords(array &$visited, array &$records): void
    {
        if (isset($visited[$this->recordId])) {
            return;
        }
        $visited[$this->recordId] = true;
        $entries = [];
        foreach ($this->fields as $f) {
            $entries[] = FieldOrVariantDescriptor::structField(
                $f['name'],
                $f['number'],
                $f['serializer']->typeSignature(),
                $f['doc'],
            );
        }
        $records[] = new RecordDescriptor(
            false,
            $this->recordId,
            $this->doc,
            $entries,
            $this->removedNumbers,
        );
        foreach ($this->fields as $f) {
            $f['serializer']->collectRecords($visited, $records);
        }
    }
}
