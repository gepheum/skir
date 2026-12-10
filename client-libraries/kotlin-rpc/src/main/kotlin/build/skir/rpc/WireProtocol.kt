package build.skir.rpc

import build.skir.Serializer
import build.skir.UnrecognizedValuesPolicy
import build.skir.service.Headers
import build.skir.service.PackedErrorDetail
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.selects.select
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.ByteArrayOutputStream
import java.net.URLDecoder
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets
import java.time.Duration
import java.time.Instant
import java.util.ArrayDeque
import java.util.Base64
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min

internal const val CONTENT_TYPE_SKIR = "application/skir"
internal const val DEFAULT_MAX_MESSAGE_BYTES = 4 * 1024 * 1024
internal const val DEFAULT_MIN_COMPRESSION_BYTES = 256

internal const val FRAME_FLAG_COMPRESSED = 0x01
internal const val FRAME_FLAG_END_STREAM = 0x02
internal const val FRAME_HEADER_BYTES = 5

internal val VALID_HEADER_KEY_REGEX = Regex("^[a-z0-9._-]+$")
internal val TIMEOUT_HEADER_REGEX = Regex("^([0-9]{1,8})([HMSeumn])$")
internal val SIGNED_INT_REGEX = Regex("^-?[0-9]+$")

internal val RESERVED_PROTOCOL_HEADERS =
    setOf(
        "content-type",
        "content-length",
        "content-encoding",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "upgrade",
        "host",
        "te",
        "skir-status",
        "skir-message",
        "skir-error-details-bin",
        "skir-encoding",
        "skir-accept-encoding",
        "skir-timeout",
    )

internal fun isFramedContentType(contentType: String?): Boolean {
    if (contentType.isNullOrBlank()) return false
    val mediaType = contentType.substringBefore(";").trim().lowercase()
    return mediaType == CONTENT_TYPE_SKIR
}

internal fun headersToOutgoingPairs(headers: Headers): List<Pair<String, String>> {
    val out = ArrayList<Pair<String, String>>()
    for ((rawKey, value) in headers.entries()) {
        val k = rawKey.lowercase()
        if (k in RESERVED_PROTOCOL_HEADERS || !VALID_HEADER_KEY_REGEX.matches(k)) continue
        out.add(k to value)
    }
    return out
}

internal fun headersFromIncomingPairs(pairs: Iterable<Pair<String, String>>): Headers {
    val out = Headers.builder()
    for ((rawKey, value) in pairs) {
        if (rawKey.startsWith(":")) continue
        val k = rawKey.lowercase()
        if (k in RESERVED_PROTOCOL_HEADERS || !VALID_HEADER_KEY_REGEX.matches(k)) continue
        out.append(k, value)
    }
    return out.build()
}

internal fun headersToWireJson(headers: Headers): JsonObject? {
    val entries = LinkedHashMap<String, JsonElement>()
    for ((rawKey, values) in headers.toMultiMap()) {
        val k = rawKey.lowercase()
        if (k in RESERVED_PROTOCOL_HEADERS || !VALID_HEADER_KEY_REGEX.matches(k)) continue
        if (values.isNotEmpty()) {
            entries[k] = JsonArray(values.map { JsonPrimitive(it) })
        }
    }
    return if (entries.isEmpty()) null else JsonObject(entries)
}

internal fun headersFromWireJson(element: JsonElement?): Headers {
    if (element !is JsonObject) return Headers.EMPTY
    val out = Headers.builder()
    for ((rawKey, arrElem) in element) {
        val k = rawKey.lowercase()
        if (k in RESERVED_PROTOCOL_HEADERS || !VALID_HEADER_KEY_REGEX.matches(k)) continue
        if (arrElem is JsonArray) {
            for (v in arrElem) {
                if (v is JsonPrimitive && v.isString) {
                    out.append(k, v.content)
                }
            }
        }
    }
    return out.build()
}

internal fun encodeErrorDetailsWire(details: List<PackedErrorDetail>): ByteArray {
    val out = ByteArrayOutputStream()
    val count = details.size
    out.write((count ushr 8) and 0xFF)
    out.write(count and 0xFF)
    for (item in details) {
        val idBytes = item.typeId.toByteArray(StandardCharsets.UTF_8)
        out.write((idBytes.size ushr 8) and 0xFF)
        out.write(idBytes.size and 0xFF)
        out.write(idBytes)
        val len = item.payload.size
        out.write((len ushr 24) and 0xFF)
        out.write((len ushr 16) and 0xFF)
        out.write((len ushr 8) and 0xFF)
        out.write(len and 0xFF)
        out.write(item.payload)
    }
    return out.toByteArray()
}

internal fun decodeErrorDetailsWire(raw: ByteArray): List<PackedErrorDetail> {
    if (raw.size < 2) return emptyList()
    val buf = ByteBuffer.wrap(raw)
    val count = buf.short.toInt() and 0xFFFF
    val out = ArrayList<PackedErrorDetail>(count)
    repeat(count) {
        if (buf.remaining() < 2) return out
        val idLen = buf.short.toInt() and 0xFFFF
        if (buf.remaining() < idLen + 4) return out
        val idBytes = ByteArray(idLen)
        buf.get(idBytes)
        val typeId = String(idBytes, StandardCharsets.UTF_8)
        val payloadLen = buf.int
        if (payloadLen < 0 || buf.remaining() < payloadLen) return out
        val payload = ByteArray(payloadLen)
        buf.get(payload)
        out.add(PackedErrorDetail(typeId, payload))
    }
    return out
}

internal fun encodeErrorDetailsBase64(details: List<PackedErrorDetail>): String =
    Base64.getEncoder().encodeToString(encodeErrorDetailsWire(details))

internal fun decodeErrorDetailsBase64(b64: String): List<PackedErrorDetail> {
    val rem = b64.length % 4
    val padded = if (rem == 0) b64 else b64 + "=".repeat(4 - rem)
    return decodeErrorDetailsWire(Base64.getDecoder().decode(padded))
}

internal fun encodeStatusMessage(message: String): String {
    val sb = StringBuilder(message.length)
    for (ch in message) {
        val code = ch.code
        if ((code in 0x20..0x24) || (code in 0x26..0x7E)) {
            sb.append(ch)
        } else {
            for (b in ch.toString().toByteArray(StandardCharsets.UTF_8)) {
                sb.append(String.format("%%%02X", b.toInt() and 0xFF))
            }
        }
    }
    return sb.toString()
}

internal fun decodeStatusMessage(encoded: String?): String {
    if (encoded.isNullOrEmpty()) return ""
    return try {
        URLDecoder.decode(encoded.replace("+", "%2B"), StandardCharsets.UTF_8)
    } catch (_: Exception) {
        encoded
    }
}

internal fun formatTimeoutHeader(timeoutMs: Long): String {
    val clampedMs = max(1L, timeoutMs)
    if (clampedMs < 100_000_000L) return "${clampedMs}m"
    val seconds = ceil(clampedMs / 1000.0).toLong()
    if (seconds < 100_000_000L) return "${seconds}S"
    val minutes = ceil(seconds / 60.0).toLong()
    if (minutes < 100_000_000L) return "${minutes}M"
    val hours = min(99_999_999L, ceil(minutes / 60.0).toLong())
    return "${hours}H"
}

internal fun parseTimeoutHeader(raw: String?): Long? {
    if (raw.isNullOrBlank()) return null
    val match = TIMEOUT_HEADER_REGEX.matchEntire(raw.trim()) ?: return null
    val value = match.groupValues[1].toLongOrNull() ?: return null
    return when (match.groupValues[2]) {
        "H" -> value * 3_600_000L
        "M" -> value * 60_000L
        "S" -> value * 1_000L
        "m" -> value
        "u" -> max(1L, ceil(value / 1_000.0).toLong())
        "n" -> max(1L, ceil(value / 1_000_000.0).toLong())
        else -> null
    }
}

internal fun resolveEffectiveDeadlineEpochMs(
    timeout: Duration? = null,
    deadline: Instant? = null,
    parentDeadlineEpochMs: Long? = null,
    defaultTimeout: Duration? = null,
): Long? {
    var result = parentDeadlineEpochMs
    if (deadline != null) {
        val dMs = deadline.toEpochMilli()
        result = if (result == null) dMs else min(result, dMs)
    }
    val effectiveTimeout =
        if (timeout == null && deadline == null && parentDeadlineEpochMs == null) {
            defaultTimeout
        } else {
            timeout
        }
    if (effectiveTimeout != null) {
        val dMs = System.currentTimeMillis() + effectiveTimeout.toMillis()
        result = if (result == null) dMs else min(result, dMs)
    }
    return result
}

internal fun expectJsonDepthWithinLimit(
    jsonCode: String,
    maxNestingDepth: Int,
) {
    require(maxNestingDepth >= 0) { "maxNestingDepth must be non-negative" }
    var depth = 0
    var inString = false
    var escaped = false
    for (character in jsonCode) {
        if (inString) {
            when {
                escaped -> escaped = false
                character == '\\' -> escaped = true
                character == '"' -> inString = false
            }
        } else {
            when (character) {
                '"' -> inString = true
                '[', '{' -> {
                    depth++
                    require(depth <= maxNestingDepth) { "Maximum JSON nesting depth $maxNestingDepth exceeded" }
                }
                ']', '}' -> {
                    depth--
                    require(depth >= 0) { "Unmatched JSON closing delimiter" }
                }
            }
        }
    }
    require(!inString && depth == 0) { "Unterminated JSON string or container" }
}

internal fun <T> serializeMessage(
    serializer: Serializer<T>,
    value: T,
): ByteArray = serializer.toBytes(value).toByteArray()

internal fun <T> deserializeMessage(
    serializer: Serializer<T>,
    payload: ByteArray,
    unrecognizedValues: UnrecognizedValuesPolicy,
    maxNestingDepth: Int = -1,
): T {
    return try {
        serializer.fromBytes(payload, unrecognizedValues, maxNestingDepth)
    } catch (e: Exception) {
        throw RpcException(
            RpcErrorCode.INVALID_ARGUMENT,
            "Failed to decode Skir message: ${e.message}",
            cause = e,
        )
    }
}

internal data class EndStreamEnvelope(
    /** `null` represents OK (status 0); non-null represents an [RpcErrorCode]. */
    val errorCode: RpcErrorCode?,
    val trailers: Headers,
    val message: String? = null,
    val details: List<PackedErrorDetail> = emptyList(),
)

internal sealed class DecodedFrame {
    data class Message(val payload: ByteArray) : DecodedFrame()

    data class EndStream(val envelope: EndStreamEnvelope) : DecodedFrame()
}

private fun buildRawFrame(
    flags: Int,
    wirePayload: ByteArray,
): ByteArray {
    val out = ByteArray(FRAME_HEADER_BYTES + wirePayload.size)
    out[0] = (flags and 0xFF).toByte()
    val len = wirePayload.size
    out[1] = ((len ushr 24) and 0xFF).toByte()
    out[2] = ((len ushr 16) and 0xFF).toByte()
    out[3] = ((len ushr 8) and 0xFF).toByte()
    out[4] = (len and 0xFF).toByte()
    System.arraycopy(wirePayload, 0, out, FRAME_HEADER_BYTES, len)
    return out
}

internal fun encodeEnvelopeFrame(
    uncompressedPayload: ByteArray,
    codec: CompressionCodec = IdentityCodec,
    minCompressionBytes: Int = DEFAULT_MIN_COMPRESSION_BYTES,
    maxSendMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
): ByteArray {
    if (uncompressedPayload.size > maxSendMessageBytes) {
        throw RpcException(
            RpcErrorCode.RESOURCE_EXHAUSTED,
            "Outbound message size (${uncompressedPayload.size} bytes) exceeds maximum ($maxSendMessageBytes bytes)",
        )
    }
    var flags = 0
    var wirePayload = uncompressedPayload
    if (codec.name != "identity" && uncompressedPayload.size >= minCompressionBytes) {
        wirePayload = codec.compress(uncompressedPayload)
        flags = flags or FRAME_FLAG_COMPRESSED
    }
    return buildRawFrame(flags, wirePayload)
}

internal fun encodeEndStreamFrame(
    envelope: EndStreamEnvelope,
    codec: CompressionCodec = IdentityCodec,
    minCompressionBytes: Int = DEFAULT_MIN_COMPRESSION_BYTES,
    maxSendMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
): ByteArray {
    val fields = LinkedHashMap<String, JsonElement>()
    fields["code"] = JsonPrimitive(envelope.errorCode?.wireNumber ?: 0)
    if (!envelope.message.isNullOrEmpty()) {
        fields["message"] = JsonPrimitive(envelope.message)
    }
    if (envelope.details.isNotEmpty()) {
        fields["details"] = JsonPrimitive(encodeErrorDetailsBase64(envelope.details))
    }
    val trailersJson = headersToWireJson(envelope.trailers)
    if (trailersJson != null) {
        fields["trailers"] = trailersJson
    }
    val jsonStr = Json.Default.encodeToString(JsonObject.serializer(), JsonObject(fields))
    val uncompressed = jsonStr.toByteArray(StandardCharsets.UTF_8)
    if (uncompressed.size > maxSendMessageBytes) {
        throw RpcException(
            RpcErrorCode.RESOURCE_EXHAUSTED,
            "End-of-stream frame (${uncompressed.size} bytes) exceeds maximum ($maxSendMessageBytes bytes)",
        )
    }
    var flags = FRAME_FLAG_END_STREAM
    var wirePayload = uncompressed
    if (codec.name != "identity" && uncompressed.size >= minCompressionBytes) {
        wirePayload = codec.compress(uncompressed)
        flags = flags or FRAME_FLAG_COMPRESSED
    }
    return buildRawFrame(flags, wirePayload)
}

internal fun parseWireStatusErrorCode(raw: JsonElement?): RpcErrorCode? {
    if (raw !is JsonPrimitive) return RpcErrorCode.UNKNOWN
    if (!raw.isString) {
        val intVal = raw.content.toIntOrNull()
        if (intVal == 0) return null
        return if (intVal != null) RpcErrorCode.fromWireNumber(intVal) ?: RpcErrorCode.UNKNOWN else RpcErrorCode.UNKNOWN
    }
    val str = raw.content.trim().lowercase()
    if (str == "0" || str == "ok") return null
    val intVal = str.toIntOrNull()
    if (intVal != null) {
        return if (intVal == 0) null else RpcErrorCode.fromWireNumber(intVal) ?: RpcErrorCode.UNKNOWN
    }
    return RpcErrorCode.fromCode(str) ?: RpcErrorCode.UNKNOWN
}

internal fun parseHeaderStatusErrorCode(raw: String?): RpcErrorCode? {
    if (raw.isNullOrBlank()) return RpcErrorCode.UNKNOWN
    val trimmed = raw.trim().lowercase()
    if (trimmed == "0" || trimmed == "ok") return null
    val intVal = trimmed.toIntOrNull()
    if (intVal != null) {
        return if (intVal == 0) null else RpcErrorCode.fromWireNumber(intVal) ?: RpcErrorCode.UNKNOWN
    }
    return RpcErrorCode.fromCode(trimmed) ?: RpcErrorCode.UNKNOWN
}

internal fun decodeEndStreamPayload(payload: ByteArray): EndStreamEnvelope {
    val parsed =
        try {
            Json.Default.parseToJsonElement(String(payload, StandardCharsets.UTF_8))
        } catch (e: Exception) {
            throw RpcException(
                RpcErrorCode.INTERNAL,
                "Invalid JSON in SkirRPC end-of-stream frame: ${e.message}",
                cause = e,
            )
        }
    if (parsed !is JsonObject) {
        throw RpcException(RpcErrorCode.INTERNAL, "Malformed SkirRPC end-of-stream frame payload")
    }
    val errorCode = parseWireStatusErrorCode(parsed["code"])
    val msgElem = parsed["message"]
    val message = if (msgElem is JsonPrimitive && msgElem.isString) msgElem.content else null
    val detailsElem = parsed["details"]
    val details =
        if (detailsElem is JsonPrimitive && detailsElem.isString && detailsElem.content.isNotEmpty()) {
            try {
                decodeErrorDetailsBase64(detailsElem.content)
            } catch (e: Exception) {
                throw RpcException(
                    RpcErrorCode.INTERNAL,
                    "Malformed error details in end-of-stream frame: ${e.message}",
                    cause = e,
                )
            }
        } else {
            emptyList()
        }
    val trailers = headersFromWireJson(parsed["trailers"])
    return EndStreamEnvelope(
        errorCode = errorCode,
        trailers = trailers,
        message = message,
        details = details,
    )
}

internal class FrameDecoder(
    private val maxReceiveMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
    private val codec: CompressionCodec = IdentityCodec,
) {
    private var buffer = ByteArray(0)
    private var endStreamReceived = false

    val hasReceivedEndStream: Boolean
        get() = endStreamReceived

    fun push(chunk: ByteArray): List<DecodedFrame> {
        if (chunk.isEmpty()) return emptyList()
        buffer =
            if (buffer.isEmpty()) {
                chunk.copyOf()
            } else {
                val combined = ByteArray(buffer.size + chunk.size)
                System.arraycopy(buffer, 0, combined, 0, buffer.size)
                System.arraycopy(chunk, 0, combined, buffer.size, chunk.size)
                combined
            }

        val frames = ArrayList<DecodedFrame>()
        var offset = 0

        while (buffer.size - offset >= FRAME_HEADER_BYTES) {
            if (endStreamReceived) {
                throw RpcException(
                    RpcErrorCode.INTERNAL,
                    "Received unexpected trailing bytes after End-Of-Stream frame",
                )
            }
            val flags = buffer[offset].toInt() and 0xFF
            val unknownFlags = flags and (FRAME_FLAG_COMPRESSED or FRAME_FLAG_END_STREAM).inv()
            if (unknownFlags != 0) {
                throw RpcException(
                    RpcErrorCode.INTERNAL,
                    String.format("Unsupported SkirRPC frame flags: 0x%02x", flags),
                )
            }
            val payloadLen =
                ((buffer[offset + 1].toLong() and 0xFF) shl 24) or
                    ((buffer[offset + 2].toLong() and 0xFF) shl 16) or
                    ((buffer[offset + 3].toLong() and 0xFF) shl 8) or
                    (buffer[offset + 4].toLong() and 0xFF)

            val isCompressed = (flags and FRAME_FLAG_COMPRESSED) != 0
            val wireCap =
                if (isCompressed) {
                    maxOf(maxReceiveMessageBytes.toLong() + 4096L, maxReceiveMessageBytes.toLong() * 2L)
                } else {
                    maxReceiveMessageBytes.toLong()
                }
            if (payloadLen > wireCap || payloadLen > Int.MAX_VALUE - FRAME_HEADER_BYTES) {
                throw RpcException(
                    RpcErrorCode.RESOURCE_EXHAUSTED,
                    "Inbound frame length ($payloadLen bytes) exceeds maximum ($maxReceiveMessageBytes bytes)",
                )
            }
            val totalFrameLen = FRAME_HEADER_BYTES + payloadLen.toInt()
            if (buffer.size - offset < totalFrameLen) {
                break
            }
            val wirePayload = buffer.copyOfRange(offset + FRAME_HEADER_BYTES, offset + totalFrameLen)
            offset += totalFrameLen

            val uncompressed =
                if (isCompressed) {
                    if (codec.name == "identity") {
                        throw RpcException(
                            RpcErrorCode.INTERNAL,
                            "Received compressed frame (flag 0x01) without negotiated skir-encoding",
                        )
                    }
                    codec.decompress(wirePayload, maxReceiveMessageBytes)
                } else {
                    if (wirePayload.size > maxReceiveMessageBytes) {
                        throw RpcException(
                            RpcErrorCode.RESOURCE_EXHAUSTED,
                            "Inbound message (${wirePayload.size} bytes) exceeds " +
                                "maximum ($maxReceiveMessageBytes bytes)",
                        )
                    }
                    wirePayload
                }

            if ((flags and FRAME_FLAG_END_STREAM) != 0) {
                endStreamReceived = true
                frames.add(DecodedFrame.EndStream(decodeEndStreamPayload(uncompressed)))
            } else {
                frames.add(DecodedFrame.Message(uncompressed))
            }
        }

        if (offset > 0) {
            buffer = if (offset == buffer.size) ByteArray(0) else buffer.copyOfRange(offset, buffer.size)
        }
        return frames
    }

    fun finish() {
        if (buffer.isNotEmpty()) {
            throw RpcException(
                RpcErrorCode.INTERNAL,
                "Truncated SkirRPC frame at end of stream (${buffer.size} trailing bytes)",
            )
        }
    }
}

/**
 * Thread-safe bounded async push queue with high/low water-mark backpressure hooks.
 */
internal class AsyncPushQueue<T>(
    highWaterMark: Int = 16,
    private val onPause: (() -> Unit)? = null,
    private val onResume: (() -> Unit)? = null,
) {
    private sealed class PollResult<out T> {
        data class Item<T>(val value: T) : PollResult<T>()

        data object Done : PollResult<Nothing>()
    }

    private val lock = Any()
    private val items = ArrayDeque<T>()
    private val waiters = ArrayDeque<CompletableDeferred<PollResult<T>>>()
    private val resumeWaiters = ArrayDeque<CompletableDeferred<Unit>>()
    private var closed = false
    private var error: Throwable? = null
    private var paused = false
    private val hwm = max(1, highWaterMark)
    private val lwm = max(1, highWaterMark / 2)

    val bufferedCount: Int
        get() = synchronized(lock) { items.size }

    val isPaused: Boolean
        get() = synchronized(lock) { paused }

    fun push(item: T) {
        var triggerPause = false
        var waiterToComplete: CompletableDeferred<PollResult<T>>? = null

        synchronized(lock) {
            if (closed || error != null) return
            while (waiters.isNotEmpty()) {
                val w = waiters.pollFirst()
                if (!w.isCompleted && !w.isCancelled) {
                    waiterToComplete = w
                    break
                }
            }
            if (waiterToComplete == null) {
                items.addLast(item)
                if (!paused && items.size >= hwm) {
                    paused = true
                    triggerPause = true
                }
            }
        }

        waiterToComplete?.complete(PollResult.Item(item))
        if (triggerPause) {
            onPause?.invoke()
        }
    }

    suspend fun pushSuspending(
        item: T,
        cancelJob: Job? = null,
    ) {
        if (cancelJob != null && cancelJob.isCompleted) {
            throw RpcException(RpcErrorCode.CANCELLED, "Stream cancelled")
        }
        var resumeDeferred: CompletableDeferred<Unit>? = null
        var triggerPause = false
        var waiterToComplete: CompletableDeferred<PollResult<T>>? = null

        synchronized(lock) {
            error?.let { throw it }
            if (closed) {
                throw RpcException(RpcErrorCode.CANCELLED, "Stream is closed")
            }
            while (waiters.isNotEmpty()) {
                val w = waiters.pollFirst()
                if (!w.isCompleted && !w.isCancelled) {
                    waiterToComplete = w
                    break
                }
            }
            if (waiterToComplete == null) {
                items.addLast(item)
                if (!paused && items.size >= hwm) {
                    paused = true
                    triggerPause = true
                }
            }
            if (paused) {
                val d = CompletableDeferred<Unit>()
                resumeWaiters.addLast(d)
                resumeDeferred = d
            }
        }

        waiterToComplete?.complete(PollResult.Item(item))
        if (triggerPause) {
            onPause?.invoke()
        }

        val waitDef = resumeDeferred ?: return
        if (cancelJob == null) {
            waitDef.await()
        } else {
            select<Unit> {
                waitDef.onAwait { }
                cancelJob.onJoin {
                    throw RpcException(RpcErrorCode.CANCELLED, "Stream cancelled")
                }
            }
        }
    }

    fun close() {
        val toFinish = ArrayList<CompletableDeferred<PollResult<T>>>()
        val toResume = ArrayList<CompletableDeferred<Unit>>()
        synchronized(lock) {
            if (closed || error != null) return
            closed = true
            while (waiters.isNotEmpty()) {
                toFinish.add(waiters.pollFirst())
            }
            while (resumeWaiters.isNotEmpty()) {
                toResume.add(resumeWaiters.pollFirst())
            }
        }
        for (w in toFinish) w.complete(PollResult.Done)
        for (r in toResume) r.complete(Unit)
    }

    fun abort(cause: Throwable) {
        val toFail = ArrayList<CompletableDeferred<PollResult<T>>>()
        val toFailResume = ArrayList<CompletableDeferred<Unit>>()
        synchronized(lock) {
            if (error != null) return
            error = cause
            closed = true
            while (waiters.isNotEmpty()) {
                toFail.add(waiters.pollFirst())
            }
            while (resumeWaiters.isNotEmpty()) {
                toFailResume.add(resumeWaiters.pollFirst())
            }
        }
        for (w in toFail) w.completeExceptionally(cause)
        for (r in toFailResume) r.completeExceptionally(cause)
    }

    fun asFlow(onCollectorExit: (() -> Unit)? = null): Flow<T> =
        flow {
            var completedNormally = false
            try {
                while (true) {
                    var immediateItem: T? = null
                    var hasImmediateItem = false
                    var triggerResume = false
                    val toResume = ArrayList<CompletableDeferred<Unit>>()
                    var waitDef: CompletableDeferred<PollResult<T>>? = null
                    var doneNow = false

                    synchronized(lock) {
                        if (items.isNotEmpty()) {
                            immediateItem = items.pollFirst()
                            hasImmediateItem = true
                            if (paused && items.size < lwm) {
                                paused = false
                                triggerResume = true
                                while (resumeWaiters.isNotEmpty()) {
                                    toResume.add(resumeWaiters.pollFirst())
                                }
                            }
                        } else {
                            error?.let { throw it }
                            if (closed) {
                                doneNow = true
                            } else {
                                val d = CompletableDeferred<PollResult<T>>()
                                waiters.addLast(d)
                                waitDef = d
                            }
                        }
                    }

                    if (triggerResume) {
                        onResume?.invoke()
                        for (r in toResume) r.complete(Unit)
                    }

                    if (hasImmediateItem) {
                        @Suppress("UNCHECKED_CAST")
                        emit(immediateItem as T)
                        continue
                    }
                    if (doneNow) {
                        completedNormally = true
                        break
                    }
                    when (val next = waitDef!!.await()) {
                        is PollResult.Item -> emit(next.value)
                        is PollResult.Done -> {
                            completedNormally = true
                            break
                        }
                    }
                }
            } finally {
                if (!completedNormally) {
                    onCollectorExit?.invoke()
                }
            }
        }
}
