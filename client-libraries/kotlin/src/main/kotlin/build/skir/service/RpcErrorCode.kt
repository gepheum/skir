package build.skir.service

/**
 * Canonical error status codes for SkirRPC, aligned 1:1 with the 16 non-OK
 * gRPC status codes (`1` through `16`).
 *
 * @property code Canonical lowercase wire code string (e.g. `"not_found"`).
 * @property wireNumber Numeric SkirRPC / gRPC status code (`1`..`16`).
 * @property httpStatus Default HTTP status code mapped to this error code on
 *     HTTP/1.1 unary responses.
 */
enum class RpcErrorCode(
    @get:JvmName("code")
    val code: String,
    @get:JvmName("wireNumber")
    val wireNumber: Int,
    @get:JvmName("httpStatus")
    val httpStatus: Int,
) {
    CANCELLED("cancelled", 1, 499),
    UNKNOWN("unknown", 2, 500),
    INVALID_ARGUMENT("invalid_argument", 3, 400),
    DEADLINE_EXCEEDED("deadline_exceeded", 4, 504),
    NOT_FOUND("not_found", 5, 404),
    ALREADY_EXISTS("already_exists", 6, 409),
    PERMISSION_DENIED("permission_denied", 7, 403),
    RESOURCE_EXHAUSTED("resource_exhausted", 8, 429),
    FAILED_PRECONDITION("failed_precondition", 9, 400),
    ABORTED("aborted", 10, 409),
    OUT_OF_RANGE("out_of_range", 11, 400),
    UNIMPLEMENTED("unimplemented", 12, 501),
    INTERNAL("internal", 13, 500),
    UNAVAILABLE("unavailable", 14, 503),
    DATA_LOSS("data_loss", 15, 500),
    UNAUTHENTICATED("unauthenticated", 16, 401),
    ;

    companion object {
        private val BY_CODE: Map<String, RpcErrorCode> = entries.associateBy { it.code }
        private val BY_WIRE_NUMBER: Map<Int, RpcErrorCode> = entries.associateBy { it.wireNumber }

        /** Looks up an [RpcErrorCode] by its canonical string [code] (case-insensitive), or `null` if unknown. */
        @JvmStatic
        fun fromCode(code: String?): RpcErrorCode? {
            if (code.isNullOrBlank()) return null
            return BY_CODE[code.trim().lowercase()]
        }

        /** Looks up an [RpcErrorCode] by its numeric [wireNumber] (`1`..`16`), or `null` if out of range. */
        @JvmStatic
        fun fromWireNumber(wireNumber: Int): RpcErrorCode? = BY_WIRE_NUMBER[wireNumber]

        /** Maps an HTTP response status code to the corresponding [RpcErrorCode]. */
        @JvmStatic
        fun fromHttpStatus(httpStatus: Int): RpcErrorCode =
            when (httpStatus) {
                400, 422 -> INVALID_ARGUMENT
                401 -> UNAUTHENTICATED
                403 -> PERMISSION_DENIED
                404 -> NOT_FOUND
                408, 504 -> DEADLINE_EXCEEDED
                409 -> ALREADY_EXISTS
                412 -> FAILED_PRECONDITION
                416 -> OUT_OF_RANGE
                429 -> RESOURCE_EXHAUSTED
                499 -> CANCELLED
                501 -> UNIMPLEMENTED
                502, 503 -> UNAVAILABLE
                in 400..499 -> FAILED_PRECONDITION
                else -> INTERNAL
            }
    }
}
