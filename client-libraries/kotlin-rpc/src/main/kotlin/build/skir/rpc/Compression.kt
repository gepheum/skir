package build.skir.rpc

import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.util.zip.DeflaterOutputStream
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import java.util.zip.Inflater
import java.util.zip.InflaterInputStream

/**
 * Pluggable per-message compression codec negotiated via `skir-encoding` and
 * `skir-accept-encoding` headers.
 */
interface CompressionCodec {
    /** Wire encoding name (e.g. `"gzip"`, `"deflate"`, `"zstd"`). */
    val name: String

    /** Compresses an uncompressed frame payload. */
    fun compress(input: ByteArray): ByteArray

    /**
     * Decompresses a compressed frame payload, throwing
     * `RpcException(RpcErrorCode.RESOURCE_EXHAUSTED, ...)` if the uncompressed
     * output exceeds [maxUncompressedBytes].
     */
    fun decompress(
        input: ByteArray,
        maxUncompressedBytes: Int,
    ): ByteArray
}

/** Built-in no-op (`"identity"`) codec. */
object IdentityCodec : CompressionCodec {
    override val name: String = "identity"

    override fun compress(input: ByteArray): ByteArray = input

    override fun decompress(
        input: ByteArray,
        maxUncompressedBytes: Int,
    ): ByteArray {
        if (input.size > maxUncompressedBytes) {
            throw RpcException(
                RpcErrorCode.RESOURCE_EXHAUSTED,
                "Decompressed message exceeds maximum size ($maxUncompressedBytes bytes)",
            )
        }
        return input
    }
}

/** Built-in `"gzip"` codec backed by `java.util.zip.GZIPOutputStream` / `GZIPInputStream`. */
object GzipCodec : CompressionCodec {
    override val name: String = "gzip"

    override fun compress(input: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(maxOf(64, input.size / 2))
        GZIPOutputStream(out).use { it.write(input) }
        return out.toByteArray()
    }

    override fun decompress(
        input: ByteArray,
        maxUncompressedBytes: Int,
    ): ByteArray {
        return try {
            GZIPInputStream(ByteArrayInputStream(input)).use { stream ->
                readBounded(stream, maxUncompressedBytes, "gzip")
            }
        } catch (e: RpcException) {
            throw e
        } catch (e: Exception) {
            throw RpcException(
                RpcErrorCode.INTERNAL,
                "Failed to decompress gzip frame: ${e.message}",
                cause = e,
            )
        }
    }
}

/** Built-in `"deflate"` codec backed by `java.util.zip.DeflaterOutputStream` / `InflaterInputStream`. */
object DeflateCodec : CompressionCodec {
    override val name: String = "deflate"

    override fun compress(input: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(maxOf(64, input.size / 2))
        DeflaterOutputStream(out).use { it.write(input) }
        return out.toByteArray()
    }

    override fun decompress(
        input: ByteArray,
        maxUncompressedBytes: Int,
    ): ByteArray {
        // RFC 1950 zlib header check; fall back to raw RFC 1951 deflate if needed.
        return try {
            InflaterInputStream(ByteArrayInputStream(input)).use { stream ->
                readBounded(stream, maxUncompressedBytes, "deflate")
            }
        } catch (e: RpcException) {
            throw e
        } catch (_: Exception) {
            val rawInflater = Inflater(true)
            try {
                InflaterInputStream(ByteArrayInputStream(input), rawInflater).use { stream ->
                    readBounded(stream, maxUncompressedBytes, "deflate")
                }
            } catch (e: RpcException) {
                throw e
            } catch (e: Exception) {
                throw RpcException(
                    RpcErrorCode.INTERNAL,
                    "Failed to decompress deflate frame: ${e.message}",
                    cause = e,
                )
            } finally {
                rawInflater.end()
            }
        }
    }
}

internal fun readBounded(
    stream: InputStream,
    maxBytes: Int,
    codecName: String,
): ByteArray {
    val out = ByteArrayOutputStream()
    val buf = ByteArray(8192)
    var total = 0
    while (true) {
        val n = stream.read(buf)
        if (n < 0) break
        total += n
        if (total > maxBytes) {
            throw RpcException(
                RpcErrorCode.RESOURCE_EXHAUSTED,
                "Decompressed '$codecName' payload exceeds maximum size ($maxBytes bytes)",
            )
        }
        out.write(buf, 0, n)
    }
    return out.toByteArray()
}

internal class CompressionRegistry(extraCodecs: List<CompressionCodec> = emptyList()) {
    private val codecs: LinkedHashMap<String, CompressionCodec> = LinkedHashMap()

    init {
        register(IdentityCodec)
        register(GzipCodec)
        register(DeflateCodec)
        for (c in extraCodecs) {
            register(c)
        }
    }

    private fun register(codec: CompressionCodec) {
        codecs[codec.name.trim().lowercase()] = codec
    }

    fun get(name: String?): CompressionCodec? {
        if (name.isNullOrBlank()) return IdentityCodec
        return codecs[name.trim().lowercase()]
    }

    fun acceptEncodingHeaderValue(): String {
        return codecs.keys.filter { it != "identity" }.joinToString(", ")
    }

    fun negotiateResponseCodec(
        preferredEncoding: String?,
        clientAcceptEncoding: String?,
    ): CompressionCodec {
        if (preferredEncoding.isNullOrBlank() || preferredEncoding.equals("identity", ignoreCase = true)) {
            return IdentityCodec
        }
        val preferred = get(preferredEncoding) ?: return IdentityCodec
        if (clientAcceptEncoding.isNullOrBlank()) {
            return IdentityCodec
        }
        val accepted =
            clientAcceptEncoding
                .split(",")
                .map { it.substringBefore(";").trim().lowercase() }
                .toSet()
        return if (preferred.name.lowercase() in accepted || "*" in accepted) {
            preferred
        } else {
            IdentityCodec
        }
    }
}
