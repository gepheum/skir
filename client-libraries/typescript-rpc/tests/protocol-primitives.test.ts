import { describe, it } from "mocha";
import assert from "node:assert/strict";
import {
  arraySerializer,
  primitiveSerializer,
  ServiceError,
  Timestamp,
} from "skir-client";
import {
  BROTLI_CODEC,
  CompressionRegistry,
  DEFLATE_CODEC,
  GZIP_CODEC,
} from "../src/compression.js";
import {
  AsyncPushQueue,
  decodeEndStreamPayload,
  encodeEndStreamFrame,
  encodeEnvelopeFrame,
  FRAME_FLAG_COMPRESSED,
  FRAME_FLAG_END_STREAM,
  FrameDecoder,
  isFramedContentType,
  type DecodedFrame,
} from "../src/framing.js";
import {
  headersFromFetchHeaders,
  headersFromIncomingHeaders,
  headersFromWireMultiMap,
  headersToOutgoingHttpHeaders,
  headersToWireMultiMap,
  mergeHeaders,
  overrideHeaders,
  toHeaders,
} from "../src/headers.js";
import { HealthRegistry } from "../src/health.js";
import { RpcError, type RpcErrorCode } from "../src/index.js";
import {
  attachPackedErrorDetails,
  decodeErrorDetailsWire,
  decodeStatusMessage,
  encodeErrorDetailsWire,
  encodeStatusMessage,
  getPackedErrorDetails,
  httpStatusToRpcErrorCode,
  packErrorDetail,
  parseRpcStatusCode,
  rpcErrorCodeToHttpStatus,
  rpcStatusCodeToWireNumber,
  serviceErrorToRpcError,
} from "../src/status.js";
import {
  deadlineToEpochMillis,
  formatTimeoutHeader,
  parseTimeoutHeader,
  resolveEffectiveDeadlineMs,
} from "../src/timeout.js";
import { WEB_DEFLATE_CODEC, WEB_GZIP_CODEC } from "../src/web-compression.js";

describe("SkirRPC protocol primitives", () => {
  describe("Web Headers wire helpers", () => {
    it("normalizes keys case-insensitively, overrides keys, and converts multi-values", () => {
      const headers = toHeaders({
        Authorization: "Bearer abc",
        "X-Tag": ["a", "b"],
      });
      assert.equal(headers.get("authorization"), "Bearer abc");
      assert.equal(headers.get("x-tag"), "a, b");

      const overridden = overrideHeaders(headers, {
        authorization: "Bearer xyz",
      });
      assert.equal(overridden.get("authorization"), "Bearer xyz");
      assert.equal(overridden.get("x-tag"), "a, b");

      const outgoing = headersToOutgoingHttpHeaders(overridden);
      assert.equal(outgoing["authorization"], "Bearer xyz");

      const roundTripped = headersFromIncomingHeaders({
        authorization: "Bearer xyz",
        ":status": "200",
        "skir-status": "0",
      });
      assert.equal(roundTripped.get("authorization"), "Bearer xyz");
      assert.equal(roundTripped.has("skir-status"), false);

      const wireMulti = headersToWireMultiMap(overridden);
      const fromMulti = headersFromWireMultiMap(wireMulti);
      assert.equal(fromMulti.get("x-tag"), "a, b");
    });

    it("filters reserved protocol headers when emitting wire headers", () => {
      const headers = toHeaders({
        "x-custom": "ok",
        "content-type": "evil/override",
        "skir-status": "0",
      });
      const out = headersToOutgoingHttpHeaders(headers);
      assert.deepEqual(out, { "x-custom": "ok" });
    });
  });

  describe("RpcErrorCode, RpcError & typed error details", () => {
    it("maps HTTP status codes and ServiceError bidirectionally", () => {
      assert.equal(httpStatusToRpcErrorCode(400), "invalid_argument");
      assert.equal(httpStatusToRpcErrorCode(401), "unauthenticated");
      assert.equal(httpStatusToRpcErrorCode(403), "permission_denied");
      assert.equal(httpStatusToRpcErrorCode(404), "not_found");
      assert.equal(httpStatusToRpcErrorCode(429), "resource_exhausted");
      assert.equal(httpStatusToRpcErrorCode(503), "unavailable");
      assert.equal(rpcErrorCodeToHttpStatus("not_found"), 404);
      assert.equal(rpcStatusCodeToWireNumber("ok"), 0);
      assert.equal(rpcStatusCodeToWireNumber("deadline_exceeded"), 4);

      const svcErr = new ServiceError({
        statusCode: 403,
        desc: "Forbidden",
        message: "admin role required",
      });
      const rpcErr = serviceErrorToRpcError(svcErr);
      assert.equal(rpcErr.code, "permission_denied");
      assert.equal(rpcErr.message, "admin role required");
    });

    it("packs, wire-encodes, and decodes typed Skir error details", () => {
      const strListSer = arraySerializer(primitiveSerializer("string"));
      const intSer = primitiveSerializer("int32");

      const err = new RpcError("invalid_argument", "validation failed")
        .withDetail(strListSer, ["email invalid", "age negative"])
        .withDetail(intSer, 42);

      const wire = encodeErrorDetailsWire(getPackedErrorDetails(err));
      const decodedDetails = decodeErrorDetailsWire(wire);
      const received = attachPackedErrorDetails(
        new RpcError(err.code, err.message),
        decodedDetails,
      );

      assert.deepEqual(received.getDetail(strListSer), [
        "email invalid",
        "age negative",
      ]);
      assert.equal(received.getDetail(intSer), 42);
      assert.equal(received.getDetail(primitiveSerializer("bool")), undefined);
    });
  });

  describe("5-byte envelope framing, 0x02 End-Of-Stream frames & compression", () => {
    it("reassembles message and end-stream frames across 1-byte chunks and coalesced buffers", async () => {
      const p1 = new TextEncoder().encode("first message");
      const p2 = new Uint8Array(0);
      const p3 = new TextEncoder().encode("third message with 🐒 emoji");

      const trailers = new Headers({ "x-final": "done" });
      const detail = packErrorDetail(primitiveSerializer("string"), "hint-val");

      const f1 = await encodeEnvelopeFrame(p1, {});
      const f2 = await encodeEnvelopeFrame(p2, {});
      const f3 = await encodeEnvelopeFrame(p3, {});
      const endFrame = await encodeEndStreamFrame({
        code: "aborted",
        message: "stream aborted",
        details: [detail],
        trailers,
      });

      assert.equal(endFrame[0], FRAME_FLAG_END_STREAM);

      const combined = Buffer.concat([f1, f2, f3, endFrame]);
      const decoder = new FrameDecoder({});
      const out: DecodedFrame[] = [];

      // Trickle first 11 bytes one byte at a time, then push the rest at once.
      for (let i = 0; i < 11; i++) {
        out.push(...(await decoder.push(combined.subarray(i, i + 1))));
      }
      out.push(...(await decoder.push(combined.subarray(11))));
      decoder.finish();

      assert.equal(out.length, 4);
      assert.deepEqual(out[0], { kind: "message", payload: p1 });
      assert.deepEqual(out[1], { kind: "message", payload: p2 });
      assert.deepEqual(out[2], { kind: "message", payload: p3 });
      assert.equal(out[3]?.kind, "end-stream");
      if (out[3]?.kind === "end-stream" && out[3].envelope.code !== "ok") {
        assert.equal(out[3].envelope.code, "aborted");
        assert.equal(out[3].envelope.message, "stream aborted");
        assert.equal(out[3].envelope.trailers.get("x-final"), "done");
        const reconstructedErr = attachPackedErrorDetails(
          new RpcError(out[3].envelope.code, out[3].envelope.message),
          out[3].envelope.details,
        );
        assert.equal(
          reconstructedErr.getDetail(primitiveSerializer("string")),
          "hint-val",
        );
      }

      // Rejects any frame arriving after 0x02 end-of-stream frame
      await assert.rejects(
        () => decoder.push(f1),
        (err: unknown) => err instanceof RpcError && err.code === "internal",
      );
    });

    it("compresses and decompresses payloads with Node codecs (gzip, deflate, br) and Web CompressionStream codecs", async () => {
      const registry = new CompressionRegistry();
      const repeated = new TextEncoder().encode(
        "SkirRPC HTTP2-Streaming!".repeat(80),
      );

      for (const codec of [
        GZIP_CODEC,
        DEFLATE_CODEC,
        BROTLI_CODEC,
        WEB_GZIP_CODEC,
        WEB_DEFLATE_CODEC,
      ]) {
        if (
          codec === GZIP_CODEC ||
          codec === DEFLATE_CODEC ||
          codec === BROTLI_CODEC
        ) {
          assert.equal(registry.get(codec.name), codec);
        }
        const frame = await encodeEnvelopeFrame(repeated, {
          codec,
          minCompressionBytes: 64,
        });
        assert.equal(frame[0], FRAME_FLAG_COMPRESSED);
        assert.ok(frame.byteLength < repeated.byteLength);

        const decoder = new FrameDecoder({ codec });
        const decoded = await decoder.push(frame);
        decoder.finish();
        assert.equal(decoded.length, 1);
        assert.deepEqual(decoded[0], { kind: "message", payload: repeated });
      }
    });

    it("guards against decompression bombs exceeding maxReceiveMessageBytes (Node & Web codecs)", async () => {
      const payload = new Uint8Array(4096).fill(65);
      for (const codec of [GZIP_CODEC, WEB_GZIP_CODEC]) {
        const compressedFrame = await encodeEnvelopeFrame(payload, {
          codec,
          minCompressionBytes: 1,
        });
        const strictDecoder = new FrameDecoder({
          codec,
          maxReceiveMessageBytes: 512,
        });
        await assert.rejects(
          () => strictDecoder.push(compressedFrame),
          (err: unknown) =>
            err instanceof RpcError && err.code === "resource_exhausted",
        );
      }
    });

    it("detects truncated frames at EOF with DATA_LOSS", async () => {
      const payload = new TextEncoder().encode("hello world");
      const frame = await encodeEnvelopeFrame(payload, {});
      const decoder = new FrameDecoder({});
      await decoder.push(frame.subarray(0, frame.byteLength - 2));
      assert.throws(
        () => decoder.finish(),
        (err: unknown) => err instanceof RpcError && err.code === "data_loss",
      );
    });
  });

  describe("Timeout & deadline helpers", () => {
    it("formats and parses timeout headers across units", () => {
      assert.equal(formatTimeoutHeader(250), "250m");
      assert.equal(parseTimeoutHeader("250m"), 250);
      assert.equal(parseTimeoutHeader("3S"), 3_000);
      assert.equal(parseTimeoutHeader("2M"), 120_000);
      assert.equal(parseTimeoutHeader("1H"), 3_600_000);
      assert.equal(parseTimeoutHeader("500u"), 1);
      assert.equal(parseTimeoutHeader("invalid"), undefined);
    });

    it("picks the earliest deadline when cascading parent context and call timeout", () => {
      const now = Date.now();
      const effective = resolveEffectiveDeadlineMs({
        timeoutMs: 5_000,
        parentDeadlineEpochMs: now + 800,
      });
      assert.equal(effective, now + 800);
      assert.equal(deadlineToEpochMillis(123456), 123456);
      assert.equal(deadlineToEpochMillis(new Date(789000)), 789000);
      assert.equal(
        deadlineToEpochMillis(Timestamp.fromUnixMillis(456000)),
        456000,
      );
    });
  });

  describe("Edge cases: Headers filtering, status parsing, AsyncPushQueue backpressure, and HealthRegistry", () => {
    it("strips reserved headers and merges Fetch/incoming Headers cleanly", () => {
      const fetchHeaders = new Headers({
        "X-Region": "us-east1",
        "skir-encoding": "gzip",
      });
      const fromFetch = headersFromFetchHeaders(fetchHeaders);
      assert.equal(fromFetch.has("skir-encoding"), false);
      const merged = mergeHeaders(fromFetch, { "x-region": "eu-west1" });
      assert.equal(merged.get("x-region"), "us-east1, eu-west1");
    });

    it("handles status parsing, multiple error details, percent-encoded messages, and malformed frames", async () => {
      assert.equal(parseRpcStatusCode(undefined), "unknown");
      assert.equal(parseRpcStatusCode(""), "unknown");
      assert.equal(parseRpcStatusCode("99"), "unknown");
      assert.equal(parseRpcStatusCode(-1), "unknown");
      assert.equal(parseRpcStatusCode("abc"), "unknown");
      assert.equal(parseRpcStatusCode(0), "ok");
      assert.equal(parseRpcStatusCode("5"), "not_found");
      assert.equal(parseRpcStatusCode(16), "unauthenticated");
      assert.equal(parseRpcStatusCode("NOT_FOUND"), "not_found");

      // Invalid runtime code coerces to "unknown"; getDetails returns all matching details
      const strSer = primitiveSerializer("string");
      const err = new RpcError("ok" as unknown as RpcErrorCode, "coerced")
        .withDetail(strSer, "first")
        .withDetail(strSer, "second");
      assert.equal(err.code, "unknown");
      assert.deepEqual(err.getDetails(strSer), ["first", "second"]);

      // Status message percent-encoding round-trip (UTF-8 + literal '%')
      const rawMsg = "100% failed: café 🐒\nline2";
      const encodedMsg = encodeStatusMessage(rawMsg);
      assert.doesNotMatch(encodedMsg, /\n|🐒/);
      assert.equal(decodeStatusMessage(encodedMsg), rawMsg);

      // Content-Type detection
      assert.equal(isFramedContentType("application/skir"), true);
      assert.equal(
        isFramedContentType("APPLICATION/SKIR; charset=utf-8"),
        true,
      );
      assert.equal(isFramedContentType("application/json"), false);
      assert.equal(isFramedContentType(undefined), false);

      // Outbound size limit & malformed End-Of-Stream / unknown flags
      await assert.rejects(
        () =>
          encodeEnvelopeFrame(new Uint8Array(100), { maxSendMessageBytes: 50 }),
        (e: unknown) =>
          e instanceof RpcError && e.code === "resource_exhausted",
      );

      assert.throws(
        () => decodeEndStreamPayload(new TextEncoder().encode("[1,2,3]")),
        (e: unknown) => e instanceof RpcError && e.code === "internal",
      );
      assert.throws(
        () =>
          decodeEndStreamPayload(
            new TextEncoder().encode('{"code":3,"details":"!!!invalid_b64"}'),
          ),
        (e: unknown) => e instanceof RpcError && e.code === "internal",
      );

      const unknownFlagFrame = new Uint8Array([0x04, 0, 0, 0, 0]);
      await assert.rejects(
        () => new FrameDecoder({}).push(unknownFlagFrame),
        (e: unknown) => e instanceof RpcError && e.code === "internal",
      );

      const unnegotiatedCompressed = new Uint8Array([0x01, 0, 0, 0, 1, 0]);
      await assert.rejects(
        () => new FrameDecoder({}).push(unnegotiatedCompressed),
        (e: unknown) => e instanceof RpcError && e.code === "internal",
      );
    });

    it("enforces AsyncPushQueue.pushAsync backpressure and pre-aborted HealthRegistry watch cleanup", async () => {
      let pausedCount = 0;
      let resumedCount = 0;
      const queue = new AsyncPushQueue<number>({
        highWaterMark: 2,
        onPause: (): void => {
          pausedCount++;
        },
        onResume: (): void => {
          resumedCount++;
        },
      });

      await queue.pushAsync(1); // buffer=1 (<2), resolves immediately
      let secondResolved = false;
      const secondPush = queue.pushAsync(2).then(() => {
        secondResolved = true;
      });
      await Promise.resolve();
      assert.equal(pausedCount, 1);
      assert.equal(secondResolved, false);

      const iter = queue[Symbol.asyncIterator]();
      assert.deepEqual(await iter.next(), { value: 1, done: false });
      await secondPush;
      assert.equal(secondResolved, true);
      assert.equal(resumedCount, 1);
      assert.deepEqual(await iter.next(), { value: 2, done: false });

      // Pre-aborted HealthRegistry.handleWatch exits immediately without hanging
      const health = new HealthRegistry();
      const ac = new AbortController();
      ac.abort();
      const watched: string[] = [];
      for await (const s of health.handleWatch("svc", { signal: ac.signal })) {
        watched.push(s);
      }
      assert.deepEqual(watched, []);
    });
  });
});
