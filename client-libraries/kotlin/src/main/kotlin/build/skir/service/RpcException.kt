package build.skir.service

/**
 * Structured error thrown by SkirRPC method handlers on the server and
 * surfaced to callers on the client.
 *
 * @property code Canonical [RpcErrorCode] status code.
 * @property message Human-readable error message (defaults to `code.code`).
 * @property headers Response headers or trailers associated with this error.
 * @property detail Optional UTF-8 error detail string (defaults to `""`).
 */
class RpcException
    @JvmOverloads
    constructor(
        @get:JvmName("code")
        val code: RpcErrorCode,
        override val message: String = code.code,
        @get:JvmName("headers")
        val headers: Headers = Headers.EMPTY,
        @get:JvmName("detail")
        val detail: String = "",
        cause: Throwable? = null,
    ) : RuntimeException(message, cause) {
        /** Returns a copy of this [RpcException] with [detail] replaced. */
        fun withDetail(detail: String): RpcException =
            RpcException(
                code = code,
                message = message,
                headers = headers,
                detail = detail,
                cause = cause,
            )

        override fun toString(): String = "RpcException(${code.code}: $message)"
    }
