import type { Serializer } from "skir-client";
import { decodeUtf8, encodeUtf8 } from "./base64.js";
import { headersFromWireMultiMap, headersToWireMultiMap } from "./headers.js";
import {
  decodeErrorDetailsBase64,
  encodeErrorDetailsBase64,
  parseRpcStatusCode,
  RpcError,
  rpcStatusCodeToWireNumber,
  type PackedErrorDetail,
  type RpcStatusCode,
} from "./status.js";
import { IDENTITY_CODEC, type CompressionCodec } from "./web-compression.js";

/** Default maximum uncompressed message payload size (4 MiB, matching gRPC). */
export const DEFAULT_MAX_MESSAGE_BYTES = 4 * 1024 * 1024;

/** Default minimum payload size (bytes) before applying message compression. */
export const DEFAULT_MIN_COMPRESSION_BYTES = 256;

/** Frame flag bit 0 (`0x01`): payload is compressed with negotiated `skir-encoding`. */
export const FRAME_FLAG_COMPRESSED = 0x01;

/**
 * Frame flag bit 1 (`0x02`): terminal End-Of-Stream status & trailing metadata
 * JSON envelope frame (`{ code, message?, details?, trailers? }`).
 */
export const FRAME_FLAG_END_STREAM = 0x02;

/** Canonical MIME content-type for SkirRPC framed streams. */
export const CONTENT_TYPE_SKIR = "application/skir";

/** Terminal End-Of-Stream status & trailing headers decoded from a `0x02` frame. */
export interface EndStreamEnvelope {
  readonly code: RpcStatusCode;
  readonly message?: string;
  readonly details?: readonly PackedErrorDetail[];
  readonly trailers: Headers;
}

/** Discriminated union emitted by {@link FrameDecoder.push}. */
export type DecodedFrame =
  | { readonly kind: "message"; readonly payload: Uint8Array }
  | { readonly kind: "end-stream"; readonly envelope: EndStreamEnvelope };

/**
 * Returns `true` if `contentType` identifies a SkirRPC framed stream
 * (`application/skir`), or `false` otherwise (e.g., HTTP/1.1 unary
 * `text/plain` or `application/json`).
 */
export function isFramedContentType(contentType: string | undefined): boolean {
  if (!contentType) {
    return false;
  }
  const mediaType = contentType.split(";")[0]?.trim().toLowerCase();
  return mediaType === CONTENT_TYPE_SKIR;
}

/** Serializes a typed Skir message to Skir binary payload bytes. */
export function serializeMessage<T>(
  serializer: Serializer<T>,
  value: T,
): Uint8Array {
  return new Uint8Array(serializer.toBytes(value).toBuffer());
}

/**
 * Deserializes raw uncompressed payload bytes into a typed Skir message via
 * `serializer.fromBytes()` (which accepts both UTF-8 JSON and Skir binary).
 */
export function deserializeMessage<T>(
  serializer: Serializer<T>,
  payload: Uint8Array,
  keepUnrecognizedValues: boolean,
  maxNestingDepth?: number,
): T {
  const keep = keepUnrecognizedValues ? "keep-unrecognized-values" : undefined;
  try {
    const ab =
      payload.byteOffset === 0 &&
      payload.byteLength === payload.buffer.byteLength &&
      payload.buffer instanceof ArrayBuffer
        ? payload.buffer
        : (payload.buffer.slice(
            payload.byteOffset,
            payload.byteOffset + payload.byteLength,
          ) as ArrayBuffer);
    return serializer.fromBytes(ab, keep, maxNestingDepth);
  } catch (err) {
    throw new RpcError(
      "invalid_argument",
      `Failed to decode Skir message: ${err}`,
      { cause: err },
    );
  }
}

/**
 * Encodes an uncompressed message buffer into a 5-byte length-prefixed
 * envelope frame (`[flags: u8][length: u32 BE][payload]`).
 */
export async function encodeEnvelopeFrame(
  uncompressedPayload: Uint8Array,
  options: {
    readonly codec?: CompressionCodec;
    readonly minCompressionBytes?: number;
    readonly maxSendMessageBytes?: number;
  },
): Promise<Uint8Array> {
  const maxBytes = options.maxSendMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
  if (uncompressedPayload.byteLength > maxBytes) {
    throw new RpcError(
      "resource_exhausted",
      `Outbound message size (${uncompressedPayload.byteLength} bytes) exceeds maximum (${maxBytes} bytes)`,
    );
  }

  const codec = options.codec ?? IDENTITY_CODEC;
  const minCompress =
    options.minCompressionBytes ?? DEFAULT_MIN_COMPRESSION_BYTES;
  let flags = 0;
  let wirePayload = uncompressedPayload;

  if (
    codec.name !== "identity" &&
    uncompressedPayload.byteLength >= minCompress
  ) {
    wirePayload = await codec.compress(uncompressedPayload);
    flags |= FRAME_FLAG_COMPRESSED;
  }

  return buildRawFrame(flags, wirePayload);
}

/**
 * Encodes a terminal `0x02` End-Of-Stream status & trailing metadata envelope frame.
 */
export async function encodeEndStreamFrame(
  envelope: EndStreamEnvelope,
  options?: {
    readonly codec?: CompressionCodec;
    readonly minCompressionBytes?: number;
    readonly maxSendMessageBytes?: number;
  },
): Promise<Uint8Array> {
  const wireObj: EndStreamWireJson = {
    code: rpcStatusCodeToWireNumber(envelope.code),
  };
  if (envelope.message !== undefined && envelope.message !== "") {
    wireObj.message = envelope.message;
  }
  if (envelope.details && envelope.details.length > 0) {
    wireObj.details = encodeErrorDetailsBase64(envelope.details);
  }
  const multi = headersToWireMultiMap(envelope.trailers);
  if (Object.keys(multi).length > 0) {
    wireObj.trailers = multi;
  }

  const uncompressedPayload = encodeUtf8(JSON.stringify(wireObj));
  const maxBytes = options?.maxSendMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
  if (uncompressedPayload.byteLength > maxBytes) {
    throw new RpcError(
      "resource_exhausted",
      `End-of-stream frame (${uncompressedPayload.byteLength} bytes) exceeds maximum (${maxBytes} bytes)`,
    );
  }

  const codec = options?.codec ?? IDENTITY_CODEC;
  const minCompress =
    options?.minCompressionBytes ?? DEFAULT_MIN_COMPRESSION_BYTES;
  let flags = FRAME_FLAG_END_STREAM;
  let wirePayload = uncompressedPayload;

  if (
    codec.name !== "identity" &&
    uncompressedPayload.byteLength >= minCompress
  ) {
    wirePayload = await codec.compress(uncompressedPayload);
    flags |= FRAME_FLAG_COMPRESSED;
  }

  return buildRawFrame(flags, wirePayload);
}

/** Decodes an uncompressed `0x02` End-Of-Stream JSON payload into an {@link EndStreamEnvelope}. */
export function decodeEndStreamPayload(payload: Uint8Array): EndStreamEnvelope {
  let parsed: EndStreamWireJson;
  try {
    parsed = JSON.parse(decodeUtf8(payload)) as EndStreamWireJson;
  } catch (err) {
    throw new RpcError(
      "internal",
      `Invalid JSON in SkirRPC end-of-stream frame: ${err}`,
      { cause: err },
    );
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new RpcError(
      "internal",
      "Malformed SkirRPC end-of-stream frame payload",
    );
  }
  const code = parseRpcStatusCode(parsed.code);
  const message =
    typeof parsed.message === "string" ? parsed.message : undefined;
  let details: readonly PackedErrorDetail[] | undefined;
  if (typeof parsed.details === "string" && parsed.details.length > 0) {
    try {
      details = decodeErrorDetailsBase64(parsed.details);
    } catch (err) {
      throw new RpcError(
        "internal",
        `Malformed error details in end-of-stream frame: ${err}`,
        { cause: err },
      );
    }
  }
  const trailers = headersFromWireMultiMap(parsed.trailers);
  return {
    code,
    message,
    details,
    trailers,
  };
}

/**
 * Stateful streaming decoder for 5-byte length-prefixed SkirRPC frames.
 * Handles arbitrary TCP/HTTP chunk splits, decompression, `0x02` End-Of-Stream
 * envelopes, and enforces size limits prior to full frame allocation.
 */
export class FrameDecoder {
  private chunks: Uint8Array[] = [];
  private bufferedBytes = 0;
  private endStreamReceived = false;
  private readonly maxReceiveMessageBytes: number;
  private readonly codec: CompressionCodec;

  constructor(options: {
    readonly maxReceiveMessageBytes?: number;
    readonly codec?: CompressionCodec;
  }) {
    this.maxReceiveMessageBytes =
      options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
    this.codec = options.codec ?? IDENTITY_CODEC;
  }

  get hasReceivedEndStream(): boolean {
    return this.endStreamReceived;
  }

  /** Pushes an incoming `DATA` chunk and returns all complete decoded frames. */
  async push(chunk: Uint8Array): Promise<DecodedFrame[]> {
    if (chunk.byteLength === 0) {
      return [];
    }
    const pureChunk = new Uint8Array(
      chunk.buffer,
      chunk.byteOffset,
      chunk.byteLength,
    );
    this.chunks.push(pureChunk);
    this.bufferedBytes += pureChunk.byteLength;

    const frames: DecodedFrame[] = [];
    while (this.bufferedBytes >= 5) {
      if (this.endStreamReceived) {
        throw new RpcError(
          "internal",
          "Received trailing frame after SkirRPC end-of-stream frame",
        );
      }

      const header = this.peekHeader();
      const headerView = new DataView(
        header.buffer,
        header.byteOffset,
        header.byteLength,
      );
      const flags = headerView.getUint8(0);
      const length = headerView.getUint32(1, false);

      if ((flags & ~KNOWN_FRAME_FLAGS) !== 0) {
        throw new RpcError(
          "internal",
          `Unsupported envelope frame flags: 0x${flags.toString(16)}`,
        );
      }
      if (length > this.maxReceiveMessageBytes) {
        throw new RpcError(
          "resource_exhausted",
          `Inbound frame size (${length} bytes) exceeds maximum (${this.maxReceiveMessageBytes} bytes)`,
        );
      }
      if (this.bufferedBytes < 5 + length) {
        break;
      }

      const rawFrame = this.consumeBytes(5 + length);
      const payloadSlice = rawFrame.subarray(5, 5 + length);

      let uncompressed: Uint8Array;
      if ((flags & FRAME_FLAG_COMPRESSED) !== 0) {
        if (this.codec.name === "identity") {
          throw new RpcError(
            "internal",
            "Received compressed frame without a negotiated skir-encoding header",
          );
        }
        uncompressed = await this.codec.decompress(
          payloadSlice,
          this.maxReceiveMessageBytes,
        );
      } else {
        uncompressed = payloadSlice;
      }

      if ((flags & FRAME_FLAG_END_STREAM) !== 0) {
        this.endStreamReceived = true;
        frames.push({
          kind: "end-stream",
          envelope: decodeEndStreamPayload(uncompressed),
        });
      } else {
        frames.push({
          kind: "message",
          payload: uncompressed,
        });
      }
    }
    return frames;
  }

  /** Must be called at stream `end` to ensure no partial trailing bytes remain. */
  finish(): void {
    if (this.bufferedBytes > 0) {
      throw new RpcError(
        "data_loss",
        `Truncated SkirRPC frame at end of stream (${this.bufferedBytes} trailing bytes)`,
      );
    }
  }

  private peekHeader(): Uint8Array {
    const first = this.chunks[0]!;
    if (first.byteLength >= 5) {
      return first.subarray(0, 5);
    }
    const header = new Uint8Array(5);
    let copied = 0;
    for (const c of this.chunks) {
      const toCopy = Math.min(5 - copied, c.byteLength);
      header.set(c.subarray(0, toCopy), copied);
      copied += toCopy;
      if (copied === 5) {
        break;
      }
    }
    return header;
  }

  private consumeBytes(count: number): Uint8Array {
    const first = this.chunks[0]!;
    if (first.byteLength === count) {
      this.chunks.shift();
      this.bufferedBytes -= count;
      return first;
    }
    if (first.byteLength > count) {
      const head = first.subarray(0, count);
      this.chunks[0] = first.subarray(count);
      this.bufferedBytes -= count;
      return head;
    }
    const out = new Uint8Array(count);
    let offset = 0;
    while (offset < count) {
      const c = this.chunks[0]!;
      const needed = count - offset;
      if (c.byteLength <= needed) {
        out.set(c, offset);
        offset += c.byteLength;
        this.chunks.shift();
      } else {
        out.set(c.subarray(0, needed), offset);
        this.chunks[0] = c.subarray(needed);
        offset += needed;
      }
    }
    this.bufferedBytes -= count;
    return out;
  }
}

/**
 * Bounded-backpressure async iterable queue bridging event-driven stream
 * chunks into idiomatic `for await (const msg of stream)` iteration.
 */
export class AsyncPushQueue<T> implements AsyncIterable<T> {
  private readonly buffer: T[] = [];
  private readonly waiters: Array<{
    resolve: (res: IteratorResult<T>) => void;
    reject: (err: unknown) => void;
  }> = [];
  private readonly drainWaiters: Array<{
    resolve: () => void;
    reject: (err: unknown) => void;
  }> = [];
  private ended = false;
  private failure: unknown = undefined;
  private paused = false;
  private readonly highWaterMark: number;
  private readonly lowWaterMark: number;
  private readonly onPause?: () => void;
  private readonly onResume?: () => void;

  constructor(options?: {
    readonly highWaterMark?: number;
    readonly onPause?: () => void;
    readonly onResume?: () => void;
  }) {
    this.highWaterMark = Math.max(2, options?.highWaterMark ?? 16);
    this.lowWaterMark = Math.max(1, Math.floor(this.highWaterMark / 2));
    this.onPause = options?.onPause;
    this.onResume = options?.onResume;
  }

  push(item: T): void {
    if (this.ended || this.failure !== undefined) {
      return;
    }
    const waiter = this.waiters.shift();
    if (waiter) {
      waiter.resolve({ value: item, done: false });
      return;
    }
    this.buffer.push(item);
    if (!this.paused && this.buffer.length >= this.highWaterMark) {
      this.paused = true;
      this.onPause?.();
    }
  }

  /**
   * Pushes an item and awaits consumer drain if the internal buffer has
   * reached `highWaterMark`, or rejects if the queue/signal is closed/aborted.
   */
  async pushAsync(item: T, signal?: AbortSignal): Promise<void> {
    if (signal?.aborted) {
      throw signal.reason instanceof RpcError
        ? signal.reason
        : new RpcError("cancelled", "Stream cancelled");
    }
    if (this.failure !== undefined) {
      throw this.failure;
    }
    if (this.ended) {
      throw new RpcError("failed_precondition", "Stream already closed");
    }
    this.push(item);
    if (!this.paused) {
      return;
    }
    await new Promise<void>((resolve, reject) => {
      const entry = {
        resolve: (): void => {
          signal?.removeEventListener("abort", onAbort);
          resolve();
        },
        reject: (err: unknown): void => {
          signal?.removeEventListener("abort", onAbort);
          reject(err);
        },
      };
      const onAbort = (): void => {
        const idx = this.drainWaiters.indexOf(entry);
        if (idx >= 0) {
          this.drainWaiters.splice(idx, 1);
        }
        reject(
          signal?.reason instanceof RpcError
            ? signal.reason
            : new RpcError("cancelled", "Stream cancelled"),
        );
      };
      this.drainWaiters.push(entry);
      signal?.addEventListener("abort", onAbort, { once: true });
    });
  }

  close(): void {
    if (this.ended || this.failure !== undefined) {
      return;
    }
    this.ended = true;
    while (this.waiters.length > 0) {
      this.waiters
        .shift()!
        .resolve({ value: undefined as unknown as T, done: true });
    }
    while (this.drainWaiters.length > 0) {
      this.drainWaiters.shift()!.resolve();
    }
  }

  abort(err: unknown): void {
    if (this.ended || this.failure !== undefined) {
      return;
    }
    this.failure = err;
    while (this.waiters.length > 0) {
      this.waiters.shift()!.reject(err);
    }
    while (this.drainWaiters.length > 0) {
      this.drainWaiters.shift()!.reject(err);
    }
  }

  [Symbol.asyncIterator](): AsyncIterator<T> {
    return {
      next: (): Promise<IteratorResult<T>> => {
        if (this.buffer.length > 0) {
          const item = this.buffer.shift()!;
          if (this.paused && this.buffer.length <= this.lowWaterMark) {
            this.paused = false;
            this.onResume?.();
            while (this.drainWaiters.length > 0) {
              this.drainWaiters.shift()!.resolve();
            }
          }
          return Promise.resolve({ value: item, done: false });
        }
        if (this.failure !== undefined) {
          return Promise.reject(this.failure);
        }
        if (this.ended) {
          return Promise.resolve({
            value: undefined as unknown as T,
            done: true,
          });
        }
        return new Promise<IteratorResult<T>>((resolve, reject) => {
          this.waiters.push({ resolve, reject });
        });
      },
    };
  }
}

const KNOWN_FRAME_FLAGS = FRAME_FLAG_COMPRESSED | FRAME_FLAG_END_STREAM;

interface EndStreamWireJson {
  code?: number | string;
  message?: string;
  details?: string;
  trailers?: Record<string, string[]>;
}

function buildRawFrame(flags: number, wirePayload: Uint8Array): Uint8Array {
  const frame = new Uint8Array(5 + wirePayload.byteLength);
  const view = new DataView(frame.buffer, frame.byteOffset, frame.byteLength);
  view.setUint8(0, flags);
  view.setUint32(1, wirePayload.byteLength, false);
  frame.set(wirePayload, 5);
  return frame;
}
