import * as dns from "node:dns";
import * as http2 from "node:http2";
import type {
  AnyMethod,
  BidiStreamingMethod,
  Method,
  RequestStreamingMethod,
  ResponseStreamingMethod,
  Timestamp,
} from "skir-client";
import { base64ToBytes } from "./base64.js";
import type {
  ClientInterceptCall,
  ClientInterceptor,
  InterceptedClientStream,
  RetryPolicy,
  ServerStreamingCall,
} from "./client-types.js";
import {
  CompressionRegistry,
  IDENTITY_CODEC,
  type CompressionCodec,
} from "./compression.js";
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
import { writeFrameWithBackpressure } from "./node-streams.js";
import {
  attachPackedErrorDetails,
  decodeErrorDetailsWire,
  decodeStatusMessage,
  httpStatusToRpcCode,
  parseRpcCode,
  RpcCode,
  RpcError,
} from "./status.js";
import { formatTimeoutHeader, resolveEffectiveDeadlineMs } from "./timeout.js";

export type { RetryPolicy, ServerStreamingCall };

/** Configuration options for {@link RpcClient}. */
export interface RpcClientOptions {
  /**
   * Default metadata (or async provider, e.g. OAuth bearer token refresh)
   * attached to every outgoing RPC.
   */
  readonly metadata?:
    | MetadataInit
    | ((method: AnyMethod<any, any>) => Promise<MetadataInit> | MetadataInit);

  /** Client interceptors executed in registration order around every RPC. */
  readonly interceptors?: readonly ClientInterceptor[];

  /** Request payload compression (`"gzip"`, `"br"`, `"deflate"`, `"identity"`). Defaults to `"identity"`. */
  readonly requestCompression?:
    "identity" | "gzip" | "deflate" | "br" | (string & {});

  /** Minimum bytes before compressing a request message. Defaults to `256`. */
  readonly minCompressionBytes?: number;

  /** Custom compression codecs to register alongside `gzip`, `deflate`, and `br`. */
  readonly compressionCodecs?: readonly CompressionCodec[];

  /** Whether to retain unrecognized schema fields/variants in responses. Defaults to `true`. */
  readonly keepUnrecognizedValues?: boolean;

  /** Default per-call timeout in milliseconds if not overridden in `CallOptions`. */
  readonly defaultTimeoutMs?: number;

  /** Maximum inbound uncompressed response message size in bytes. Defaults to 4 MiB. */
  readonly maxReceiveMessageBytes?: number;

  /** Maximum outbound uncompressed request message size in bytes. Defaults to 4 MiB. */
  readonly maxSendMessageBytes?: number;

  /** Inbound stream message buffer high-water mark before pausing the HTTP/2 stream. Defaults to `16`. */
  readonly streamHighWaterMark?: number;

  /** TLS / mTLS options when connecting to `https://` endpoints. */
  readonly tls?: {
    readonly ca?: string | Buffer | Array<string | Buffer>;
    readonly cert?: string | Buffer | Array<string | Buffer>;
    readonly key?: string | Buffer | Array<string | Buffer>;
    readonly servername?: string;
    readonly rejectUnauthorized?: boolean;
  };

  /** Load-balancing policy when multiple endpoints (or `dns:///`) are configured. Defaults to `"round_robin"`. */
  readonly loadBalancingPolicy?: "pick_first" | "round_robin";

  /**
   * Maximum HTTP/2 sessions opened to a single endpoint when active streams
   * reach the server's `MAX_CONCURRENT_STREAMS` limit. Defaults to `4`.
   */
  readonly maxSessionsPerEndpoint?: number;

  /**
   * Periodic background re-resolution interval in ms for `dns:///` and
   * `dns+https:///` targets. Defaults to `30000` (`0` disables periodic refresh).
   */
  readonly dnsRefreshIntervalMs?: number;

  /**
   * Optional custom DNS / service-discovery resolver function for `dns:///`
   * and `dns+https:///` targets. Defaults to `node:dns.promises.lookup`.
   */
  readonly dnsLookup?: (hostname: string) => Promise<
    ReadonlyArray<{
      readonly address: string;
      readonly family: number;
      /** Optional per-record port override (e.g. from SRV records or custom service discovery). */
      readonly port?: number;
    }>
  >;

  /**
   * When `true`, RPC calls made while the server is temporarily unreachable
   * wait and retry connection establishment with backoff until the channel
   * connects, the call `deadline` expires, or `AbortSignal` cancels the call.
   * Defaults to `false` (fail fast with `UNAVAILABLE`).
   */
  readonly waitForReady?: boolean;

  /** Default unary retry policy. Disabled unless configured. */
  readonly retryPolicy?: RetryPolicy;

  /** Interval in ms between HTTP/2 `PING` keepalive frames on idle/active sessions. Disabled if `undefined`. */
  readonly keepaliveIntervalMs?: number;

  /** Timeout in ms waiting for an HTTP/2 `PING` ACK before closing a dead session. Defaults to `5000`. */
  readonly keepaliveTimeoutMs?: number;
}

/** Per-call options passed to `invoke` / `openStream` on {@link RpcClient}. */
export interface CallOptions {
  /** Additional per-call request metadata merged onto client default metadata. */
  readonly metadata?: MetadataInit;
  /** Relative timeout in milliseconds for this call. */
  readonly timeoutMs?: number;
  /** Absolute deadline (`Date`, Skir `Timestamp`, or epoch ms) for this call. */
  readonly deadline?: Date | Timestamp | number;
  /**
   * Optional upstream `ServerCallContext` whose remaining deadline (and
   * cancellation signal) is automatically propagated to this downstream call.
   */
  readonly parentContext?: {
    readonly deadlineEpochMs?: number;
    readonly signal?: AbortSignal;
  };
  /** Cooperative cancellation signal for this call. */
  readonly signal?: AbortSignal;
  /** Overrides client `requestCompression` for this call. */
  readonly requestCompression?:
    "identity" | "gzip" | "deflate" | "br" | (string & {});
  /** Overrides client `waitForReady` for this call. */
  readonly waitForReady?: boolean;
  /** Overrides client `retryPolicy` for this unary call. */
  readonly retryPolicy?: RetryPolicy | false;
  /** Invoked when initial response metadata (headers) arrives from the server. */
  readonly onHeaders?: (headers: Metadata) => void;
  /** Invoked when trailing response metadata arrives at the end of the call. */
  readonly onTrailers?: (trailers: Metadata) => void;
}

/** Imperative writable call handle returned by `openStream` for client-streaming methods. */
export interface ClientWritableCall<Request, Response> {
  write(message: Request): Promise<void>;
  end(): void;
  readonly response: Promise<Response>;
  readonly headers: Promise<Metadata>;
  readonly trailers: Promise<Metadata>;
  cancel(reason?: string): void;
}

/** Full-duplex interactive call handle returned by `openStream` for bidirectional-streaming methods. */
export interface BidiDuplexCall<
  Request,
  Response,
> extends AsyncIterable<Response> {
  write(message: Request): Promise<void>;
  end(): void;
  readonly headers: Promise<Metadata>;
  readonly trailers: Promise<Metadata>;
  cancel(reason?: string): void;
}

/**
 * High-performance HTTP/2 SkirRPC client supporting unary, server-streaming,
 * client-streaming, and bidirectional-streaming calls, multiplexed connection
 * pooling with `MAX_CONCURRENT_STREAMS` overflow scaling, dynamic DNS
 * re-resolution, `waitForReady`, client-side load balancing, automatic retries,
 * deadlines, compression, and interceptors.
 */
export class RpcClient {
  private readonly isDnsTarget: boolean;
  private readonly dnsTemplate:
    | { readonly template: ParsedEndpoint; readonly isHttps: boolean }
    | undefined;
  private readonly options: RpcClientOptions;
  private readonly interceptors: ClientInterceptor[];
  private readonly compressionRegistry: CompressionRegistry;
  private readonly lbPolicy: "pick_first" | "round_robin";

  private readonly subchannelsByOrigin = new Map<string, EndpointSubchannel>();
  private subchannels: EndpointSubchannel[] | undefined;
  private resolvingDns: Promise<EndpointSubchannel[]> | undefined;
  private dnsRefreshTimer: NodeJS.Timeout | undefined;
  private dnsDebounceTimer: NodeJS.Timeout | undefined;
  private rrCursor = 0;
  private closed = false;

  constructor(target: string | readonly string[], options?: RpcClientOptions) {
    this.options = options ?? {};
    this.interceptors = options?.interceptors ? [...options.interceptors] : [];
    this.compressionRegistry = new CompressionRegistry(
      options?.compressionCodecs,
    );
    this.lbPolicy = options?.loadBalancingPolicy ?? "round_robin";

    if (
      typeof target === "string" &&
      (target.startsWith("dns://") || target.startsWith("dns+https://"))
    ) {
      this.isDnsTarget = true;
      const isHttps = target.startsWith("dns+https://");
      const normalized = target
        .replace(/^dns\+https:\/\/\/?/, "https://")
        .replace(/^dns:\/\/\/?/, "http://");
      this.dnsTemplate = {
        template: parseEndpointUrl(normalized),
        isHttps,
      };
    } else if (typeof target === "string") {
      this.isDnsTarget = false;
      const ep = parseEndpointUrl(target);
      const sc = this.makeSubchannel(ep);
      this.subchannelsByOrigin.set(ep.origin, sc);
      this.subchannels = [sc];
    } else {
      this.isDnsTarget = false;
      if (target.length === 0) {
        throw new Error("RpcClient endpoints array must not be empty");
      }
      const list: EndpointSubchannel[] = [];
      for (const u of target) {
        const ep = parseEndpointUrl(u);
        let sc = this.subchannelsByOrigin.get(ep.origin);
        if (!sc) {
          sc = this.makeSubchannel(ep);
          this.subchannelsByOrigin.set(ep.origin, sc);
        }
        list.push(sc);
      }
      this.subchannels = list;
    }
  }

  /** Number of currently open and healthy HTTP/2 sessions across all endpoints. */
  get activeSessionCount(): number {
    let count = 0;
    for (const sc of this.subchannelsByOrigin.values()) {
      for (const conn of sc.connections) {
        if (conn.healthy && !conn.session.closed && !conn.session.destroyed) {
          count++;
        }
      }
    }
    return count;
  }

  /** Appends a client interceptor to this client. */
  use(interceptor: ClientInterceptor): this {
    this.interceptors.push(interceptor);
    return this;
  }

  /** Pre-establishes HTTP/2 session(s) to the configured endpoint(s). */
  async connect(): Promise<void> {
    const entries = await this.ensureSubchannels();
    if (this.lbPolicy === "pick_first") {
      const slot = await this.acquireSlotOnSubchannel(entries[0]!);
      slot.release();
    } else {
      await Promise.all(
        entries.map(async (e) => {
          const slot = await this.acquireSlotOnSubchannel(e);
          slot.release();
        }),
      );
    }
  }

  /** Triggers an immediate DNS re-resolution when configured with a `dns://` target. */
  async refreshDns(): Promise<void> {
    if (!this.isDnsTarget || this.closed) {
      return;
    }
    await this.performDnsRefresh();
  }

  /** Closes all pooled HTTP/2 sessions, stops background DNS/keepalive timers, and releases resources. */
  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    this.closed = true;
    if (this.dnsRefreshTimer) {
      clearInterval(this.dnsRefreshTimer);
      this.dnsRefreshTimer = undefined;
    }
    if (this.dnsDebounceTimer) {
      clearTimeout(this.dnsDebounceTimer);
      this.dnsDebounceTimer = undefined;
    }

    const allSubchannels = [...this.subchannelsByOrigin.values()];
    this.subchannelsByOrigin.clear();
    this.subchannels = [];

    await Promise.all(
      allSubchannels.map((sc) => this.closeSubchannel(sc, true)),
    );
  }

  // ===========================================================================
  // Built-in Health Helpers
  // ===========================================================================

  /** Invokes the built-in `skir.health.Check` RPC. */
  async checkHealth(
    service = "",
    options?: CallOptions,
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
    options?: CallOptions,
  ): ServerStreamingCall<ServingStatus> {
    return this.invoke(
      HealthWatchMethod,
      service,
      options,
    ) as ServerStreamingCall<ServingStatus>;
  }

  // ===========================================================================
  // RPC Invocation (`invoke` & `openStream`)
  // ===========================================================================

  /**
   * Invokes an RPC method, inferring request and response types (unary,
   * server-streaming, client-streaming, or bidirectional-streaming) from the
   * method descriptor.
   */
  invoke<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    options?: CallOptions,
  ): Promise<Response>;
  invoke<Request, Response>(
    method: ResponseStreamingMethod<Request, Response>,
    request: Request,
    options?: CallOptions,
  ): ServerStreamingCall<Response>;
  invoke<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    requests: AsyncIterable<Request> | Iterable<Request>,
    options?: CallOptions,
  ): Promise<Response>;
  invoke<Request, Response>(
    method: BidiStreamingMethod<Request, Response>,
    requests: AsyncIterable<Request> | Iterable<Request>,
    options?: CallOptions,
  ): ServerStreamingCall<Response>;
  invoke(
    method: AnyMethod<any, any>,
    reqOrReqs: any,
    options?: CallOptions,
  ): any {
    if (method.requestStream && method.responseStream) {
      return this.createLazyServerStreamingCall(() =>
        this.executeCallPipeline(method, toAsyncIterable(reqOrReqs), options),
      );
    } else if (method.requestStream) {
      return this.invokeClientStreamImpl(method, reqOrReqs, options);
    } else if (method.responseStream) {
      return this.createLazyServerStreamingCall(() =>
        this.executeCallPipeline(
          method,
          singleItemAsyncIterable(reqOrReqs),
          options,
        ),
      );
    } else {
      return this.invokeUnaryImpl(
        method as Method<any, any>,
        reqOrReqs,
        options,
      );
    }
  }

  /**
   * Opens an imperative push-based stream (`write`, `end`) for a
   * client-streaming or bidirectional-streaming method.
   */
  openStream<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    options?: CallOptions,
  ): ClientWritableCall<Request, Response>;
  openStream<Request, Response>(
    method: BidiStreamingMethod<Request, Response>,
    options?: CallOptions,
  ): BidiDuplexCall<Request, Response>;
  openStream(
    method: RequestStreamingMethod<any, any> | BidiStreamingMethod<any, any>,
    options?: CallOptions,
  ): ClientWritableCall<any, any> | BidiDuplexCall<any, any> {
    if (method.responseStream) {
      return this.openBidiStreamImpl(
        method as BidiStreamingMethod<any, any>,
        options,
      );
    } else {
      return this.openClientStreamImpl(
        method as RequestStreamingMethod<any, any>,
        options,
      );
    }
  }

  // ===========================================================================
  // Core Pipeline & HTTP/2 Transport
  // ===========================================================================

  private async invokeUnaryImpl<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    options?: CallOptions,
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
    const combinedSignal = this.combineSignals(
      options?.signal,
      options?.parentContext?.signal,
    );

    for (let attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        const callOpts: CallOptions = {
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
          this.closed ||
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

  private async invokeClientStreamImpl<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    requests: AsyncIterable<Request> | Iterable<Request>,
    options?: CallOptions,
  ): Promise<Response> {
    const stream = await this.executeCallPipeline(
      method,
      toAsyncIterable(requests),
      options,
    );
    return this.collectSingleResponse<Response>(stream, method.name);
  }

  private openClientStreamImpl<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    options?: CallOptions,
  ): ClientWritableCall<Request, Response> {
    const outboundQueue = new AsyncPushQueue<Request>({
      highWaterMark: this.options.streamHighWaterMark ?? 16,
    });

    const streamPromise = this.executeCallPipeline(
      method,
      outboundQueue,
      options,
    );
    const resultPromise = streamPromise.then((s) =>
      this.collectSingleResponse<Response>(s, method.name),
    );
    resultPromise.catch(() => {});
    const writeSignal = this.combineSignals(
      options?.signal,
      options?.parentContext?.signal,
    );

    return {
      write: async (msg: Request): Promise<void> => {
        await outboundQueue.pushAsync(msg, writeSignal);
      },
      end: (): void => {
        outboundQueue.close();
      },
      response: resultPromise,
      headers: streamPromise.then((s) => s.headers),
      trailers: streamPromise.then((s) => s.trailers),
      cancel: (reason?: string): void => {
        outboundQueue.abort(
          new RpcError(RpcCode.CANCELLED, reason ?? "Client cancelled stream"),
        );
        void streamPromise.then(
          (s) => s.cancel(reason),
          () => {},
        );
      },
    };
  }

  private openBidiStreamImpl<Request, Response>(
    method: BidiStreamingMethod<Request, Response>,
    options?: CallOptions,
  ): BidiDuplexCall<Request, Response> {
    const outboundQueue = new AsyncPushQueue<Request>({
      highWaterMark: this.options.streamHighWaterMark ?? 16,
    });
    const serverPart = this.createLazyServerStreamingCall<Response>(() =>
      this.executeCallPipeline(method, outboundQueue, options),
    );
    const writeSignal = this.combineSignals(
      options?.signal,
      options?.parentContext?.signal,
    );
    return {
      write: async (msg: Request): Promise<void> => {
        await outboundQueue.pushAsync(msg, writeSignal);
      },
      end: (): void => {
        outboundQueue.close();
      },
      headers: serverPart.headers,
      trailers: serverPart.trailers,
      cancel: (reason?: string): void => {
        outboundQueue.abort(
          new RpcError(RpcCode.CANCELLED, reason ?? "Client cancelled stream"),
        );
        serverPart.cancel(reason);
      },
      [Symbol.asyncIterator]: () => serverPart[Symbol.asyncIterator](),
    };
  }

  private createLazyServerStreamingCall<Response>(
    startFn: () => Promise<InterceptedClientStream>,
  ): ServerStreamingCall<Response> {
    let startedPromise: Promise<InterceptedClientStream> | undefined;
    let cancelledReason: string | undefined;
    let isCancelled = false;

    const ensureStarted = (): Promise<InterceptedClientStream> => {
      if (!startedPromise) {
        startedPromise = startFn();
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
        stream.cancel(
          "Received multiple responses for unary/client-stream call",
        );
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
    options?: CallOptions,
  ): Promise<InterceptedClientStream> {
    if (this.closed) {
      throw new RpcError(RpcCode.FAILED_PRECONDITION, "RpcClient is closed");
    }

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

    const combinedSignal = this.combineSignals(
      options?.signal,
      options?.parentContext?.signal,
    );

    const callInfo: ClientInterceptCall = {
      method,
      metadata,
      deadlineEpochMs,
      signal: combinedSignal,
    };

    let transportNext = (
      c: ClientInterceptCall,
      reqs: AsyncIterable<unknown>,
    ): InterceptedClientStream => this.invokeHttp2Transport(c, reqs, options);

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

  private combineSignals(
    sigA?: AbortSignal,
    sigB?: AbortSignal,
  ): AbortSignal | undefined {
    if (sigA && sigB) {
      return AbortSignal.any([sigA, sigB]);
    }
    return sigA ?? sigB;
  }

  private invokeHttp2Transport(
    call: ClientInterceptCall,
    requests: AsyncIterable<unknown>,
    options?: CallOptions,
  ): InterceptedClientStream {
    const abortController = new AbortController();
    let deadlineTimer: NodeJS.Timeout | undefined;
    let h2Stream: http2.ClientHttp2Stream | undefined;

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
        deadlineTimer.unref();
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
      onPause: (): void => {
        if (h2Stream && !h2Stream.destroyed && !h2Stream.closed) {
          h2Stream.pause();
        }
      },
      onResume: (): void => {
        if (h2Stream && !h2Stream.destroyed && !h2Stream.closed) {
          h2Stream.resume();
        }
      },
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
        if (h2Stream && !h2Stream.closed && !h2Stream.destroyed) {
          try {
            h2Stream.close(http2.constants.NGHTTP2_CANCEL);
          } catch {
            h2Stream.destroy();
          }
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

      const waitForReady =
        options?.waitForReady ?? this.options.waitForReady ?? false;

      let acquired: AcquiredStreamSlot;
      try {
        acquired = await this.acquireStreamSlot({
          waitForReady,
          deadlineEpochMs: call.deadlineEpochMs,
          signal: abortController.signal,
        });
      } catch (err) {
        settleFailure(
          err instanceof RpcError
            ? err
            : new RpcError(
                RpcCode.UNAVAILABLE,
                `Failed to connect HTTP/2 session: ${err}`,
                { cause: err },
              ),
        );
        return;
      }

      if (abortController.signal.aborted) {
        acquired.release();
        return;
      }

      const { session, endpoint } = acquired;
      const prefix = endpoint.basePath === "/" ? "" : endpoint.basePath;
      const requestPath = `${prefix}/${encodeURIComponent(call.method.name)}:${call.method.number}`;

      const outHeaders: http2.OutgoingHttpHeaders = {
        ":method": "POST",
        ":path": requestPath,
        "content-type": CONTENT_TYPE_SKIR,
        te: "trailers",
        "skir-accept-encoding":
          this.compressionRegistry.acceptEncodingHeaderValue(),
        ...call.metadata.toOutgoingHttpHeaders(),
      };
      if (outboundCodec.name !== "identity") {
        outHeaders["skir-encoding"] = outboundCodec.name;
      }
      if (call.deadlineEpochMs !== undefined) {
        const rem = Math.max(1, call.deadlineEpochMs - Date.now());
        outHeaders["skir-timeout"] = formatTimeoutHeader(rem);
      }

      try {
        h2Stream = session.request(outHeaders);
      } catch (err) {
        acquired.release();
        settleFailure(
          new RpcError(
            RpcCode.UNAVAILABLE,
            `Failed to open HTTP/2 stream: ${err}`,
            { cause: err },
          ),
        );
        return;
      }

      const stream = h2Stream;
      stream.once("close", () => {
        acquired.release();
      });

      let httpStatus = 200;
      let initialRawHeaders: http2.IncomingHttpHeaders = {};
      let trailingRawHeaders: http2.IncomingHttpHeaders | undefined;
      let endStreamEnvelope: EndStreamEnvelope | undefined;

      let decoder = new FrameDecoder({
        maxReceiveMessageBytes:
          this.options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
        codec: IDENTITY_CODEC,
      });
      const keepUnrecognized = this.options.keepUnrecognizedValues ?? true;
      let inboundPump = Promise.resolve();

      stream.once("response", (respHeaders) => {
        initialRawHeaders = respHeaders;
        httpStatus =
          typeof respHeaders[":status"] === "number"
            ? respHeaders[":status"]
            : Number(respHeaders[":status"] ?? 200);

        const respEncoding =
          typeof respHeaders["skir-encoding"] === "string"
            ? respHeaders["skir-encoding"]
            : undefined;
        const inboundCodec = this.compressionRegistry.get(respEncoding);
        if (!inboundCodec) {
          settleFailure(
            new RpcError(
              RpcCode.INTERNAL,
              `Server responded with unsupported compression '${respEncoding}'`,
            ),
          );
          stream.close(http2.constants.NGHTTP2_INTERNAL_ERROR);
          return;
        }
        decoder = new FrameDecoder({
          maxReceiveMessageBytes:
            this.options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
          codec: inboundCodec,
        });

        if (respHeaders["skir-status"] === undefined && httpStatus === 200) {
          headersSettled = true;
          resolveHeaders(Metadata.fromIncomingHeaders(respHeaders));
        }
      });

      stream.on("data", (chunk: Buffer) => {
        const bytes = new Uint8Array(
          chunk.buffer,
          chunk.byteOffset,
          chunk.byteLength,
        );
        inboundPump = inboundPump
          .then(async () => {
            if (httpStatus !== 200) {
              return;
            }
            const frames = await decoder.push(bytes);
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
                if (frame.envelope.code !== RpcCode.OK) {
                  if (!headersSettled) {
                    headersSettled = true;
                    resolveHeaders(
                      Metadata.fromIncomingHeaders(initialRawHeaders),
                    );
                  }
                  if (!trailersSettled) {
                    trailersSettled = true;
                    resolveTrailers(frame.envelope.trailers);
                  }
                  settleFailure(
                    attachPackedErrorDetails(
                      new RpcError(
                        frame.envelope.code,
                        frame.envelope.message,
                        {
                          metadata: frame.envelope.trailers,
                        },
                      ),
                      frame.envelope.details,
                    ),
                  );
                }
              }
            }
          })
          .catch((err) => {
            settleFailure(err);
          });
      });

      stream.once("trailers", (trailers) => {
        trailingRawHeaders = trailers;
      });

      stream.once("error", (err) => {
        if (!abortController.signal.aborted && !trailersSettled) {
          settleFailure(
            new RpcError(
              RpcCode.UNAVAILABLE,
              `HTTP/2 stream error: ${err.message}`,
              { cause: err },
            ),
          );
        }
      });

      let endReceived = false;
      stream.once("end", () => {
        endReceived = true;
        void inboundPump
          .then(() => {
            if (deadlineTimer) {
              clearTimeout(deadlineTimer);
              deadlineTimer = undefined;
            }

            if (httpStatus === 200) {
              decoder.finish();
            }

            if (endStreamEnvelope !== undefined) {
              const finalTrailers = trailingRawHeaders
                ? Metadata.fromIncomingHeaders(trailingRawHeaders).merge(
                    endStreamEnvelope.trailers,
                  )
                : endStreamEnvelope.trailers;

              if (!headersSettled) {
                headersSettled = true;
                resolveHeaders(Metadata.fromIncomingHeaders(initialRawHeaders));
              }
              if (!trailersSettled) {
                trailersSettled = true;
                resolveTrailers(finalTrailers);
              }
              if (endStreamEnvelope.code !== RpcCode.OK) {
                settleFailure(
                  attachPackedErrorDetails(
                    new RpcError(
                      endStreamEnvelope.code,
                      endStreamEnvelope.message,
                      {
                        metadata: finalTrailers,
                      },
                    ),
                    endStreamEnvelope.details,
                  ),
                );
                return;
              }
              responseQueue.close();
              return;
            }

            // Fallback for HTTP/2 Trailers-Only responses or intermediary HTTP errors.
            const statusSource = trailingRawHeaders ?? initialRawHeaders;
            const rawStatus =
              typeof statusSource["skir-status"] === "string"
                ? statusSource["skir-status"]
                : undefined;

            const parsedMeta = Metadata.fromIncomingHeaders(statusSource);

            if (!headersSettled) {
              headersSettled = true;
              resolveHeaders(
                trailingRawHeaders
                  ? Metadata.fromIncomingHeaders(initialRawHeaders)
                  : new Metadata(),
              );
            }
            if (!trailersSettled) {
              trailersSettled = true;
              resolveTrailers(parsedMeta);
            }

            if (rawStatus === undefined) {
              if (httpStatus !== 200) {
                settleFailure(
                  new RpcError(
                    httpStatusToRpcCode(httpStatus),
                    `HTTP status ${httpStatus}`,
                    { metadata: parsedMeta },
                  ),
                );
                return;
              }
              settleFailure(
                new RpcError(
                  RpcCode.UNAVAILABLE,
                  "Stream closed before receiving SkirRPC end-of-stream frame",
                  { metadata: parsedMeta },
                ),
              );
              return;
            }

            const code = parseRpcCode(rawStatus);
            if (code !== RpcCode.OK) {
              const rawMsg =
                typeof statusSource["skir-message"] === "string"
                  ? decodeStatusMessage(statusSource["skir-message"])
                  : undefined;
              const rawDetailsB64 =
                typeof statusSource["skir-error-details-bin"] === "string"
                  ? statusSource["skir-error-details-bin"]
                  : undefined;
              const details = rawDetailsB64
                ? decodeErrorDetailsWire(base64ToBytes(rawDetailsB64))
                : undefined;
              settleFailure(
                attachPackedErrorDetails(
                  new RpcError(code, rawMsg, {
                    metadata: parsedMeta,
                  }),
                  details,
                ),
              );
              return;
            }

            responseQueue.close();
          })
          .catch((err) => {
            settleFailure(err);
          });
      });

      stream.once("close", () => {
        if (
          !endReceived &&
          !trailersSettled &&
          !abortController.signal.aborted
        ) {
          const rstCode = stream.rstCode;
          if (rstCode === http2.constants.NGHTTP2_CANCEL) {
            settleFailure(new RpcError(RpcCode.CANCELLED, "Stream cancelled"));
          } else {
            settleFailure(
              new RpcError(
                RpcCode.UNAVAILABLE,
                `HTTP/2 stream closed prematurely (rstCode=${rstCode})`,
              ),
            );
          }
        }
      });

      // Pump outbound request messages concurrently with receiving responses.
      try {
        for await (const reqMsg of requests) {
          if (
            abortController.signal.aborted ||
            stream.closed ||
            stream.destroyed ||
            trailersSettled
          ) {
            break;
          }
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
          await writeFrameWithBackpressure(
            stream,
            frame,
            abortController.signal,
          );
        }
        if (!stream.closed && !stream.destroyed && !stream.writableEnded) {
          stream.end();
        }
      } catch (sendErr) {
        if (!trailersSettled) {
          if (!stream.closed && !stream.destroyed) {
            stream.close(http2.constants.NGHTTP2_CANCEL);
          }
          settleFailure(sendErr);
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

  // ===========================================================================
  // Subchannel Pool, Dynamic DNS Re-Resolution, `waitForReady` & Session Scaling
  // ===========================================================================

  private makeSubchannel(endpoint: ParsedEndpoint): EndpointSubchannel {
    return {
      endpoint,
      connections: [],
      pendingDials: new Set(),
      slotWaiters: [],
      knownMaxStreams: 100,
      evicted: false,
    };
  }

  private notifySlotWaiters(sc: EndpointSubchannel): void {
    while (sc.slotWaiters.length > 0) {
      const wake = sc.slotWaiters.shift()!;
      wake();
    }
  }

  private async closeSubchannel(
    sc: EndpointSubchannel,
    destroyImmediately: boolean,
  ): Promise<void> {
    sc.evicted = true;
    this.notifySlotWaiters(sc);
    const conns = [...sc.connections];
    sc.connections.length = 0;
    await Promise.all(
      conns.map(
        (conn) =>
          new Promise<void>((resolve) => {
            conn.healthy = false;
            if (conn.keepaliveTimer) {
              clearInterval(conn.keepaliveTimer);
              conn.keepaliveTimer = undefined;
            }
            if (conn.session.closed || conn.session.destroyed) {
              resolve();
              return;
            }
            conn.session.close(() => {
              if (destroyImmediately && !conn.session.destroyed) {
                conn.session.destroy();
              }
              resolve();
            });
            if (!destroyImmediately) {
              // Graceful eviction drain: don't block caller waiting on open streams.
              resolve();
            }
          }),
      ),
    );
  }

  private startDnsRefreshTimerIfNeeded(): void {
    if (!this.isDnsTarget || this.dnsRefreshTimer || this.closed) {
      return;
    }
    const intervalMs =
      this.options.dnsRefreshIntervalMs ?? DEFAULT_DNS_REFRESH_INTERVAL_MS;
    if (intervalMs <= 0) {
      return;
    }
    this.dnsRefreshTimer = setInterval(() => {
      if (!this.closed) {
        void this.performDnsRefresh().catch(() => {
          // Transient background DNS lookup errors preserve existing healthy subchannels.
        });
      }
    }, intervalMs);
    this.dnsRefreshTimer.unref();
  }

  private scheduleDebouncedDnsRefresh(): void {
    if (!this.isDnsTarget || this.closed || this.dnsDebounceTimer) {
      return;
    }
    this.dnsDebounceTimer = setTimeout(() => {
      this.dnsDebounceTimer = undefined;
      if (!this.closed) {
        void this.performDnsRefresh().catch(() => {});
      }
    }, 200);
    this.dnsDebounceTimer.unref();
  }

  private async ensureSubchannels(): Promise<EndpointSubchannel[]> {
    if (this.subchannels && this.subchannels.length > 0) {
      return this.subchannels;
    }
    return this.performDnsRefresh();
  }

  private async performDnsRefresh(): Promise<EndpointSubchannel[]> {
    if (!this.dnsTemplate) {
      return this.subchannels ?? [];
    }
    if (this.resolvingDns) {
      return this.resolvingDns;
    }

    this.resolvingDns = (async (): Promise<EndpointSubchannel[]> => {
      try {
        const { template, isHttps } = this.dnsTemplate!;
        const lookupFn =
          this.options.dnsLookup ??
          ((
            host: string,
          ): Promise<
            ReadonlyArray<{
              readonly address: string;
              readonly family: number;
              readonly port?: number;
            }>
          > => dns.promises.lookup(host, { all: true }));

        const records = await lookupFn(template.hostname);
        if (records.length === 0) {
          if (this.subchannels && this.subchannels.length > 0) {
            return this.subchannels;
          }
          throw new RpcError(
            RpcCode.UNAVAILABLE,
            `DNS lookup returned no addresses for '${template.hostname}'`,
          );
        }

        const scheme = isHttps ? "https" : "http";
        const pathSuffix = template.basePath === "/" ? "" : template.basePath;
        const nextOrigins = new Set<string>();
        const nextList: EndpointSubchannel[] = [];

        for (const rec of records) {
          const hostLiteral =
            rec.family === 6 && !rec.address.startsWith("[")
              ? `[${rec.address}]`
              : rec.address;
          const port = rec.port ?? template.port;
          const ep = parseEndpointUrl(
            `${scheme}://${hostLiteral}:${port}${pathSuffix}`,
          );
          if (nextOrigins.has(ep.origin)) {
            continue;
          }
          nextOrigins.add(ep.origin);

          let sc = this.subchannelsByOrigin.get(ep.origin);
          if (!sc) {
            sc = this.makeSubchannel(ep);
            this.subchannelsByOrigin.set(ep.origin, sc);
          }
          nextList.push(sc);
        }

        // Evict and gracefully drain subchannels removed from DNS.
        for (const [origin, existing] of this.subchannelsByOrigin.entries()) {
          if (!nextOrigins.has(origin)) {
            this.subchannelsByOrigin.delete(origin);
            void this.closeSubchannel(existing, false);
          }
        }

        this.subchannels = nextList;
        this.startDnsRefreshTimerIfNeeded();
        return nextList;
      } finally {
        this.resolvingDns = undefined;
      }
    })();

    return this.resolvingDns;
  }

  private async acquireStreamSlot(params: {
    readonly waitForReady: boolean;
    readonly deadlineEpochMs: number | undefined;
    readonly signal: AbortSignal;
  }): Promise<AcquiredStreamSlot> {
    let backoffMs = 25;
    const maxBackoffMs = 250;

    for (;;) {
      if (this.closed) {
        throw new RpcError(RpcCode.FAILED_PRECONDITION, "RpcClient is closed");
      }
      if (params.signal.aborted) {
        throw params.signal.reason instanceof RpcError
          ? params.signal.reason
          : new RpcError(RpcCode.CANCELLED, "Call cancelled");
      }

      try {
        return await this.pickSlotAcrossSubchannels(params.signal);
      } catch (err) {
        if (!params.waitForReady || this.closed || params.signal.aborted) {
          throw err;
        }
        const now = Date.now();
        if (
          params.deadlineEpochMs !== undefined &&
          now >= params.deadlineEpochMs
        ) {
          throw new RpcError(
            RpcCode.DEADLINE_EXCEEDED,
            "Deadline exceeded while waiting for channel to become ready",
            { cause: err },
          );
        }
        const sleepMs =
          params.deadlineEpochMs !== undefined
            ? Math.min(backoffMs, Math.max(1, params.deadlineEpochMs - now))
            : backoffMs;
        await sleepWithAbort(sleepMs, params.signal);
        backoffMs = Math.min(maxBackoffMs, Math.round(backoffMs * 1.6));
        if (this.isDnsTarget) {
          await this.performDnsRefresh().catch(() => {});
        }
      }
    }
  }

  private async pickSlotAcrossSubchannels(
    signal?: AbortSignal,
  ): Promise<AcquiredStreamSlot> {
    const entries = await this.ensureSubchannels();
    const n = entries.length;
    if (n === 0) {
      throw new RpcError(RpcCode.UNAVAILABLE, "No endpoints available");
    }
    if (n === 1) {
      return this.acquireSlotOnSubchannel(entries[0]!, signal);
    }

    const startIdx = this.lbPolicy === "round_robin" ? this.rrCursor++ % n : 0;
    let lastErr: unknown;

    for (let offset = 0; offset < n; offset++) {
      const entry = entries[(startIdx + offset) % n]!;
      try {
        return await this.acquireSlotOnSubchannel(entry, signal);
      } catch (err) {
        lastErr = err;
      }
    }
    throw lastErr instanceof RpcError
      ? lastErr
      : new RpcError(
          RpcCode.UNAVAILABLE,
          `All ${n} configured endpoints failed to connect: ${lastErr}`,
          { cause: lastErr },
        );
  }

  private pruneDeadConnections(sc: EndpointSubchannel): void {
    for (let i = sc.connections.length - 1; i >= 0; i--) {
      const c = sc.connections[i]!;
      if (!c.healthy || c.session.closed || c.session.destroyed) {
        if (c.keepaliveTimer) {
          clearInterval(c.keepaliveTimer);
          c.keepaliveTimer = undefined;
        }
        sc.connections.splice(i, 1);
      }
    }
  }

  private makeSlot(
    sc: EndpointSubchannel,
    conn: PooledH2Connection,
  ): AcquiredStreamSlot {
    conn.inFlightStreams++;
    let released = false;
    return {
      session: conn.session,
      endpoint: sc.endpoint,
      release: (): void => {
        if (!released) {
          released = true;
          conn.inFlightStreams = Math.max(0, conn.inFlightStreams - 1);
          this.notifySlotWaiters(sc);
        }
      },
    };
  }

  private waitForAvailableSlot(
    sc: EndpointSubchannel,
    signal?: AbortSignal,
  ): Promise<void> {
    if (signal?.aborted) {
      return Promise.reject(
        signal.reason instanceof RpcError
          ? signal.reason
          : new RpcError(RpcCode.CANCELLED, "Call cancelled"),
      );
    }
    return new Promise<void>((resolve, reject) => {
      const wake = (): void => {
        signal?.removeEventListener("abort", onAbort);
        resolve();
      };
      const onAbort = (): void => {
        const idx = sc.slotWaiters.indexOf(wake);
        if (idx >= 0) {
          sc.slotWaiters.splice(idx, 1);
        }
        reject(
          signal?.reason instanceof RpcError
            ? signal.reason
            : new RpcError(RpcCode.CANCELLED, "Call cancelled"),
        );
      };
      sc.slotWaiters.push(wake);
      signal?.addEventListener("abort", onAbort, { once: true });
    });
  }

  private async acquireSlotOnSubchannel(
    sc: EndpointSubchannel,
    signal?: AbortSignal,
  ): Promise<AcquiredStreamSlot> {
    const maxSessions = Math.max(
      1,
      this.options.maxSessionsPerEndpoint ?? DEFAULT_MAX_SESSIONS_PER_ENDPOINT,
    );

    for (;;) {
      if (this.closed || sc.evicted) {
        throw new RpcError(RpcCode.UNAVAILABLE, "Subchannel closed");
      }
      this.pruneDeadConnections(sc);

      // 1. Prefer an existing healthy connection that has spare stream capacity.
      let bestAvailable: PooledH2Connection | undefined;
      for (const conn of sc.connections) {
        if (conn.inFlightStreams < conn.remoteMaxStreams) {
          if (
            !bestAvailable ||
            conn.inFlightStreams < bestAvailable.inFlightStreams
          ) {
            bestAvailable = conn;
          }
        }
      }
      if (bestAvailable) {
        return this.makeSlot(sc, bestAvailable);
      }

      // 2. If no connection has completed SETTINGS discovery yet, wait on the first dial
      //    so we learn the peer's exact `MAX_CONCURRENT_STREAMS` before fanning out.
      if (sc.connections.length === 0 && sc.pendingDials.size > 0) {
        const firstDial = sc.pendingDials.values().next().value as PendingDial;
        await firstDial.promise;
        continue;
      }

      // 3. Reuse an in-flight dial that still has unreserved stream capacity.
      let joinedDial: PendingDial | undefined;
      for (const dial of sc.pendingDials) {
        if (dial.reservedSlots < sc.knownMaxStreams) {
          dial.reservedSlots++;
          joinedDial = dial;
          break;
        }
      }
      if (joinedDial) {
        const conn = await joinedDial.promise;
        if (conn.inFlightStreams < conn.remoteMaxStreams) {
          return this.makeSlot(sc, conn);
        }
        continue;
      }

      // 4. Dial an additional HTTP/2 session if below maxSessionsPerEndpoint.
      if (sc.connections.length + sc.pendingDials.size < maxSessions) {
        const conn = await this.dialNewConnection(sc);
        if (conn.inFlightStreams < conn.remoteMaxStreams) {
          return this.makeSlot(sc, conn);
        }
        continue;
      }

      // 5. If dials are still completing, wait for one to finish and re-check capacity.
      if (sc.pendingDials.size > 0) {
        const pending = sc.pendingDials.values().next().value as PendingDial;
        await pending.promise;
        continue;
      }

      // 6. All `maxSessionsPerEndpoint` connections are at `MAX_CONCURRENT_STREAMS` capacity;
      //    queue cooperatively until an in-flight stream finishes and releases its slot.
      await this.waitForAvailableSlot(sc, signal);
    }
  }

  private dialNewConnection(
    sc: EndpointSubchannel,
  ): Promise<PooledH2Connection> {
    const dialEntry: PendingDial = {
      reservedSlots: 1,
      promise: Promise.resolve(undefined as unknown as PooledH2Connection),
    };

    const promise = new Promise<PooledH2Connection>((resolve, reject) => {
      const connectOpts: http2.SecureClientSessionOptions = {};
      if (sc.endpoint.isSecure && this.options.tls) {
        if (this.options.tls.ca !== undefined) {
          connectOpts.ca = this.options.tls.ca;
        }
        if (this.options.tls.cert !== undefined) {
          connectOpts.cert = this.options.tls.cert;
        }
        if (this.options.tls.key !== undefined) {
          connectOpts.key = this.options.tls.key;
        }
        if (this.options.tls.servername !== undefined) {
          connectOpts.servername = this.options.tls.servername;
        }
        if (this.options.tls.rejectUnauthorized !== undefined) {
          connectOpts.rejectUnauthorized = this.options.tls.rejectUnauthorized;
        }
      }

      const sess = http2.connect(sc.endpoint.origin, connectOpts);
      let settled = false;

      const conn: PooledH2Connection = {
        session: sess,
        inFlightStreams: 0,
        remoteMaxStreams: sc.knownMaxStreams,
        keepaliveTimer: undefined,
        healthy: false,
      };

      const updateRemoteMax = (rawMax: number | undefined): void => {
        if (typeof rawMax === "number" && rawMax > 0 && rawMax < 0x7fffffff) {
          conn.remoteMaxStreams = rawMax;
          sc.knownMaxStreams = rawMax;
        }
      };

      let tcpConnected = false;
      let settingsReceived = false;
      let settingsFallbackTimer: NodeJS.Timeout | undefined;

      const finishReady = (): void => {
        if (settled || !tcpConnected) {
          return;
        }
        settled = true;
        if (settingsFallbackTimer) {
          clearTimeout(settingsFallbackTimer);
          settingsFallbackTimer = undefined;
        }
        sc.pendingDials.delete(dialEntry);
        if (this.closed || sc.evicted) {
          sess.close();
          sess.destroy();
          this.notifySlotWaiters(sc);
          reject(
            new RpcError(RpcCode.CANCELLED, "Subchannel closed while dialing"),
          );
          return;
        }
        conn.healthy = true;
        updateRemoteMax(sess.remoteSettings?.maxConcurrentStreams);
        sc.connections.push(conn);
        this.startKeepaliveIfConfigured(conn);
        this.notifySlotWaiters(sc);
        resolve(conn);
      };

      sess.on("remoteSettings", (settings) => {
        settingsReceived = true;
        updateRemoteMax(settings.maxConcurrentStreams);
        finishReady();
      });

      const markDead = (triggerDnsRefresh: boolean): void => {
        if (settingsFallbackTimer) {
          clearTimeout(settingsFallbackTimer);
          settingsFallbackTimer = undefined;
        }
        conn.healthy = false;
        if (conn.keepaliveTimer) {
          clearInterval(conn.keepaliveTimer);
          conn.keepaliveTimer = undefined;
        }
        const idx = sc.connections.indexOf(conn);
        if (idx >= 0) {
          sc.connections.splice(idx, 1);
        }
        this.notifySlotWaiters(sc);
        if (triggerDnsRefresh && !sc.evicted) {
          this.scheduleDebouncedDnsRefresh();
        }
      };

      sess.once("connect", () => {
        tcpConnected = true;
        if (settingsReceived) {
          finishReady();
        } else {
          settingsFallbackTimer = setTimeout(finishReady, 30);
          settingsFallbackTimer.unref();
        }
      });

      sess.once("goaway", () => {
        markDead(true);
      });

      sess.once("close", () => {
        markDead(true);
        if (!settled) {
          settled = true;
          sc.pendingDials.delete(dialEntry);
          reject(
            new RpcError(
              RpcCode.UNAVAILABLE,
              `Connection closed before HTTP/2 session established (${sc.endpoint.origin})`,
            ),
          );
        }
      });

      sess.on("error", (err) => {
        markDead(true);
        if (!settled) {
          settled = true;
          sc.pendingDials.delete(dialEntry);
          reject(
            new RpcError(
              RpcCode.UNAVAILABLE,
              `HTTP/2 connection error (${sc.endpoint.origin}): ${err.message}`,
              { cause: err },
            ),
          );
        }
      });
    });

    (dialEntry as { promise: Promise<PooledH2Connection> }).promise = promise;
    sc.pendingDials.add(dialEntry);
    return promise;
  }

  private startKeepaliveIfConfigured(conn: PooledH2Connection): void {
    const intervalMs = this.options.keepaliveIntervalMs;
    if (!intervalMs || intervalMs <= 0) {
      return;
    }
    const sess = conn.session;
    const timeoutMs = this.options.keepaliveTimeoutMs ?? 5_000;
    const timer = setInterval(() => {
      if (sess.closed || sess.destroyed || !conn.healthy) {
        clearInterval(timer);
        return;
      }
      let acked = false;
      const ackTimeout = setTimeout(() => {
        if (!acked && !sess.destroyed) {
          conn.healthy = false;
          sess.destroy();
        }
      }, timeoutMs);
      ackTimeout.unref();

      try {
        const ok = sess.ping((err) => {
          acked = true;
          clearTimeout(ackTimeout);
          if (err && !sess.destroyed) {
            conn.healthy = false;
            sess.destroy();
          }
        });
        if (!ok) {
          clearTimeout(ackTimeout);
        }
      } catch {
        clearTimeout(ackTimeout);
      }
    }, intervalMs);
    timer.unref();
    conn.keepaliveTimer = timer;
  }
}

interface ParsedEndpoint {
  readonly origin: string;
  readonly basePath: string;
  readonly isSecure: boolean;
  readonly hostname: string;
  readonly port: number;
}

interface PooledH2Connection {
  readonly session: http2.ClientHttp2Session;
  inFlightStreams: number;
  remoteMaxStreams: number;
  keepaliveTimer: NodeJS.Timeout | undefined;
  healthy: boolean;
}

interface PendingDial {
  readonly promise: Promise<PooledH2Connection>;
  reservedSlots: number;
}

interface EndpointSubchannel {
  readonly endpoint: ParsedEndpoint;
  readonly connections: PooledH2Connection[];
  readonly pendingDials: Set<PendingDial>;
  readonly slotWaiters: Array<() => void>;
  knownMaxStreams: number;
  evicted: boolean;
}

interface AcquiredStreamSlot {
  readonly session: http2.ClientHttp2Session;
  readonly endpoint: ParsedEndpoint;
  release(): void;
}

function parseEndpointUrl(raw: string): ParsedEndpoint {
  const url = new URL(raw);
  if (url.search || url.hash) {
    throw new Error(`Endpoint URL must not contain query or hash: '${raw}'`);
  }
  const isSecure = url.protocol === "https:";
  if (url.protocol !== "http:" && url.protocol !== "https:") {
    throw new Error(
      `Unsupported endpoint protocol '${url.protocol}' in '${raw}'`,
    );
  }
  let basePath = url.pathname || "/";
  while (basePath.length > 1 && basePath.endsWith("/")) {
    basePath = basePath.slice(0, -1);
  }
  const port = url.port ? Number(url.port) : isSecure ? 443 : 80;
  return {
    origin: url.origin,
    basePath,
    isSecure,
    hostname: url.hostname,
    port,
  };
}

async function* toAsyncIterable<T>(
  source: AsyncIterable<T> | Iterable<T>,
): AsyncIterable<T> {
  if (Symbol.asyncIterator in source) {
    yield* source as AsyncIterable<T>;
  } else {
    for (const item of source as Iterable<T>) {
      yield item;
    }
  }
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
    timer.unref();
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

const DEFAULT_DNS_REFRESH_INTERVAL_MS = 30_000;
const DEFAULT_MAX_SESSIONS_PER_ENDPOINT = 4;
