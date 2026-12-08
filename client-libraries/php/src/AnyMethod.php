<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Common metadata shared by unary and streaming RPC procedure descriptors.
 *
 * @template Req
 * @template Resp
 */
interface AnyMethod
{
    /** Name of the procedure as specified in the '.skir' file. */
    public string $name { get; }

    /**
     * A number which uniquely identifies this procedure.
     * When it is not specified in the '.skir' file, it is obtained by hashing the
     * procedure name.
     */
    public int $number { get; }

    /**
     * Serializer of request objects (or individual request stream items).
     *
     * @var Serializer<Req>
     */
    public Serializer $requestSerializer { get; }

    /**
     * Serializer of response objects (or individual response stream items).
     *
     * @var Serializer<Resp>
     */
    public Serializer $responseSerializer { get; }

    /**
     * Documentation for this procedure, specified as doc comments in the '.skir'
     * file. May be empty.
     */
    public string $doc { get; }

    /** Whether requests are streamed (`stream Request`). */
    public bool $requestStream { get; }

    /** Whether responses are streamed (`stream Response`). */
    public bool $responseStream { get; }
}
