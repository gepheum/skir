package build.skir.service

import build.skir.Serializer

/**
 * Common metadata shared by unary ([Method]) and streaming
 * ([ResponseStreamingMethod], [RequestStreamingMethod], [BidiStreamingMethod])
 * SkirRPC procedure descriptors.
 *
 * @property name Name of the procedure as specified in the `.skir` file.
 * @property number A number which uniquely identifies this procedure. When it
 *     is not specified in the `.skir` file, it is obtained by hashing the
 *     procedure name.
 * @property requestSerializer Serializer of request objects (or individual
 *     request stream items).
 * @property responseSerializer Serializer of response objects (or individual
 *     response stream items).
 * @property doc Documentation for this procedure, specified as doc comments in
 *     the `.skir` file. May be empty.
 * @property requestStream `true` when requests are streamed from client to
 *     server (`stream Request`).
 * @property responseStream `true` when responses are streamed from server to
 *     client (`stream Response`).
 */
sealed class AnyMethod<Request, Response>(
    @get:JvmName("name")
    val name: String,
    @get:JvmName("number")
    val number: Long,
    @get:JvmName("requestSerializer")
    val requestSerializer: Serializer<Request>,
    @get:JvmName("responseSerializer")
    val responseSerializer: Serializer<Response>,
    @get:JvmName("doc")
    val doc: String,
    @get:JvmName("requestStream")
    val requestStream: Boolean,
    @get:JvmName("responseStream")
    val responseStream: Boolean,
)

/**
 * Identifies a non-streaming (unary) procedure (`Request -> Response`) on both
 * the client side and the server side.
 */
class Method<Request, Response>(
    name: String,
    number: Long,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String,
) : AnyMethod<Request, Response>(
        name = name,
        number = number,
        requestSerializer = requestSerializer,
        responseSerializer = responseSerializer,
        doc = doc,
        requestStream = false,
        responseStream = false,
    )

/**
 * Identifies a response-streaming procedure (`Request -> stream Response`).
 * Supported by SkirRPC (`build.skir:skir-rpc`).
 */
class ResponseStreamingMethod<Request, Response>(
    name: String,
    number: Long,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String,
) : AnyMethod<Request, Response>(
        name = name,
        number = number,
        requestSerializer = requestSerializer,
        responseSerializer = responseSerializer,
        doc = doc,
        requestStream = false,
        responseStream = true,
    )

/**
 * Identifies a request-streaming procedure (`stream Request -> Response`).
 * Supported by SkirRPC (`build.skir:skir-rpc`).
 */
class RequestStreamingMethod<Request, Response>(
    name: String,
    number: Long,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String,
) : AnyMethod<Request, Response>(
        name = name,
        number = number,
        requestSerializer = requestSerializer,
        responseSerializer = responseSerializer,
        doc = doc,
        requestStream = true,
        responseStream = false,
    )

/**
 * Identifies a bidirectional-streaming procedure
 * (`stream Request -> stream Response`).
 * Supported by SkirRPC (`build.skir:skir-rpc`).
 */
class BidiStreamingMethod<Request, Response>(
    name: String,
    number: Long,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String,
) : AnyMethod<Request, Response>(
        name = name,
        number = number,
        requestSerializer = requestSerializer,
        responseSerializer = responseSerializer,
        doc = doc,
        requestStream = true,
        responseStream = true,
    )
