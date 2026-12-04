<?php

declare(strict_types=1);

namespace SkirClient;

use SkirClient\Internal\JsonFormatter;
use SkirClient\Internal\RecordDescriptor;
use SkirClient\Internal\TypeSignature;

final readonly class TypeDescriptor
{
    /**
     * @internal
     * @param list<RecordDescriptor> $records
     */
    public function __construct(
        private TypeSignature $type,
        private array $records = [],
    ) {}

    /**
     * @return array<string, mixed>
     */
    public function asJson(): array
    {
        $recList = [];
        foreach ($this->records as $rec) {
            $recList[] = $rec->toArray();
        }
        return [
            'type' => $this->type->toArray(),
            'records' => $recList,
        ];
    }

    public function asJsonCode(): string
    {
        return JsonFormatter::format($this->asJson(), pretty: true);
    }

    /**
     * @param array<string, mixed> $json
     */
    public static function fromJson(array $json): self
    {
        $typeArr = $json['type'] ?? null;
        if (!\is_array($typeArr)) {
            throw new \InvalidArgumentException('TypeDescriptor missing type');
        }
        /** @var array<string, mixed> $typeArr */
        $type = TypeSignature::fromArray($typeArr);
        $records = [];
        if (isset($json['records'])) {
            if (!\is_array($json['records'])) {
                throw new \InvalidArgumentException('TypeDescriptor records must be array');
            }
            foreach ($json['records'] as $recArr) {
                if (!\is_array($recArr)) {
                    throw new \InvalidArgumentException('Invalid RecordDescriptor in records');
                }
                /** @var array<string, mixed> $recArr */
                $records[] = RecordDescriptor::fromArray($recArr);
            }
        }
        return new self($type, $records);
    }

    public static function fromJsonCode(string $code): self
    {
        $decoded = \json_decode($code, true, 512, \JSON_THROW_ON_ERROR);
        if (!\is_array($decoded)) {
            throw new \InvalidArgumentException('Expected JSON object for TypeDescriptor');
        }
        /** @var array<string, mixed> $decoded */
        return self::fromJson($decoded);
    }
}
