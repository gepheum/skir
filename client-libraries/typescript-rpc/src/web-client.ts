import {
  ServiceClient,
  SimpleRpcClient,
  type AnyMethod,
  type Method,
  type ResponseStreamingMethod,
} from "skir-client";
import {
  createLazyServerStreamingCall,
  executeClientCallPipeline,
  invokeUnaryWithRetry,
  singleItemAsyncIterable,
  unrefTimerIfPossible,
  type CallOptions,
  type ClientInterceptCall,
  type ClientInterceptor,
  type InterceptedClientStream,
  type RetryPolicy,
  type ServerStreamingCall,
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
  headersFromFetchHeaders,
  headersToOutgoingHttpHeaders,
  type HeadersInit,
} from "./headers.js";
import {
  HealthCheckMethod,
  HealthWatchMethod,
  type ServingStatus,
} from "./health.js";
import {
  attachPackedErrorDetails,
  httpStatusToRpcCode,
  RpcCode,
  RpcError,
} from "./status.js";
import { formatTimeoutHeader } from "./timeout.js";
import {
  WebCompressionRegistry,
  type CompressionCodec,
} from "./web-compression.js";

export { RpcCode, RpcError, ServiceClient, SimpleRpcClient };
export type {
  CallOptions,
  ClientInterceptCall,
  ClientInterceptor,
  CompressionCodec,
  HeadersInit,
  InterceptedClientStream,
  RetryPolicy,
  ServerStreamingCall,
  ServingStatus,
};

/** Configuration options for {@link WebStreamingRpcClient}. */
export interface WebStreamingRpcClientOptions {
  /**
   * Default HTTP headers (or async provider, e.g. OAuth bearer token refresh)
   * attached to every outgoing RPC.
   */
  readonly headers?:
    | HeadersInit
    | ((method: AnyMethod<any, any>) => Promise<HeadersInit> | HeadersInit);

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

  /** Default per-call timeout in milliseconds if not overridden in `CallOptions`. */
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

/**
 * Browser, Cloudflare Workers, Deno, Bun, and Edge-compatible SkirRPC client
 * built exclusively on standard Web `fetch()`, `ReadableStream`,
 * `AbortController`, and `CompressionStream` (zero `node:*` imports).
 *
 * Compatible with HTTP/2 SkirRPC services (`RpcServer`). Supports unary and
 * real-time response-streaming RPCs, `gzip`/`deflate` compression, deadlines,
 * cancellation, retries, interceptors, custom headers & trailing headers (via
 * `0x02` End-Of-Stream frames), and typed {@link RpcError} details.
 */
export class WebStreamingRpcClient {
  private readonly baseUrl: string;
  private readonly options: WebStreamingRpcClientOptions;
  private readonly interceptors: ClientInterceptor[];
  private readonly compressionRegistry: WebCompressionRegistry;
  private readonly fetchImpl: typeof globalThis.fetch;

  constructor(baseUrl: string, options?: WebStreamingRpcClientOptions) {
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
    options?: CallOptions,
  ): Promise<ServingStatus> {
    return (await this.invokeRemote(
      HealthCheckMethod,
      service,
      options,
    )) as ServingStatus;
  }

  /** Subscribes to real-time health status changes via `skir.health.Watch`. */
  watchHealth(
    service = "",
    options?: CallOptions,
  ): ServerStreamingCall<ServingStatus> {
    return this.invokeRemote(
      HealthWatchMethod,
      service,
      options,
    ) as ServerStreamingCall<ServingStatus>;
  }

  /**
   * Invokes a unary or response-streaming RPC method over Web `fetch()`,
   * inferring request and response types from the method descriptor.
   */
  invokeRemote<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    options?: CallOptions,
  ): Promise<Response>;
  invokeRemote<Request, Response>(
    method: ResponseStreamingMethod<Request, Response>,
    request: Request,
    options?: CallOptions,
  ): ServerStreamingCall<Response>;
  invokeRemote(
    method: Method<any, any> | ResponseStreamingMethod<any, any>,
    request: any,
    options?: CallOptions,
  ): any {
    if (method.responseStream) {
      return createLazyServerStreamingCall(() =>
        this.startPipeline(method, singleItemAsyncIterable(request), options),
      );
    } else {
      return invokeUnaryWithRetry({
        method,
        request,
        callOptions: options,
        defaultRetryPolicy: this.options.retryPolicy,
        defaultTimeoutMs: this.options.defaultTimeoutMs,
        startPipeline: (m, reqs, opts) => this.startPipeline(m, reqs, opts),
      });
    }
  }

  /** No-op close method for lifecycle symmetry with `StreamingRpcClient`. */
  async close(): Promise<void> {}

  private startPipeline(
    method: AnyMethod<any, any>,
    requests: AsyncIterable<unknown>,
    options?: CallOptions,
  ): Promise<InterceptedClientStream> {
    return executeClientCallPipeline({
      method,
      requests,
      callOptions: options,
      defaultHeaders: this.options.headers,
      defaultTimeoutMs: this.options.defaultTimeoutMs,
      interceptors: this.interceptors,
      invokeTransport: (c, reqs, opts) =>
        this.invokeFetchTransport(c, reqs, opts),
    });
  }

  private invokeFetchTransport(
    call: ClientInterceptCall,
    requests: AsyncIterable<unknown>,
    options?: CallOptions,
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
        unrefTimerIfPossible(deadlineTimer);
      }
    }

    let resolveHeaders!: (m: Headers) => void;
    let rejectHeaders!: (e: unknown) => void;
    const headersPromise = new Promise<Headers>((res, rej) => {
      resolveHeaders = res;
      rejectHeaders = rej;
    });
    headersPromise.catch(() => {});

    let resolveTrailers!: (m: Headers) => void;
    let rejectTrailers!: (e: unknown) => void;
    const trailersPromise = new Promise<Headers>((res, rej) => {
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
      const userHeaders = headersToOutgoingHttpHeaders(call.headers);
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

      const respHeaders = headersFromFetchHeaders(response.headers);
      if (response.status !== 200) {
        const errText = await response.text().catch(() => "");
        settleFailure(
          new RpcError(
            httpStatusToRpcCode(response.status),
            errText || `HTTP status ${response.status}`,
            { headers: respHeaders },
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
      resolveHeaders(respHeaders);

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
                headers: endStreamEnvelope.trailers,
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
