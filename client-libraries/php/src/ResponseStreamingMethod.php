<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Identifies a response-streaming procedure (`Request -> stream Response`).
 * Supported by SkirRPC (`gepheum/skir-rpc`).
 *
 * @template Req
 * @template Resp
 * @implements AnyMethod<Req, Resp>
 */
final readonly class ResponseStreamingMethod implements AnyMethod
{
    /**
     * @param string $name Name of the procedure as specified in the '.skir' file.
     * @param int $number A number which uniquely identifies this procedure.
     * @param Serializer<Req> $requestSerializer Serializer of the request object.
     * @param Serializer<Resp> $responseSerializer Serializer of individual response stream items.
     * @param string $doc Documentation for this procedure from '.skir' doc comments.
     * @param bool $requestStream Whether requests are streamed (`false`).
     * @param bool $responseStream Whether responses are streamed (`true`).
     */
    public function __construct(
        public string $name,
        public int $number,
        public Serializer $requestSerializer,
        public Serializer $responseSerializer,
        public string $doc = '',
        public bool $requestStream = false,
        public bool $responseStream = true,
    ) {}
}
