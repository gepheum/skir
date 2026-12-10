package build.skir.rpc

import build.skir.Serializers
import build.skir.UnrecognizedValuesPolicy
import build.skir.service.Headers
import build.skir.service.PackedErrorDetail
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.nio.charset.StandardCharsets

class WireProtocolTest {
    @Test
    fun `FrameDecoder reassembles 1-byte chunks with gzip compression and end-of-stream envelope`() {
        val payload1 = "hello ".repeat(100).toByteArray(StandardCharsets.UTF_8)
        val payload2 = "short".toByteArray(StandardCharsets.UTF_8)

        val f1 = encodeEnvelopeFrame(payload1, codec = GzipCodec, minCompressionBytes = 32)
        // Compressed flag 0x01 set on f1, unset on f2
        assertThat(f1[0].toInt() and FRAME_FLAG_COMPRESSED).isEqualTo(FRAME_FLAG_COMPRESSED)

        val f2 = encodeEnvelopeFrame(payload2, codec = GzipCodec, minCompressionBytes = 32)
        assertThat(f2[0].toInt() and FRAME_FLAG_COMPRESSED).isEqualTo(0)

        val details = listOf(PackedErrorDetail("primitive:string", "\"bad\"".toByteArray(StandardCharsets.UTF_8)))
        val endFrame =
            encodeEndStreamFrame(
                EndStreamEnvelope(
                    errorCode = RpcErrorCode.INVALID_ARGUMENT,
                    trailers = Headers.of("X-Trail" to "v1", "x-trail" to "v2", "skir-status" to "ignored"),
                    message = "Invalid input: 100%",
                    details = details,
                ),
                codec = GzipCodec,
                minCompressionBytes = 16,
            )

        val combined = f1 + f2 + endFrame
        val decoder = FrameDecoder(maxReceiveMessageBytes = 64 * 1024, codec = GzipCodec)
        val decoded = ArrayList<DecodedFrame>()
        for (b in combined) {
            decoded.addAll(decoder.push(byteArrayOf(b)))
        }
        decoder.finish()

        assertThat(decoded).hasSize(3)
        assertThat((decoded[0] as DecodedFrame.Message).payload).isEqualTo(payload1)
        assertThat((decoded[1] as DecodedFrame.Message).payload).isEqualTo(payload2)
        val eos = (decoded[2] as DecodedFrame.EndStream).envelope
        assertThat(eos.errorCode).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
        assertThat(eos.message).isEqualTo("Invalid input: 100%")
        assertThat(eos.trailers.getAll("x-trail")).containsExactly("v1", "v2").inOrder()
        assertThat(eos.trailers.has("skir-status")).isFalse()
        assertThat(eos.details).containsExactlyElementsIn(details)
    }

    @Test
    fun `FrameDecoder rejects zip bombs exceeding maxReceiveMessageBytes`() {
        val huge = ByteArray(32_768) { 'A'.code.toByte() }
        val compressedFrame = encodeEnvelopeFrame(huge, codec = DeflateCodec, minCompressionBytes = 16)
        val decoder = FrameDecoder(maxReceiveMessageBytes = 4096, codec = DeflateCodec)

        val err =
            assertThrows<RpcException> {
                decoder.push(compressedFrame)
            }
        assertThat(err.code).isEqualTo(RpcErrorCode.RESOURCE_EXHAUSTED)
    }

    @Test
    fun `timeout header and status message encoding round-trip`() {
        assertThat(formatTimeoutHeader(250)).isEqualTo("250m")
        assertThat(parseTimeoutHeader("250m")).isEqualTo(250L)
        assertThat(parseTimeoutHeader("5S")).isEqualTo(5000L)
        assertThat(parseTimeoutHeader("2M")).isEqualTo(120_000L)
        assertThat(parseTimeoutHeader("1H")).isEqualTo(3_600_000L)
        assertThat(parseTimeoutHeader("1500u")).isEqualTo(2L)

        val msg = "Error 50%: café\nline2"
        val encoded = encodeStatusMessage(msg)
        assertThat(encoded).doesNotContain("\n")
        assertThat(decodeStatusMessage(encoded)).isEqualTo(msg)
    }

    @Test
    fun `AsyncPushQueue applies high and low water-mark backpressure`() =
        runBlocking {
            var pauses = 0
            var resumes = 0
            val queue =
                AsyncPushQueue<Int>(
                    highWaterMark = 4,
                    onPause = { pauses++ },
                    onResume = { resumes++ },
                )

            val producer =
                async {
                    for (i in 1..6) {
                        queue.pushSuspending(i)
                    }
                    queue.close()
                }

            delay(30)
            // Producer should be paused after pushing 4 items
            assertThat(pauses).isEqualTo(1)
            assertThat(producer.isCompleted).isFalse()

            val items = queue.asFlow().take(6).toList()
            producer.await()
            assertThat(items).containsExactly(1, 2, 3, 4, 5, 6).inOrder()
            assertThat(resumes).isAtLeast(1)
        }

    @Test
    fun `serializeMessage uses Skir binary and deserializeMessage accepts binary and JSON with depth limit`() {
        val ser = Serializers.list(Serializers.list(Serializers.int32))
        val value = listOf(listOf(1, 2), listOf(3))
        val encoded = serializeMessage(ser, value)
        assertThat(String(encoded.copyOfRange(0, 4), StandardCharsets.US_ASCII)).isEqualTo("skir")
        assertThat(deserializeMessage(ser, encoded, UnrecognizedValuesPolicy.DROP)).isEqualTo(value)

        val jsonBytes = "[[1,2],[3]]".toByteArray(StandardCharsets.UTF_8)
        assertThat(deserializeMessage(ser, jsonBytes, UnrecognizedValuesPolicy.DROP)).isEqualTo(value)

        // Depth limit enforced on both binary and JSON
        val decodedAtLimit =
            deserializeMessage(ser, encoded, UnrecognizedValuesPolicy.DROP, maxNestingDepth = 2)
        assertThat(decodedAtLimit).isEqualTo(value)
        val binErr =
            assertThrows<RpcException> {
                deserializeMessage(ser, encoded, UnrecognizedValuesPolicy.DROP, maxNestingDepth = 1)
            }
        assertThat(binErr.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)

        val jsonErr =
            assertThrows<RpcException> {
                deserializeMessage(ser, jsonBytes, UnrecognizedValuesPolicy.DROP, maxNestingDepth = 1)
            }
        assertThat(jsonErr.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
    }
}
