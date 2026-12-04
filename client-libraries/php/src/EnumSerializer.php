<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Runtime serializer implementation for generated Skir enums.
 *
 * @template T of object
 */
final class EnumSerializer
{
    /**
     * @var list<array{
     *   isWrapper: bool,
     *   number: int,
     *   name: string,
     *   doc: string,
     *   instance: ?T,
     *   serializer: ?Serializer<mixed>,
     *   wrapFn: ?\Closure(mixed): T
     * }>
     */
    private array $variants = [];

    /**
     * @var array<int, array{
     *   isWrapper: bool,
     *   number: int,
     *   name: string,
     *   doc: string,
     *   instance: ?T,
     *   serializer: ?Serializer<mixed>,
     *   wrapFn: ?\Closure(mixed): T
     * }>
     */
    private array $variantsByNumber = [];

    /**
     * @var array<string, array{
     *   isWrapper: bool,
     *   number: int,
     *   name: string,
     *   doc: string,
     *   instance: ?T,
     *   serializer: ?Serializer<mixed>,
     *   wrapFn: ?\Closure(mixed): T
     * }>
     */
    private array $variantsByName = [];

    /** @var array<int, bool> */
    private readonly array $removedSet;

    /** @var list<int> */
    private readonly array $removedNumbers;

    /**
     * @param T $unknownInstance
     * @param \Closure(T): string $getKindValueFn
     * @param \Closure(T): mixed $getValueFn
     * @param \Closure(T): UnrecognizedData $getUnrecognizedFn
     * @param \Closure(UnrecognizedData): T $wrapUnrecognizedFn
     * @param list<int> $removedNumbers
     */
    public function __construct(
        private readonly string $recordId,
        private readonly string $doc,
        private readonly object $unknownInstance,
        private readonly \Closure $getKindValueFn,
        private readonly \Closure $getValueFn,
        private readonly \Closure $getUnrecognizedFn,
        private readonly \Closure $wrapUnrecognizedFn,
        array $removedNumbers = [],
    ) {
        $this->removedNumbers = $removedNumbers;
        $set = [];
        foreach ($removedNumbers as $n) {
            $set[$n] = true;
        }
        $this->removedSet = $set;
    }

    /**
     * @param T $instance
     */
    public function addConstantVariant(
        int $number,
        string $name,
        string $doc,
        object $instance,
    ): void {
        $entry = [
            'isWrapper' => false,
            'number' => $number,
            'name' => $name,
            'doc' => $doc,
            'instance' => $instance,
            'serializer' => null,
            'wrapFn' => null,
        ];
        $this->variants[] = $entry;
        $this->variantsByNumber[$number] = $entry;
        $this->variantsByName[$name] = $entry;
        $this->variantsByName[\strtolower($name)] = $entry;
        $this->variantsByName[\strtoupper($name)] = $entry;
    }

    /**
     * @template V
     * @param Serializer<V> $serializer
     * @param \Closure(V): T $wrapFn
     */
    public function addWrapperVariant(
        int $number,
        string $name,
        Serializer $serializer,
        string $doc,
        \Closure $wrapFn,
    ): void {
        /** @var Serializer<mixed> $erasedSer */
        $erasedSer = $serializer;
        /** @var \Closure(mixed): T $erasedWrap */
        $erasedWrap = $wrapFn;
        $entry = [
            'isWrapper' => true,
            'number' => $number,
            'name' => $name,
            'doc' => $doc,
            'instance' => null,
            'serializer' => $erasedSer,
            'wrapFn' => $erasedWrap,
        ];
        $this->variants[] = $entry;
        $this->variantsByNumber[$number] = $entry;
        $this->variantsByName[$name] = $entry;
        $this->variantsByName[\strtolower($name)] = $entry;
        $this->variantsByName[\strtoupper($name)] = $entry;
    }

    public function finalize(): void {}

    /**
     * @return Serializer<T>
     */
    public function toSerializer(): Serializer
    {
        /** @var Serializer<T> */
        return new Serializer(
            defaultFn: fn(): object => $this->unknownInstance,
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
    private function isDefault(object $v): bool
    {
        return ($this->getKindValueFn)($v) === 'unknown'
            && !($this->getUnrecognizedFn)($v)->isPresent();
    }

    /**
     * @param array{
     *   isWrapper: bool,
     *   number: int,
     *   name: string,
     *   doc: string,
     *   instance: ?T,
     *   serializer: ?Serializer<mixed>,
     *   wrapFn: ?\Closure(mixed): T
     * } $variant
     * @return T
     */
    private function wrapDefaultPayload(array $variant): object
    {
        $ser = $variant['serializer'];
        $wrap = $variant['wrapFn'];
        if ($ser === null || $wrap === null) {
            return $this->unknownInstance;
        }
        return $wrap($ser->defaultValue());
    }

    /**
     * @param T $v
     */
    private function toJson(object $v, bool $readable): mixed
    {
        $kindVal = ($this->getKindValueFn)($v);
        if ($kindVal === 'unknown') {
            if ($readable) {
                return 'unknown';
            }
            $unrec = ($this->getUnrecognizedFn)($v);
            if ($unrec->format === UnrecognizedData::FORMAT_DENSE_JSON) {
                return $unrec->jsonVariant;
            }
            return 0;
        }

        $entry = $this->variantsByName[$kindVal] ?? null;
        if ($entry === null) {
            return $readable ? 'unknown' : 0;
        }

        if (!$entry['isWrapper']) {
            return $readable ? $entry['name'] : $entry['number'];
        }

        $ser = $entry['serializer'];
        $payloadJson = $ser !== null ? $ser->toJson(($this->getValueFn)($v), $readable) : null;
        if ($readable) {
            return ['kind' => $entry['name'], 'value' => $payloadJson];
        }
        return [$entry['number'], $payloadJson];
    }

    /**
     * @return T
     */
    private function fromJson(mixed $j, bool $keep): object
    {
        if (\is_int($j) || (\is_string($j) && \preg_match('/^-?\d+$/', $j) === 1)) {
            $num = BinaryCodec::parseInt32($j);
            if ($num === 0 || isset($this->removedSet[$num])) {
                return $this->unknownInstance;
            }
            $entry = $this->variantsByNumber[$num] ?? null;
            if ($entry !== null) {
                if (!$entry['isWrapper']) {
                    return $entry['instance'] ?? $this->unknownInstance;
                }
                return $this->wrapDefaultPayload($entry);
            }
            if ($keep) {
                return ($this->wrapUnrecognizedFn)(UnrecognizedData::fromDenseJsonVariant($j));
            }
            return $this->unknownInstance;
        }

        if (\is_string($j)) {
            if ($j === 'unknown' || $j === 'UNKNOWN') {
                return $this->unknownInstance;
            }
            $entry = $this->variantsByName[$j] ?? null;
            if ($entry !== null) {
                if (!$entry['isWrapper']) {
                    return $entry['instance'] ?? $this->unknownInstance;
                }
                return $this->wrapDefaultPayload($entry);
            }
            return $this->unknownInstance;
        }

        if (\is_array($j) && \array_is_list($j) && \count($j) === 2) {
            $numRaw = $j[0];
            $valJson = $j[1];
            $num = (\is_int($numRaw) || \is_string($numRaw) || \is_float($numRaw))
                ? BinaryCodec::parseInt32($numRaw)
                : 0;
            if ($num === 0 || isset($this->removedSet[$num])) {
                return $this->unknownInstance;
            }
            $entry = $this->variantsByNumber[$num] ?? null;
            if ($entry !== null) {
                if (!$entry['isWrapper']) {
                    return $entry['instance'] ?? $this->unknownInstance;
                }
                $ser = $entry['serializer'];
                $wrap = $entry['wrapFn'];
                if ($ser !== null && $wrap !== null) {
                    return $wrap($ser->fromJson($valJson, $keep));
                }
                return $this->unknownInstance;
            }
            if ($keep) {
                return ($this->wrapUnrecognizedFn)(UnrecognizedData::fromDenseJsonVariant($j));
            }
            return $this->unknownInstance;
        }

        if ($j instanceof \stdClass || (\is_array($j) && !\array_is_list($j))) {
            $obj = $j instanceof \stdClass ? \get_object_vars($j) : $j;
            $name = $obj['kind'] ?? null;
            if (!\is_string($name) || $name === 'unknown' || $name === 'UNKNOWN') {
                return $this->unknownInstance;
            }
            $entry = $this->variantsByName[$name] ?? null;
            if ($entry !== null) {
                if (!$entry['isWrapper']) {
                    return $entry['instance'] ?? $this->unknownInstance;
                }
                if (\array_key_exists('value', $obj)) {
                    $ser = $entry['serializer'];
                    $wrap = $entry['wrapFn'];
                    if ($ser !== null && $wrap !== null) {
                        return $wrap($ser->fromJson($obj['value'], $keep));
                    }
                }
                return $this->wrapDefaultPayload($entry);
            }
            return $this->unknownInstance;
        }

        return $this->unknownInstance;
    }

    /**
     * @param T $v
     */
    private function encode(object $v, string &$buf): void
    {
        $kindVal = ($this->getKindValueFn)($v);
        if ($kindVal === 'unknown') {
            $unrec = ($this->getUnrecognizedFn)($v);
            if ($unrec->format === UnrecognizedData::FORMAT_BYTES && $unrec->rawBytes !== '') {
                $buf .= $unrec->rawBytes;
                return;
            }
            $buf .= "\x00";
            return;
        }

        $entry = $this->variantsByName[$kindVal] ?? null;
        if ($entry === null) {
            $buf .= "\x00";
            return;
        }

        $num = $entry['number'];
        if (!$entry['isWrapper']) {
            BinaryCodec::encodeInt32($num, $buf);
            return;
        }

        if ($num >= 1 && $num <= 4) {
            $buf .= \chr(250 + $num);
        } else {
            $buf .= "\xF8";
            BinaryCodec::encodeInt32($num, $buf);
        }
        $ser = $entry['serializer'];
        if ($ser !== null) {
            $ser->encode(($this->getValueFn)($v), $buf);
        }
    }

    /**
     * @return T
     */
    private function decode(BinaryReader $r, bool $keep): object
    {
        $startPos = $r->pos;
        $wire = $r->readU8();

        if ($wire < 242) {
            $num = BinaryCodec::decodeNumberBody($wire, $r);
            if ($num === 0 || isset($this->removedSet[$num])) {
                return $this->unknownInstance;
            }
            $entry = $this->variantsByNumber[$num] ?? null;
            if ($entry !== null) {
                if (!$entry['isWrapper']) {
                    return $entry['instance'] ?? $this->unknownInstance;
                }
                return $this->wrapDefaultPayload($entry);
            }
            if ($keep) {
                $raw = \substr($r->data, $startPos, $r->pos - $startPos);
                return ($this->wrapUnrecognizedFn)(UnrecognizedData::fromBytesVariant($raw));
            }
            return $this->unknownInstance;
        }

        if ($wire === 248 || ($wire >= 251 && $wire <= 254)) {
            $num = $wire === 248 ? BinaryCodec::decodeNumber($r) : ($wire - 250);
            if (isset($this->removedSet[$num])) {
                BinaryCodec::skipValue($r);
                return $this->unknownInstance;
            }
            $entry = $this->variantsByNumber[$num] ?? null;
            if ($entry !== null) {
                if (!$entry['isWrapper']) {
                    BinaryCodec::skipValue($r);
                    return $entry['instance'] ?? $this->unknownInstance;
                }
                $ser = $entry['serializer'];
                $wrap = $entry['wrapFn'];
                if ($ser !== null && $wrap !== null) {
                    return $wrap($ser->decode($r, $keep));
                }
            }
            BinaryCodec::skipValue($r);
            if ($keep) {
                $raw = \substr($r->data, $startPos, $r->pos - $startPos);
                return ($this->wrapUnrecognizedFn)(UnrecognizedData::fromBytesVariant($raw));
            }
            return $this->unknownInstance;
        }

        throw new \InvalidArgumentException("Expected enum wire; got {$wire}");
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
        foreach ($this->variants as $v) {
            if (!$v['isWrapper']) {
                $entries[] = FieldOrVariantDescriptor::constantVariant(
                    $v['name'],
                    $v['number'],
                    $v['doc'],
                );
            } elseif ($v['serializer'] !== null) {
                $entries[] = FieldOrVariantDescriptor::wrapperVariant(
                    $v['name'],
                    $v['number'],
                    $v['serializer']->typeSignature(),
                    $v['doc'],
                );
            }
        }
        $records[] = new RecordDescriptor(
            true,
            $this->recordId,
            $this->doc,
            $entries,
            $this->removedNumbers,
        );
        foreach ($this->variants as $v) {
            if ($v['serializer'] !== null) {
                $v['serializer']->collectRecords($visited, $records);
            }
        }
    }
}
