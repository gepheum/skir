<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Identifies a non-streaming (unary) procedure on both the client side and the server side.
 *
 * @template Req
 * @template Resp
 * @implements AnyMethod<Req, Resp>
 */
final readonly class Method implements AnyMethod
{
    /**
     * @param string $name Name of the procedure as specified in the '.skir' file.
     * @param int $number A number which uniquely identifies this procedure.
     * @param Serializer<Req> $requestSerializer Serializer of request objects.
     * @param Serializer<Resp> $responseSerializer Serializer of response objects.
     * @param string $doc Documentation for this procedure from '.skir' doc comments.
     * @param bool $requestStream Whether requests are streamed (always `false` for unary `Method`).
     * @param bool $responseStream Whether responses are streamed (always `false` for unary `Method`).
     */
    public function __construct(
        public string $name,
        public int $number,
        public Serializer $requestSerializer,
        public Serializer $responseSerializer,
        public string $doc = '',
        public bool $requestStream = false,
        public bool $responseStream = false,
    ) {}
}
