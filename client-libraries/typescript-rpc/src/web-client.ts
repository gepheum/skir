import type {
  AnyMethod,
  Method,
  ResponseStreamingMethod,
  Timestamp,
} from "skir-client";
import type {
  ClientInterceptCall,
  ClientInterceptor,
  InterceptedClientStream,
  RetryPolicy,
  ServerStreamingCall,
} from "./client-types.js";
import {
  AsyncPushQueue,
  CONTENT_TYPE_SKIR,
  DEFAULT_MAX_MESSAGE_BYTES,
  DEFAULT_MIN_COMPRESSION_BYTES,
  deserializeMessage,
  encodeEnvelopeFrame,
  FrameDecoder,
  serializeMessage,
  type EndStreamEnvelope,
} from "./framing.js";
import {
  HealthCheckMethod,
  HealthWatchMethod,
  type ServingStatus,
} from "./health.js";
import { Metadata, type MetadataInit } from "./metadata.js";
import {
  attachPackedErrorDetails,
  httpStatusToRpcCode,
  RpcCode,
  RpcError,
} from "./status.js";
import { formatTimeoutHeader, resolveEffectiveDeadlineMs } from "./timeout.js";
import {
  WebCompressionRegistry,
  type CompressionCodec,
} from "./web-compression.js";

export { Metadata, RpcCode, RpcError };
export type {
  ClientInterceptCall,
  ClientInterceptor,
  CompressionCodec,
  InterceptedClientStream,
  MetadataInit,
  RetryPolicy,
  ServerStreamingCall,
  ServingStatus,
};

/** Configuration options for {@link WebRpcClient}. */
export interface WebRpcClientOptions {
  /**
   * Default metadata (or async provider, e.g. OAuth bearer token refresh)
   * attached to every outgoing RPC.
   */
  readonly metadata?:
    | MetadataInit
    | ((method: AnyMethod<any, any>) => Promise<MetadataInit> | MetadataInit);

  /** Client interceptors executed in registration order around every RPC. */
  readonly interceptors?: readonly ClientInterceptor[];

  /** Request payload compression (`"gzip"`, `"deflate"`, `"identity"`). Defaults to `"identity"`. */
  readonly requestCompression?: "identity" | "gzip" | "deflate" | (string & {});

  /** Minimum bytes before compressing a request message. Defaults to `256`. */
  readonly minCompressionBytes?: number;

  /** Custom compression codecs to register alongside Web `gzip` and `deflate`. */
  readonly compressionCodecs?: readonly CompressionCodec[];

  /** Whether to retain unrecognized schema fields/variants in responses. Defaults to `true`. */
  readonly keepUnrecognizedValues?: boolean;

  /** Default per-call timeout in milliseconds if not overridden in `WebCallOptions`. */
  readonly defaultTimeoutMs?: number;

  /** Maximum inbound uncompressed response message size in bytes. Defaults to 4 MiB. */
  readonly maxReceiveMessageBytes?: number;

  /** Maximum outbound uncompressed request message size in bytes. Defaults to 4 MiB. */
  readonly maxSendMessageBytes?: number;

  /** Inbound stream message buffer high-water mark. Defaults to `16`. */
  readonly streamHighWaterMark?: number;

  /** Default unary retry policy. Disabled unless configured. */
  readonly retryPolicy?: RetryPolicy;

  /** Custom `fetch` implementation (defaults to `globalThis.fetch`). */
  readonly fetch?: typeof globalThis.fetch;

  /** Browser `fetch` credentials mode (`"omit"`, `"same-origin"`, `"include"`). */
  readonly credentials?: "omit" | "same-origin" | "include";
}

/** Per-call options passed to methods on {@link WebRpcClient}. */
export interface WebCallOptions {
  readonly metadata?: MetadataInit;
  readonly timeoutMs?: number;
  readonly deadline?: Date | Timestamp | number;
  readonly parentContext?: {
    readonly deadlineEpochMs?: number;
    readonly signal?: AbortSignal;
  };
  readonly signal?: AbortSignal;
  readonly requestCompression?: "identity" | "gzip" | "deflate" | (string & {});
  readonly retryPolicy?: RetryPolicy | false;
  /** Invoked when initial response metadata (headers) arrives from the server. */
  readonly onHeaders?: (headers: Metadata) => void;
  /** Invoked when trailing response metadata arrives at the end of the call. */
  readonly onTrailers?: (trailers: Metadata) => void;
}

/**
 * Browser, Cloudflare Workers, Deno, Bun, and Edge-compatible SkirRPC
 * client built exclusively on standard Web `fetch()`, `ReadableStream`,
 * `AbortController`, and `CompressionStream` (zero `node:*` imports).
 *
 * Supports unary RPCs, real-time server-streaming RPCs, custom headers &
 * trailing metadata (via `0x02` End-Of-Stream frames), typed error details,
 * deadlines, cancellation, retries, compression, and interceptors.
 */
export class WebRpcClient {
  private readonly baseUrl: string;
  private readonly options: WebRpcClientOptions;
  private readonly interceptors: ClientInterceptor[];
  private readonly compressionRegistry: WebCompressionRegistry;
  private readonly fetchImpl: typeof globalThis.fetch;

  constructor(baseUrl: string, options?: WebRpcClientOptions) {
    const parsed = new URL(baseUrl);
    if (parsed.search || parsed.hash) {
      throw new Error(
        `Endpoint URL must not contain query or hash: '${baseUrl}'`,
      );
    }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      throw new Error(
        `Unsupported endpoint protocol '${parsed.protocol}' in '${baseUrl}'`,
      );
    }
    let cleanPath = parsed.pathname || "";
    while (cleanPath.endsWith("/")) {
      cleanPath = cleanPath.slice(0, -1);
    }
    this.baseUrl = `${parsed.origin}${cleanPath}`;
    this.options = options ?? {};
    this.interceptors = options?.interceptors ? [...options.interceptors] : [];
    this.compressionRegistry = new WebCompressionRegistry(
      options?.compressionCodecs,
    );
    const fn = options?.fetch ?? globalThis.fetch;
    if (typeof fn !== "function") {
      throw new Error("globalThis.fetch is not available; pass options.fetch");
    }
    this.fetchImpl = fn.bind(globalThis);
  }

  /** Appends a client interceptor to this client. */
  use(interceptor: ClientInterceptor): this {
    this.interceptors.push(interceptor);
    return this;
  }

  /** Invokes the built-in `skir.health.Check` RPC. */
  async checkHealth(
    service = "",
    options?: WebCallOptions,
  ): Promise<ServingStatus> {
    return (await this.invoke(
      HealthCheckMethod,
      service,
      options,
    )) as ServingStatus;
  }

  /** Subscribes to real-time health status changes via `skir.health.Watch`. */
  watchHealth(
    service = "",
    options?: WebCallOptions,
  ): ServerStreamingCall<ServingStatus> {
    return this.invoke(
      HealthWatchMethod,
      service,
      options,
    ) as ServerStreamingCall<ServingStatus>;
  }

  /**
   * Invokes a unary or server-streaming RPC over `fetch()` + `ReadableStream`,
   * inferring the return type from the method descriptor.
   */
  invoke<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    options?: WebCallOptions,
  ): Promise<Response>;
  invoke<Request, Response>(
    method: ResponseStreamingMethod<Request, Response>,
    request: Request,
    options?: WebCallOptions,
  ): ServerStreamingCall<Response>;
  invoke(
    method: Method<any, any> | ResponseStreamingMethod<any, any>,
    request: any,
    options?: WebCallOptions,
  ): any {
    if (method.responseStream) {
      return this.invokeServerStreamImpl(
        method as ResponseStreamingMethod<any, any>,
        request,
        options,
      );
    } else {
      return this.invokeUnaryImpl(method as Method<any, any>, request, options);
    }
  }

  private async invokeUnaryImpl<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    options?: WebCallOptions,
  ): Promise<Response> {
    const retryPolicy =
      options?.retryPolicy === false
        ? undefined
        : (options?.retryPolicy ?? this.options.retryPolicy);

    const maxAttempts = Math.max(1, retryPolicy?.maxAttempts ?? 1);
    const retryable = new Set<RpcCode>(
      retryPolicy?.retryableStatusCodes ?? [RpcCode.UNAVAILABLE],
    );
    let backoffMs = retryPolicy?.initialBackoffMs ?? 50;
    const maxBackoffMs = retryPolicy?.maxBackoffMs ?? 2_000;
    const multiplier = retryPolicy?.backoffMultiplier ?? 2;
    const useJitter = retryPolicy?.jitter ?? true;

    const overallDeadlineEpochMs = resolveEffectiveDeadlineMs({
      timeoutMs: options?.timeoutMs ?? this.options.defaultTimeoutMs,
      deadline: options?.deadline,
      parentDeadlineEpochMs: options?.parentContext?.deadlineEpochMs,
    });
    const sigA = options?.signal;
    const sigB = options?.parentContext?.signal;
    const combinedSignal =
      sigA && sigB ? AbortSignal.any([sigA, sigB]) : (sigA ?? sigB);

    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        const callOpts: WebCallOptions = {
          ...options,
          deadline: overallDeadlineEpochMs,
          timeoutMs: undefined,
        };
        const stream = await this.executeCallPipeline(
          method,
          singleItemAsyncIterable(request),
          callOpts,
        );
        return await this.collectSingleResponse<Response>(stream, method.name);
      } catch (err) {
        if (
          combinedSignal?.aborted ||
          attempt >= maxAttempts ||
          !(err instanceof RpcError) ||
          !retryable.has(err.code)
        ) {
          throw err;
        }
        const jitterFactor = useJitter ? 0.8 + Math.random() * 0.4 : 1;
        const waitMs = Math.min(
          maxBackoffMs,
          Math.round(backoffMs * jitterFactor),
        );
        if (
          overallDeadlineEpochMs !== undefined &&
          Date.now() + waitMs >= overallDeadlineEpochMs
        ) {
          throw err;
        }
        await sleepWithAbort(waitMs, combinedSignal);
        backoffMs = Math.min(maxBackoffMs, backoffMs * multiplier);
      }
    }
    throw new RpcError(RpcCode.INTERNAL, "Unreachable retry state");
  }

  private invokeServerStreamImpl<Request, Response>(
    method: ResponseStreamingMethod<Request, Response>,
    request: Request,
    options?: WebCallOptions,
  ): ServerStreamingCall<Response> {
    let startedPromise: Promise<InterceptedClientStream> | undefined;
    let cancelledReason: string | undefined;
    let isCancelled = false;

    const ensureStarted = (): Promise<InterceptedClientStream> => {
      if (!startedPromise) {
        startedPromise = this.executeCallPipeline(
          method,
          singleItemAsyncIterable(request),
          options,
        );
        if (isCancelled) {
          void startedPromise.then(
            (s) => s.cancel(cancelledReason),
            () => {},
          );
        }
      }
      return startedPromise;
    };

    return {
      get headers(): Promise<Metadata> {
        return ensureStarted().then((s) => s.headers);
      },
      get trailers(): Promise<Metadata> {
        return ensureStarted().then((s) => s.trailers);
      },
      cancel(reason?: string): void {
        isCancelled = true;
        cancelledReason = reason;
        if (startedPromise) {
          void startedPromise.then(
            (s) => s.cancel(reason),
            () => {},
          );
        }
      },
      async *[Symbol.asyncIterator](): AsyncIterator<Response> {
        const stream = await ensureStarted();
        let completedNormally = false;
        try {
          for await (const item of stream.responses) {
            yield item as Response;
          }
          await Promise.all([stream.headers, stream.trailers]);
          completedNormally = true;
        } finally {
          if (!completedNormally) {
            stream.cancel("Consumer closed async iterator");
          }
        }
      },
    };
  }

  private async collectSingleResponse<Response>(
    stream: InterceptedClientStream,
    methodName: string,
  ): Promise<Response> {
    let responseValue: Response | undefined;
    let gotValue = false;
    for await (const item of stream.responses) {
      if (gotValue) {
        stream.cancel("Received multiple responses for unary call");
        throw new RpcError(
          RpcCode.INTERNAL,
          `Received multiple response messages for '${methodName}'`,
        );
      }
      responseValue = item as Response;
      gotValue = true;
    }
    if (!gotValue) {
      throw new RpcError(
        RpcCode.INTERNAL,
        `Server closed stream without returning a response for '${methodName}'`,
      );
    }
    await Promise.all([stream.headers, stream.trailers]);
    return responseValue as Response;
  }

  private async executeCallPipeline(
    method: AnyMethod<any, any>,
    requests: AsyncIterable<unknown>,
    options?: WebCallOptions,
  ): Promise<InterceptedClientStream> {
    const baseMetaInit =
      typeof this.options.metadata === "function"
        ? await this.options.metadata(method)
        : this.options.metadata;
    const metadata = Metadata.from(baseMetaInit).merge(options?.metadata);

    const deadlineEpochMs = resolveEffectiveDeadlineMs({
      timeoutMs: options?.timeoutMs ?? this.options.defaultTimeoutMs,
      deadline: options?.deadline,
      parentDeadlineEpochMs: options?.parentContext?.deadlineEpochMs,
    });

    const sigA = options?.signal;
    const sigB = options?.parentContext?.signal;
    const combinedSignal =
      sigA && sigB ? AbortSignal.any([sigA, sigB]) : (sigA ?? sigB);

    const callInfo: ClientInterceptCall = {
      method,
      metadata,
      deadlineEpochMs,
      signal: combinedSignal,
    };

    let transportNext = (
      c: ClientInterceptCall,
      reqs: AsyncIterable<unknown>,
    ): InterceptedClientStream => this.invokeFetchTransport(c, reqs, options);

    for (let i = this.interceptors.length - 1; i >= 0; i--) {
      const interceptor = this.interceptors[i]!;
      const downstream = transportNext;
      transportNext = (
        c: ClientInterceptCall,
        reqs: AsyncIterable<unknown>,
      ): InterceptedClientStream => interceptor(c, reqs, downstream);
    }

    const stream = transportNext(callInfo, requests);
    if (options?.onHeaders) {
      const onHeaders = options.onHeaders;
      stream.headers.then(
        (h) => onHeaders(h),
        () => {},
      );
    }
    if (options?.onTrailers) {
      const onTrailers = options.onTrailers;
      stream.trailers.then(
        (t) => onTrailers(t),
        () => {},
      );
    }
    return stream;
  }

  private invokeFetchTransport(
    call: ClientInterceptCall,
    requests: AsyncIterable<unknown>,
    options?: WebCallOptions,
  ): InterceptedClientStream {
    const abortController = new AbortController();
    let deadlineTimer: ReturnType<typeof setTimeout> | undefined;
    let activeReader: ReadableStreamDefaultReader<Uint8Array> | undefined;

    if (call.signal) {
      if (call.signal.aborted) {
        abortController.abort(
          call.signal.reason instanceof RpcError
            ? call.signal.reason
            : new RpcError(RpcCode.CANCELLED, "Call cancelled by AbortSignal"),
        );
      } else {
        call.signal.addEventListener(
          "abort",
          () => {
            abortController.abort(
              call.signal?.reason instanceof RpcError
                ? call.signal.reason
                : new RpcError(
                    RpcCode.CANCELLED,
                    "Call cancelled by AbortSignal",
                  ),
            );
          },
          { once: true },
        );
      }
    }

    if (call.deadlineEpochMs !== undefined) {
      const remainingMs = call.deadlineEpochMs - Date.now();
      if (remainingMs <= 0) {
        abortController.abort(
          new RpcError(RpcCode.DEADLINE_EXCEEDED, "Deadline already expired"),
        );
      } else {
        deadlineTimer = setTimeout(() => {
          abortController.abort(
            new RpcError(
              RpcCode.DEADLINE_EXCEEDED,
              `Deadline exceeded (${remainingMs}ms)`,
            ),
          );
        }, remainingMs);
        unrefIfPossible(deadlineTimer);
      }
    }

    let resolveHeaders!: (m: Metadata) => void;
    let rejectHeaders!: (e: unknown) => void;
    const headersPromise = new Promise<Metadata>((res, rej) => {
      resolveHeaders = res;
      rejectHeaders = rej;
    });
    headersPromise.catch(() => {});

    let resolveTrailers!: (m: Metadata) => void;
    let rejectTrailers!: (e: unknown) => void;
    const trailersPromise = new Promise<Metadata>((res, rej) => {
      resolveTrailers = res;
      rejectTrailers = rej;
    });
    trailersPromise.catch(() => {});

    const responseQueue = new AsyncPushQueue<unknown>({
      highWaterMark: this.options.streamHighWaterMark ?? 16,
    });

    let headersSettled = false;
    let trailersSettled = false;

    const settleFailure = (err: unknown): void => {
      if (deadlineTimer) {
        clearTimeout(deadlineTimer);
        deadlineTimer = undefined;
      }
      if (!headersSettled) {
        headersSettled = true;
        rejectHeaders(err);
      }
      if (!trailersSettled) {
        trailersSettled = true;
        rejectTrailers(err);
      }
      responseQueue.abort(err);
    };

    abortController.signal.addEventListener(
      "abort",
      () => {
        const reason =
          abortController.signal.reason instanceof RpcError
            ? abortController.signal.reason
            : new RpcError(RpcCode.CANCELLED, "Call cancelled");
        if (activeReader) {
          void activeReader.cancel(reason).catch(() => {});
        }
        settleFailure(reason);
      },
      { once: true },
    );

    const cancel = (reason?: string): void => {
      if (!abortController.signal.aborted) {
        abortController.abort(
          new RpcError(RpcCode.CANCELLED, reason ?? "Call cancelled"),
        );
      }
    };

    void (async (): Promise<void> => {
      if (abortController.signal.aborted) {
        settleFailure(abortController.signal.reason);
        return;
      }

      const reqEncodingName =
        options?.requestCompression ??
        this.options.requestCompression ??
        "identity";
      const outboundCodec = this.compressionRegistry.get(reqEncodingName);
      if (!outboundCodec) {
        settleFailure(
          new RpcError(
            RpcCode.INVALID_ARGUMENT,
            `Unknown request compression codec '${reqEncodingName}'`,
          ),
        );
        return;
      }

      // Encode request message(s) into framed payload.
      const encodedFrames: Uint8Array[] = [];
      let totalReqBytes = 0;
      try {
        for await (const reqMsg of requests) {
          const rawBytes = serializeMessage(
            call.method.requestSerializer,
            reqMsg,
          );
          const frame = await encodeEnvelopeFrame(rawBytes, {
            codec: outboundCodec,
            minCompressionBytes:
              this.options.minCompressionBytes ?? DEFAULT_MIN_COMPRESSION_BYTES,
            maxSendMessageBytes:
              this.options.maxSendMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
          });
          encodedFrames.push(frame);
          totalReqBytes += frame.byteLength;
        }
      } catch (err) {
        settleFailure(err);
        return;
      }

      const requestBody = new Uint8Array(totalReqBytes);
      let bodyOffset = 0;
      for (const f of encodedFrames) {
        requestBody.set(f, bodyOffset);
        bodyOffset += f.byteLength;
      }

      const headers = new Headers();
      headers.set("content-type", CONTENT_TYPE_SKIR);
      const acceptEnc = this.compressionRegistry.acceptEncodingHeaderValue();
      if (acceptEnc) {
        headers.set("skir-accept-encoding", acceptEnc);
      }
      if (outboundCodec.name !== "identity") {
        headers.set("skir-encoding", outboundCodec.name);
      }
      if (call.deadlineEpochMs !== undefined) {
        const rem = Math.max(1, call.deadlineEpochMs - Date.now());
        headers.set("skir-timeout", formatTimeoutHeader(rem));
      }
      const userHeaders = call.metadata.toOutgoingHttpHeaders();
      for (const [k, v] of Object.entries(userHeaders)) {
        if (Array.isArray(v)) {
          for (const item of v) {
            headers.append(k, item);
          }
        } else {
          headers.set(k, v);
        }
      }

      const url = `${this.baseUrl}/${encodeURIComponent(call.method.name)}:${call.method.number}`;

      let response: Response;
      try {
        response = await this.fetchImpl(url, {
          method: "POST",
          headers,
          body: requestBody as Uint8Array<ArrayBuffer>,
          signal: abortController.signal,
          credentials: this.options.credentials,
        });
      } catch (err) {
        if (abortController.signal.aborted) {
          settleFailure(abortController.signal.reason);
          return;
        }
        settleFailure(
          new RpcError(
            RpcCode.UNAVAILABLE,
            `Fetch network error: ${err instanceof Error ? err.message : String(err)}`,
            { cause: err },
          ),
        );
        return;
      }

      const respHeadersMeta = Metadata.fromFetchHeaders(response.headers);
      if (response.status !== 200) {
        const errText = await response.text().catch(() => "");
        settleFailure(
          new RpcError(
            httpStatusToRpcCode(response.status),
            errText || `HTTP status ${response.status}`,
            { metadata: respHeadersMeta },
          ),
        );
        return;
      }

      const respEncoding = response.headers.get("skir-encoding") ?? undefined;
      const inboundCodec = this.compressionRegistry.get(respEncoding);
      if (!inboundCodec) {
        settleFailure(
          new RpcError(
            RpcCode.INTERNAL,
            `Server responded with unsupported compression '${respEncoding}'`,
          ),
        );
        return;
      }

      headersSettled = true;
      resolveHeaders(respHeadersMeta);

      if (!response.body) {
        settleFailure(
          new RpcError(
            RpcCode.UNAVAILABLE,
            "Fetch response contained no body stream",
          ),
        );
        return;
      }

      const decoder = new FrameDecoder({
        maxReceiveMessageBytes:
          this.options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
        codec: inboundCodec,
      });
      const keepUnrecognized = this.options.keepUnrecognizedValues ?? true;
      let endStreamEnvelope: EndStreamEnvelope | undefined;

      const reader = response.body.getReader();
      activeReader = reader;

      try {
        for (;;) {
          const { done, value } = await reader.read();
          if (done) {
            break;
          }
          const frames = await decoder.push(value);
          for (const frame of frames) {
            if (frame.kind === "message") {
              const decoded = deserializeMessage(
                call.method.responseSerializer,
                frame.payload,
                keepUnrecognized,
              );
              responseQueue.push(decoded);
            } else {
              endStreamEnvelope = frame.envelope;
            }
          }
        }

        if (deadlineTimer) {
          clearTimeout(deadlineTimer);
          deadlineTimer = undefined;
        }

        decoder.finish();

        if (!endStreamEnvelope) {
          settleFailure(
            new RpcError(
              RpcCode.UNAVAILABLE,
              "Stream closed before receiving SkirRPC end-of-stream frame",
            ),
          );
          return;
        }

        trailersSettled = true;
        resolveTrailers(endStreamEnvelope.trailers);

        if (endStreamEnvelope.code !== RpcCode.OK) {
          settleFailure(
            attachPackedErrorDetails(
              new RpcError(endStreamEnvelope.code, endStreamEnvelope.message, {
                metadata: endStreamEnvelope.trailers,
              }),
              endStreamEnvelope.details,
            ),
          );
          return;
        }

        responseQueue.close();
      } catch (err) {
        if (abortController.signal.aborted) {
          settleFailure(abortController.signal.reason);
        } else {
          settleFailure(
            err instanceof RpcError
              ? err
              : new RpcError(
                  RpcCode.UNAVAILABLE,
                  `Stream read error: ${err instanceof Error ? err.message : String(err)}`,
                  { cause: err },
                ),
          );
        }
      }
    })();

    return {
      headers: headersPromise,
      trailers: trailersPromise,
      responses: responseQueue,
      cancel,
    };
  }
}

function unrefIfPossible(timer: ReturnType<typeof setTimeout>): void {
  (timer as { unref?: () => void }).unref?.();
}

async function* singleItemAsyncIterable<T>(item: T): AsyncIterable<T> {
  yield item;
}

function sleepWithAbort(ms: number, signal?: AbortSignal): Promise<void> {
  if (ms <= 0) {
    return Promise.resolve();
  }
  if (signal?.aborted) {
    return Promise.reject(
      signal.reason instanceof RpcError
        ? signal.reason
        : new RpcError(RpcCode.CANCELLED, "Call cancelled"),
    );
  }
  return new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    unrefIfPossible(timer);
    const onAbort = (): void => {
      clearTimeout(timer);
      reject(
        signal?.reason instanceof RpcError
          ? signal.reason
          : new RpcError(RpcCode.CANCELLED, "Call cancelled"),
      );
    };
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}
