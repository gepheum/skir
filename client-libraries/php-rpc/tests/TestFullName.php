<?php

declare(strict_types=1);

namespace SkirRpc\Tests;

use SkirClient\Internal\StructSerializer;
use SkirClient\Internal\UnrecognizedData;
use SkirClient\Serializer;
use SkirClient\Serializers;

/**
 * Real Skir struct (`full_name.skir:FullName`) used across E2E and cross-language interop tests.
 */
final readonly class TestFullName
{
    public function __construct(
        public string $firstName = '',
        public string $lastName = '',
    ) {}

    /**
     * @return Serializer<self>
     */
    public static function serializer(): Serializer
    {
        /** @var ?Serializer<self> $cached */
        static $cached = null;
        if ($cached !== null) {
            return $cached;
        }
        $default = new self('', '');
        /** @var StructSerializer<self> $impl */
        $impl = new StructSerializer(
            recordId: 'full_name.skir:FullName',
            doc: 'Full name of a person.',
            defaultFn: static fn(): self => $default,
            getUnrecognizedFn: static fn(self $_v): UnrecognizedData => UnrecognizedData::none(),
            constructFn: /** @param array<int, mixed> $s */ static function (array $s, UnrecognizedData $_u): self {
                /** @var array{0: string, 1: string} $s */
                return new self($s[0], $s[1]);
            },
        );
        $ser = $impl->toSerializer();
        $impl->addField('first_name', 0, Serializers::string(), '', static fn(self $v): string => $v->firstName);
        $impl->addField('last_name', 1, Serializers::string(), '', static fn(self $v): string => $v->lastName);
        $impl->finalize();
        $cached = $ser;
        return $ser;
    }
}
