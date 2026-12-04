<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Describes a SkirRPC method signature.
 *
 * @template Req
 * @template Resp
 */
final readonly class Method
{
    /**
     * @param Serializer<Req> $requestSerializer
     * @param Serializer<Resp> $responseSerializer
     */
    public function __construct(
        public string $name,
        public int $number,
        public Serializer $requestSerializer,
        public Serializer $responseSerializer,
        public string $doc = '',
    ) {}
}
