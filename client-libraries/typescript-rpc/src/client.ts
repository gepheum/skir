import * as dns from "node:dns";
import * as http2 from "node:http2";
import {
  ServiceClient,
  SimpleRpcClient,
  type AnyMethod,
  type BidiStreamingMethod,
  type Method,
  type RequestStreamingMethod,
  type ResponseStreamingMethod,
} from "skir-client";
import { base64ToBytes } from "./base64.js";
import {
  collectSingleResponse,
  combineAbortSignals,
  createLazyServerStreamingCall,
  executeClientCallPipeline,
  invokeUnaryWithRetry,
  singleItemAsyncIterable,
  sleepWithAbort,
  toAsyncIterable,
  type BidiDuplexCall,
  type CallOptions,
  type ClientInterceptCall,
  type ClientInterceptor,
  type ClientWritableCall,
  type InterceptedClientStream,
  type RetryPolicy,
  type ServerStreamingCall,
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
  headersFromIncomingHeaders,
  headersToOutgoingHttpHeaders,
  mergeHeaders,
  type HeadersInit,
} from "./headers.js";
import {
  HealthCheckMethod,
  HealthWatchMethod,
  type ServingStatus,
} from "./health.js";
import { writeFrameWithBackpressure } from "./node-streams.js";
import {
  attachPackedErrorDetails,
  decodeErrorDetailsWire,
  decodeStatusMessage,
  httpStatusToRpcErrorCode,
  parseRpcStatusCode,
  RpcError,
} from "./status.js";
import { formatTimeoutHeader } from "./timeout.js";

export { ServiceClient, SimpleRpcClient };
export type {
  BidiDuplexCall,
  CallOptions,
  ClientWritableCall,
  RetryPolicy,
  ServerStreamingCall,
};

/** TLS / mTLS options when connecting to `https://` endpoints. */
export interface TlsClientOptions {
  readonly ca?: string | Buffer | Array<string | Buffer>;
  readonly cert?: string | Buffer | Array<string | Buffer>;
  readonly key?: string | Buffer | Array<string | Buffer>;
  readonly servername?: string;
  readonly rejectUnauthorized?: boolean;
}

/** Configuration options for {@link StreamingRpcClient}. */
export interface StreamingRpcClientOptions {
  /**
   * Default HTTP headers (or async provider, e.g. OAuth bearer token refresh)
   * attached to every outgoing RPC.
   */
  readonly headers?:
    | HeadersInit
    | ((method: AnyMethod<any, any>) => Promise<HeadersInit> | HeadersInit);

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
  readonly tls?: TlsClientOptions;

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
  readonly dnsResolver?: (hostname: string) => Promise<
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

/**
 * Multiplexed Node.js HTTP/2 SkirRPC client supporting all 4 RPC modes
 * (unary, response-streaming, request-streaming, and full-duplex bidirectional
 * streaming), session pooling, `dns:///` load balancing, `waitForReady`,
 * `PING` keepalives, deadlines, retries, `gzip`/`br`/`deflate` compression,
 * mTLS, and interceptors.
 *
 * Compatible with HTTP/2 SkirRPC services (`RpcServer`).
 */
export class StreamingRpcClient {
  private readonly isDnsTarget: boolean;
  private readonly dnsTemplate:
    | { readonly template: ParsedEndpoint; readonly isHttps: boolean }
    | undefined;
  private readonly options: StreamingRpcClientOptions;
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

  constructor(
    target: string | readonly string[],
    options?: StreamingRpcClientOptions,
  ) {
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
        throw new Error("StreamingRpcClient endpoints array must not be empty");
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

  // ===========================================================================
  // RPC Invocation Methods
  // ===========================================================================

  /**
   * Invokes an RPC method (unary, response-streaming, request-streaming, or
   * bidirectional-streaming), inferring request and response types from the
   * method descriptor.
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
  invokeRemote<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    requests: AsyncIterable<Request> | Iterable<Request>,
    options?: CallOptions,
  ): Promise<Response>;
  invokeRemote<Request, Response>(
    method: BidiStreamingMethod<Request, Response>,
    requests: AsyncIterable<Request> | Iterable<Request>,
    options?: CallOptions,
  ): ServerStreamingCall<Response>;
  invokeRemote(
    method: AnyMethod<any, any>,
    reqOrReqs: any,
    options?: CallOptions,
  ): any {
    if (method.requestStream && method.responseStream) {
      return createLazyServerStreamingCall(() =>
        this.startPipeline(method, toAsyncIterable(reqOrReqs), options),
      );
    } else if (method.requestStream) {
      return this.invokeRequestStreamImpl(method, reqOrReqs, options);
    } else if (method.responseStream) {
      return createLazyServerStreamingCall(() =>
        this.startPipeline(method, singleItemAsyncIterable(reqOrReqs), options),
      );
    } else {
      return invokeUnaryWithRetry({
        method,
        request: reqOrReqs,
        callOptions: options,
        defaultRetryPolicy: this.options.retryPolicy,
        defaultTimeoutMs: this.options.defaultTimeoutMs,
        isClosed: () => this.closed,
        startPipeline: (m, reqs, opts) => this.startPipeline(m, reqs, opts),
      });
    }
  }

  /**
   * Opens an imperative push-based stream (`write`, `end`) for a
   * request-streaming or bidirectional-streaming method.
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
      return this.openBidiStreamImpl(method, options);
    } else {
      return this.openRequestStreamImpl(method, options);
    }
  }

  // ===========================================================================
  // Core Pipeline & HTTP/2 Transport
  // ===========================================================================

  private async invokeRequestStreamImpl<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    requests: AsyncIterable<Request> | Iterable<Request>,
    options?: CallOptions,
  ): Promise<Response> {
    const stream = await this.startPipeline(
      method,
      toAsyncIterable(requests),
      options,
    );
    return collectSingleResponse<Response>(stream, method.name);
  }

  private openRequestStreamImpl<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    options?: CallOptions,
  ): ClientWritableCall<Request, Response> {
    const outboundQueue = new AsyncPushQueue<Request>({
      highWaterMark: this.options.streamHighWaterMark ?? 16,
    });

    const streamPromise = this.startPipeline(method, outboundQueue, options);
    const resultPromise = streamPromise.then((s) =>
      collectSingleResponse<Response>(s, method.name),
    );
    resultPromise.catch(() => {});
    const writeSignal = combineAbortSignals(
      options?.signal,
      options?.parentContext?.signal,
    );

    const headersPromise = streamPromise.then((s) => s.headers);
    const trailersPromise = streamPromise.then((s) => s.trailers);
    headersPromise.catch(() => {});
    trailersPromise.catch(() => {});

    return {
      write: async (msg: Request): Promise<void> => {
        await outboundQueue.pushAsync(msg, writeSignal);
      },
      end: (): void => {
        outboundQueue.close();
      },
      response: resultPromise,
      headers: headersPromise,
      trailers: trailersPromise,
      cancel: (reason?: string): void => {
        outboundQueue.abort(
          new RpcError("cancelled", reason ?? "Client cancelled stream"),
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
    const serverPart = createLazyServerStreamingCall<Response>(() =>
      this.startPipeline(method, outboundQueue, options),
    );
    const writeSignal = combineAbortSignals(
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
      get headers(): Promise<Headers> {
        return serverPart.headers;
      },
      get trailers(): Promise<Headers> {
        return serverPart.trailers;
      },
      cancel: (reason?: string): void => {
        outboundQueue.abort(
          new RpcError("cancelled", reason ?? "Client cancelled stream"),
        );
        serverPart.cancel(reason);
      },
      [Symbol.asyncIterator]: () => serverPart[Symbol.asyncIterator](),
    };
  }

  private async startPipeline(
    method: AnyMethod<any, any>,
    requests: AsyncIterable<unknown>,
    options?: CallOptions,
  ): Promise<InterceptedClientStream> {
    if (this.closed) {
      throw new RpcError("failed_precondition", "StreamingRpcClient is closed");
    }
    return executeClientCallPipeline({
      method,
      requests,
      callOptions: options,
      defaultHeaders: this.options.headers,
      defaultTimeoutMs: this.options.defaultTimeoutMs,
      interceptors: this.interceptors,
      invokeTransport: (c, reqs, opts) =>
        this.invokeHttp2Transport(c, reqs, opts),
    });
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
            : new RpcError("cancelled", "Call cancelled by AbortSignal"),
        );
      } else {
        call.signal.addEventListener(
          "abort",
          () => {
            abortController.abort(
              call.signal?.reason instanceof RpcError
                ? call.signal.reason
                : new RpcError("cancelled", "Call cancelled by AbortSignal"),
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
          new RpcError("deadline_exceeded", "Deadline already expired"),
        );
      } else {
        deadlineTimer = setTimeout(() => {
          abortController.abort(
            new RpcError(
              "deadline_exceeded",
              `Deadline exceeded (${remainingMs}ms)`,
            ),
          );
        }, remainingMs);
        deadlineTimer.unref();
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
            : new RpcError("cancelled", "Call cancelled");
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
          new RpcError("cancelled", reason ?? "Call cancelled"),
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
            "invalid_argument",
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
                "unavailable",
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
        ...headersToOutgoingHttpHeaders(call.headers),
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
          new RpcError("unavailable", `Failed to open HTTP/2 stream: ${err}`, {
            cause: err,
          }),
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
              "internal",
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
          resolveHeaders(headersFromIncomingHeaders(respHeaders));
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
                if (frame.envelope.code !== "ok") {
                  if (!headersSettled) {
                    headersSettled = true;
                    resolveHeaders(
                      headersFromIncomingHeaders(initialRawHeaders),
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
                          headers: frame.envelope.trailers,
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
            new RpcError("unavailable", `HTTP/2 stream error: ${err.message}`, {
              cause: err,
            }),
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
                ? mergeHeaders(
                    headersFromIncomingHeaders(trailingRawHeaders),
                    endStreamEnvelope.trailers,
                  )
                : endStreamEnvelope.trailers;

              if (!headersSettled) {
                headersSettled = true;
                resolveHeaders(headersFromIncomingHeaders(initialRawHeaders));
              }
              if (!trailersSettled) {
                trailersSettled = true;
                resolveTrailers(finalTrailers);
              }
              if (endStreamEnvelope.code !== "ok") {
                settleFailure(
                  attachPackedErrorDetails(
                    new RpcError(
                      endStreamEnvelope.code,
                      endStreamEnvelope.message,
                      {
                        headers: finalTrailers,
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

            const parsedHeaders = headersFromIncomingHeaders(statusSource);

            if (!headersSettled) {
              headersSettled = true;
              resolveHeaders(
                trailingRawHeaders
                  ? headersFromIncomingHeaders(initialRawHeaders)
                  : new Headers(),
              );
            }
            if (!trailersSettled) {
              trailersSettled = true;
              resolveTrailers(parsedHeaders);
            }

            if (rawStatus === undefined) {
              if (httpStatus !== 200) {
                settleFailure(
                  new RpcError(
                    httpStatusToRpcErrorCode(httpStatus),
                    `HTTP status ${httpStatus}`,
                    { headers: parsedHeaders },
                  ),
                );
                return;
              }
              settleFailure(
                new RpcError(
                  "unavailable",
                  "Stream closed before receiving SkirRPC end-of-stream frame",
                  { headers: parsedHeaders },
                ),
              );
              return;
            }

            const code = parseRpcStatusCode(rawStatus);
            if (code !== "ok") {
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
                    headers: parsedHeaders,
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
            settleFailure(new RpcError("cancelled", "Stream cancelled"));
          } else {
            settleFailure(
              new RpcError(
                "unavailable",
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
          this.options.dnsResolver ??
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
            "unavailable",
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
        throw new RpcError(
          "failed_precondition",
          "StreamingRpcClient is closed",
        );
      }
      if (params.signal.aborted) {
        throw params.signal.reason instanceof RpcError
          ? params.signal.reason
          : new RpcError("cancelled", "Call cancelled");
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
            "deadline_exceeded",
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
      throw new RpcError("unavailable", "No endpoints available");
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
          "unavailable",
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
          : new RpcError("cancelled", "Call cancelled"),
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
            : new RpcError("cancelled", "Call cancelled"),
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
        throw new RpcError("unavailable", "Subchannel closed");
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
          reject(new RpcError("cancelled", "Subchannel closed while dialing"));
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
              "unavailable",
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
              "unavailable",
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

const DEFAULT_DNS_REFRESH_INTERVAL_MS = 30_000;
const DEFAULT_MAX_SESSIONS_PER_ENDPOINT = 4;
