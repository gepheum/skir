package build.skir.service

import build.skir.Serializer
import build.skir.UnrecognizedValuesPolicy
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.nio.charset.StandardCharsets

/**
 * Wire-serialized typed error detail payload attached to an [RpcException].
 *
 * @property typeId Deterministic Skir type identifier (`"record:<id>"` or `"primitive:<name>"`).
 * @property payload UTF-8 dense JSON (or binary Skir) payload bytes.
 */
class PackedErrorDetail(
    @get:JvmName("typeId")
    val typeId: String,
    @get:JvmName("payload")
    val payload: ByteArray,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PackedErrorDetail) return false
        return typeId == other.typeId && payload.contentEquals(other.payload)
    }

    override fun hashCode(): Int = 31 * typeId.hashCode() + payload.contentHashCode()
}

/**
 * Structured error thrown by SkirRPC method handlers on the server and
 * surfaced to callers on the client.
 *
 * @property code Canonical [RpcErrorCode] status code.
 * @property message Human-readable error message (defaults to `code.code`).
 * @property headers Response headers or trailers associated with this error.
 */
class RpcException
    @JvmOverloads
    constructor(
        @get:JvmName("code")
        val code: RpcErrorCode,
        override val message: String = code.code,
        @get:JvmName("headers")
        val headers: Headers = Headers.EMPTY,
        cause: Throwable? = null,
    ) : RuntimeException(message, cause) {
        private val details: MutableList<PackedErrorDetail> = mutableListOf()

        /** Attaches a typed Skir detail payload to this exception and returns `this`. */
        fun <T> withDetail(
            serializer: Serializer<T>,
            value: T,
        ): RpcException {
            val typeId = getSerializerTypeId(serializer)
            val payload = serializer.toJsonCode(value).toByteArray(StandardCharsets.UTF_8)
            details.add(PackedErrorDetail(typeId, payload))
            return this
        }

        /** Decodes the first attached detail matching [serializer], or `null` if none match. */
        @JvmOverloads
        fun <T> getDetail(
            serializer: Serializer<T>,
            unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.KEEP,
        ): T? {
            val targetId = getSerializerTypeId(serializer)
            for (entry in details) {
                if (entry.typeId == targetId) {
                    return serializer.fromBytes(entry.payload, unrecognizedValues)
                }
            }
            return null
        }

        /** Decodes all attached details matching [serializer] in attachment order. */
        @JvmOverloads
        fun <T> getDetails(
            serializer: Serializer<T>,
            unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.KEEP,
        ): List<T> {
            val targetId = getSerializerTypeId(serializer)
            val out = ArrayList<T>()
            for (entry in details) {
                if (entry.typeId == targetId) {
                    out.add(serializer.fromBytes(entry.payload, unrecognizedValues))
                }
            }
            return out
        }

        /** Raw wire-packed error details attached to this [RpcException]. */
        val packedDetails: List<PackedErrorDetail>
            get() = details.toList()

        /** Replaces or populates raw wire-packed error details on this [RpcException], returning `this`. */
        fun withPackedDetails(packed: Iterable<PackedErrorDetail>): RpcException {
            details.clear()
            details.addAll(packed)
            return this
        }

        override fun toString(): String = "RpcException(${code.code}: $message)"

        companion object {
            /**
             * Computes a deterministic cross-language type identifier matching TypeScript and Python's
             * `getSerializerTypeId` / `get_serializer_type_id`.
             */
            @JvmStatic
            fun getSerializerTypeId(serializer: Serializer<*>): String {
                val desc = serializer.typeDescriptor.asJson()
                if (desc is JsonObject) {
                    val sig = desc["type"]
                    if (sig is JsonObject) {
                        val kindElem = sig["kind"]
                        val valElem = sig["value"]
                        if (kindElem is JsonPrimitive && kindElem.isString) {
                            val kind = kindElem.content
                            if (valElem is JsonPrimitive && valElem.isString) {
                                return "$kind:${valElem.content}"
                            }
                            if (valElem != null) {
                                val compact = Json.Default.encodeToString(JsonElement.serializer(), valElem)
                                return "$kind:$compact"
                            }
                        }
                    }
                }
                return "unknown"
            }
        }
    }
