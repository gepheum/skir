<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Identifies a request-streaming procedure (`stream Request -> Response`).
 * Supported by SkirRPC (`gepheum/skir-rpc`).
 *
 * @template Req
 * @template Resp
 * @implements AnyMethod<Req, Resp>
 */
final readonly class RequestStreamingMethod implements AnyMethod
{
    /**
     * @param string $name Name of the procedure as specified in the '.skir' file.
     * @param int $number A number which uniquely identifies this procedure.
     * @param Serializer<Req> $requestSerializer Serializer of individual request stream items.
     * @param Serializer<Resp> $responseSerializer Serializer of the response object.
     * @param string $doc Documentation for this procedure from '.skir' doc comments.
     * @param bool $requestStream Whether requests are streamed (`true`).
     * @param bool $responseStream Whether responses are streamed (`false`).
     */
    public function __construct(
        public string $name,
        public int $number,
        public Serializer $requestSerializer,
        public Serializer $responseSerializer,
        public string $doc = '',
        public bool $requestStream = true,
        public bool $responseStream = false,
    ) {}
}
