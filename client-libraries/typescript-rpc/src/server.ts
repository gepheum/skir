import * as http from "node:http";
import * as http2 from "node:http2";
import * as net from "node:net";
import * as tls from "node:tls";
import {
  ServiceError,
  type AnyMethod,
  type BidiStreamingMethod,
  type Json,
  type Method,
  type RequestStreamingMethod,
  type ResponseStreamingMethod,
} from "skir-client";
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
  encodeEndStreamFrame,
  encodeEnvelopeFrame,
  FrameDecoder,
  isFramedContentType,
  serializeMessage,
} from "./framing.js";
import {
  headersFromIncomingHeaders,
  headersToOutgoingHttpHeaders,
  mergeHeaders,
  type IncomingHeaderMap,
  type OutgoingHeaderMap,
} from "./headers.js";
import {
  HealthCheckMethod,
  HealthRegistry,
  HealthWatchMethod,
  type ServingStatus,
} from "./health.js";
import {
  writeFrameWithBackpressure,
  type WritableRpcStream,
} from "./node-streams.js";
import {
  encodeStatusMessage,
  RpcError,
  rpcErrorCodeToHttpStatus,
  serviceErrorToRpcError,
  type RpcStatusCode,
} from "./status.js";
import { parseTimeoutHeader } from "./timeout.js";

/**
 * Server-side per-call context passed to every method handler and server
 * interceptor.
 */
export interface ServerCallContext<AuthMeta = undefined> {
  /** The RPC method descriptor being invoked. */
  readonly method: AnyMethod<any, any>;
  /** Incoming HTTP request headers. */
  readonly requestHeaders: Headers;
  /**
   * Mutable initial response headers. Populate before yielding/returning the
   * first response message (or call {@link flushResponseHeaders} to send them
   * immediately on streaming RPCs).
   */
  readonly responseHeaders: Headers;
  /**
   * Mutable trailing response headers sent in the terminal End-Of-Stream
   * envelope when the call finishes (both on success and when throwing an
   * `RpcError`).
   */
  readonly responseTrailers: Headers;
  /** Explicitly flushes initial HTTP response headers before the first message. */
  flushResponseHeaders(): void;
  /** Cooperative cancellation signal aborted on client stream cancellation or deadline expiry. */
  readonly signal: AbortSignal;
  /** Absolute deadline in Unix epoch milliseconds, if a timeout was set. */
  readonly deadlineEpochMs: number | undefined;
  /** Milliseconds remaining before {@link deadlineEpochMs}, or `undefined` if unbounded. */
  remainingTimeMs(): number | undefined;
  /** Remote peer address (`ip:port`). */
  readonly peer: string;
  /** Target `:authority` / `Host` header. */
  readonly authority: string;
  /** Wire protocol over which this call arrived (`"framed"` or `"simple"`). */
  readonly protocol: "framed" | "simple";
  /** Verified peer TLS certificate when running with TLS/mTLS, or `undefined`. */
  readonly tlsPeerCertificate: tls.PeerCertificate | undefined;
  /** Custom authentication/application context produced by `authExtractor`. */
  auth: AuthMeta;
}

/**
 * Unified server interceptor supporting all 4 RPC cardinalities.
 */
export type ServerInterceptor<AuthMeta = any> = (
  call: {
    readonly context: ServerCallContext<AuthMeta>;
    readonly requests: AsyncIterable<unknown>;
  },
  next: (requests: AsyncIterable<unknown>) => AsyncIterable<unknown>,
) => AsyncIterable<unknown>;

/** Push-based writer passed to {@link usingStreamWriter} handlers. */
export interface ServerStreamWriter<Response> {
  write(message: Response): Promise<void>;
  close(): void;
}

const DEFAULT_INBOUND_STREAM_HIGH_WATER_MARK = 16;

/**
 * Adapts an imperative push-based callback (`await writer.write(msg)`) into a
 * streaming handler compatible with {@link RpcServer.addMethod} for
 * response-streaming and bidirectional-streaming methods.
 *
 * Useful when pushing messages from event-listener callbacks instead of an
 * `async function*` generator. When the callback resolves, `writer.close()` is
 * called automatically; if it throws or rejects, the stream aborts with that
 * error.
 *
 * @example
 * ```ts
 * server.addMethod(
 *   WatchUsers,
 *   usingStreamWriter(async (req, writer, ctx) => {
 *     await writer.write(event);
 *   }),
 * );
 * ```
 */
export function usingStreamWriter<Input, Response, AuthMeta = any>(
  handler: (
    input: Input,
    writer: ServerStreamWriter<Response>,
    context: ServerCallContext<AuthMeta>,
  ) => Promise<void> | void,
  options?: {
    /** Outbound message buffer high-water mark before `writer.write()` applies backpressure. Defaults to `16`. */
    readonly highWaterMark?: number;
  },
): (
  input: Input,
  context: ServerCallContext<AuthMeta>,
) => AsyncIterable<Response> {
  return (
    input: Input,
    context: ServerCallContext<AuthMeta>,
  ): AsyncIterable<Response> => {
    const queue = new AsyncPushQueue<Response>({
      highWaterMark: options?.highWaterMark ?? 16,
    });
    const writer: ServerStreamWriter<Response> = {
      write: async (msg: Response): Promise<void> => {
        await queue.pushAsync(msg, context.signal);
      },
      close: (): void => {
        queue.close();
      },
    };
    Promise.resolve()
      .then(() => handler(input, writer, context))
      .then(
        () => queue.close(),
        (err: unknown) => queue.abort(err),
      );
    return queue;
  };
}

/** Context passed to `canSendUnknownErrorMessage` and `errorLogger` callbacks on {@link RpcServer}. */
export interface ServerErrorInfo<AuthMeta = unknown> {
  readonly error: unknown;
  readonly method: AnyMethod<any, any>;
  readonly context: ServerCallContext<AuthMeta>;
}

/** TLS / mTLS configuration for {@link RpcServer}. */
export interface TlsServerOptions {
  readonly key: string | Buffer | Array<string | Buffer>;
  readonly cert: string | Buffer | Array<string | Buffer>;
  readonly ca?: string | Buffer | Array<string | Buffer>;
  /** When `true`, requires and verifies client TLS certificates (mTLS). */
  readonly requireClientCert?: boolean;
}

/** Binding options for {@link RpcServer.listen}. */
export interface ListenOptions {
  /** TCP port (`0` selects an ephemeral available port). Defaults to `0`. */
  readonly port?: number;
  /** Host/interface to bind. Defaults to `"127.0.0.1"`. */
  readonly host?: string;
  /** Overrides `basePath` configured in constructor if provided. */
  readonly basePath?: string;
}

/** Configuration options for {@link RpcServer}. */
export interface RpcServerOptions<AuthMeta = undefined> {
  /**
   * URL path prefix where RPC endpoints are mounted (e.g. `"/myapi"` or `"/"`).
   * Defaults to `"/"`.
   */
  readonly basePath?: string;

  /** Optional TLS / mTLS configuration. When omitted, runs cleartext `h2c` + HTTP/1.1. */
  readonly tls?: TlsServerOptions;

  /**
   * Extracts typed `AuthMeta` from incoming request headers & call context
   * before invoking method handlers. May throw an {@link RpcError} (e.g.
   * `UNAUTHENTICATED` or `PERMISSION_DENIED`).
   */
  readonly authExtractor?: (
    headers: Headers,
    context: Omit<ServerCallContext<AuthMeta>, "auth">,
  ) => Promise<AuthMeta> | AuthMeta;

  /** Server-side interceptors executed in registration order around every RPC. */
  readonly interceptors?: readonly ServerInterceptor<AuthMeta>[];

  /**
   * Whether to keep unrecognized values when deserializing requests.
   *
   * **WARNING:** Only enable this for data from trusted sources. Malicious
   * actors could inject fields with IDs not yet defined in your schema. If you
   * preserve this data and later define those IDs in a future schema version,
   * the injected data could be deserialized as valid fields, leading to
   * security vulnerabilities or data corruption.
   *
   * Defaults to `false`.
   */
  readonly keepUnrecognizedValues?: boolean;

  /**
   * Maximum allowed container nesting depth when deserializing incoming
   * request payloads (both Skir binary and JSON).
   *
   * Setting a non-negative limit protects the server from denial-of-service
   * attacks (such as `RangeError: Maximum call stack size exceeded`) caused by
   * maliciously crafted, deeply nested payloads. Requests exceeding this limit
   * are rejected with `invalid_argument` (framed) or HTTP 400 (HTTP/1.1 unary)
   * before recursive parsing occurs.
   *
   * Negative values disable the check. Defaults to `128`.
   */
  readonly maxNestingDepth?: number;

  /**
   * Whether unexpected (non-`RpcError`, non-`ServiceError`) error messages may
   * be exposed to clients. Defaults to `false` (masks as `"internal server error"`).
   */
  readonly canSendUnknownErrorMessage?:
    boolean | ((info: ServerErrorInfo<AuthMeta>) => boolean);

  /** Callback invoked when an unexpected error is thrown in a handler. */
  readonly errorLogger?: (info: ServerErrorInfo<AuthMeta>) => void;

  /** Maximum inbound uncompressed message size in bytes. Defaults to 4 MiB. */
  readonly maxReceiveMessageBytes?: number;

  /** Maximum outbound uncompressed message size in bytes. Defaults to 4 MiB. */
  readonly maxSendMessageBytes?: number;

  /** Default server response compression when accepted by client (`"gzip"`, `"br"`, `"deflate"`, `"identity"`). */
  readonly responseCompression?:
    "identity" | "gzip" | "deflate" | "br" | (string & {});

  /** Minimum bytes before compressing a response message. Defaults to `256`. */
  readonly minCompressionBytes?: number;

  /** Custom compression codecs to register alongside `gzip`, `deflate`, and `br`. */
  readonly compressionCodecs?: readonly CompressionCodec[];

  /** HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` per connection. Defaults to `256`. */
  readonly maxConcurrentStreams?: number;

  /** HTTP/2 session memory limit in MiB (`maxSessionMemory`). Defaults to `64`. */
  readonly maxSessionMemoryMb?: number;

  /** Enables built-in Health Check (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`). Defaults to `true`. */
  readonly enableHealthService?: boolean;

  /** Enables permissive CORS headers for browser / `WebStreamingRpcClient` / Skir Studio clients. Defaults to `true`. */
  readonly enableCors?: boolean;

  /**
   * Custom URL for the Skir Studio standalone JS bundle.
   *
   * Only used when {@link exposeSchema} is `true` (the default).
   */
  readonly studioAppJsUrl?: string;

  /**
   * Whether to expose the service's method signatures and schema via the
   * `?list` reflection endpoint and the `?studio` (or empty query) Skir Studio
   * web UI.
   *
   * Set to `false` in production if you do not want clients to inspect your
   * service's schema or access Skir Studio. When `false`, requests to `?list`,
   * `?studio`, or an empty query return HTTP 404.
   *
   * Defaults to `true`.
   */
  readonly exposeSchema?: boolean;
}

/** Bound address returned by {@link RpcServer.listen}. */
export interface BoundServerAddress {
  readonly host: string;
  readonly port: number;
  readonly basePath: string;
  readonly protocol: "http" | "https";
  /** Full base URL suitable for passing directly to `new StreamingRpcClient(address.url)`, `new WebStreamingRpcClient(address.url)`, or `new SimpleRpcClient(address.url)`. */
  readonly url: string;
}

/**
 * HTTP/2 SkirRPC server built on `node:http2` and `node:http`, with full
 * single-port backward compatibility for HTTP/1.1 SkirRPC clients
 * (`SimpleRpcClient` / `ServiceClient`).
 *
 * Supports:
 * - HTTP/2 (`h2` with TLS/mTLS and cleartext `h2c` prior knowledge)
 * - Browser / Edge `fetch()` streaming over HTTP/1.1 & HTTP/2 via `0x02` End-Of-Stream frames
 * - Unary, response-streaming, request-streaming, and bidirectional-streaming RPCs
 * - HTTP/1.1 unary client compatibility (`POST` & `GET`) on the same port
 * - Built-in Health Checking, Server Reflection, Skir Studio, compression,
 *   deadlines, cooperative cancellation, interceptors, and graceful `GOAWAY` drain.
 */
export class RpcServer<AuthMeta = undefined> {
  private readonly methodsByNumber = new Map<
    number,
    RegisteredMethod<AuthMeta>
  >();
  private readonly interceptors: ServerInterceptor<AuthMeta>[];
  private readonly compressionRegistry: CompressionRegistry;
  private readonly healthRegistry = new HealthRegistry();
  private readonly options: RpcServerOptions<AuthMeta>;
  private basePath: string;

  private outerServer: net.Server | tls.Server | undefined;
  private h2Server: http2.Http2Server | undefined;
  private h1Server: http.Server | undefined;
  private readonly activeH2Sessions = new Set<http2.ServerHttp2Session>();
  private readonly activeSockets = new Set<net.Socket>();
  private inFlightCalls = 0;
  private readonly drainWaiters: Array<() => void> = [];
  private shuttingDown = false;
  private boundAddress: BoundServerAddress | undefined;

  constructor(options?: RpcServerOptions<AuthMeta>) {
    this.options = options ?? {};
    this.basePath = normalizeBasePath(options?.basePath);
    this.interceptors = options?.interceptors ? [...options.interceptors] : [];
    this.compressionRegistry = new CompressionRegistry(
      options?.compressionCodecs,
    );

    const selfHealthWatch = (
      service: string,
      ctx: ServerCallContext<AuthMeta>,
    ): AsyncIterable<string> => this.healthRegistry.handleWatch(service, ctx);

    if (options?.enableHealthService ?? true) {
      this.registerInternalMethod(HealthCheckMethod, true, (reqs) =>
        singleValueIterable(
          takeSingleRequest(
            reqs as AsyncIterable<string>,
            HealthCheckMethod.name,
          ).then((service) => this.healthRegistry.handleCheck(service)),
        ),
      );
      this.registerInternalMethod(
        HealthWatchMethod,
        true,
        async function* (reqs, ctx) {
          const service = await takeSingleRequest(
            reqs as AsyncIterable<string>,
            HealthWatchMethod.name,
          );
          yield* selfHealthWatch(service, ctx);
        },
      );
    }
  }

  /** Appends a server interceptor at runtime (before or after method registration). */
  use(interceptor: ServerInterceptor<AuthMeta>): this {
    this.interceptors.push(interceptor);
    return this;
  }

  /** Updates the serving health status reported by `skir.health.Check` / `Watch` / `/healthz`. */
  setHealthStatus(service: string, status: ServingStatus): this {
    this.healthRegistry.setStatus(service, status);
    return this;
  }

  /** Registers a method and infers the handler signature from the method's streaming flags. */
  addMethod<Request, Response>(
    method: Method<Request, Response>,
    handler: (
      request: Request,
      context: ServerCallContext<AuthMeta>,
    ) => Promise<Response> | Response,
  ): this;
  addMethod<Request, Response>(
    method: ResponseStreamingMethod<Request, Response>,
    handler: (
      request: Request,
      context: ServerCallContext<AuthMeta>,
    ) => AsyncIterable<Response>,
  ): this;
  addMethod<Request, Response>(
    method: RequestStreamingMethod<Request, Response>,
    handler: (
      requests: AsyncIterable<Request>,
      context: ServerCallContext<AuthMeta>,
    ) => Promise<Response> | Response,
  ): this;
  addMethod<Request, Response>(
    method: BidiStreamingMethod<Request, Response>,
    handler: (
      requests: AsyncIterable<Request>,
      context: ServerCallContext<AuthMeta>,
    ) => AsyncIterable<Response>,
  ): this;
  addMethod(method: AnyMethod<any, any>, handler: any): this {
    if (method.requestStream && method.responseStream) {
      return this.registerInternalMethod(method, false, (reqs, ctx) =>
        handler(reqs, ctx),
      );
    } else if (method.requestStream) {
      return this.registerInternalMethod(method, false, (reqs, ctx) =>
        singleValueIterable(handler(reqs, ctx)),
      );
    } else if (method.responseStream) {
      return this.registerInternalMethod(
        method,
        false,
        async function* (reqs, ctx) {
          const req = await takeSingleRequest(reqs, method.name);
          yield* handler(req, ctx);
        },
      );
    } else {
      return this.registerInternalMethod(method, false, (reqs, ctx) =>
        singleValueIterable(
          takeSingleRequest(reqs, method.name).then((req) => handler(req, ctx)),
        ),
      );
    }
  }

  /** Returns the currently bound address if listening, or `undefined`. */
  get address(): BoundServerAddress | undefined {
    return this.boundAddress;
  }

  /** Starts listening for HTTP/2 and HTTP/1.1 RPC traffic on the configured port. */
  async listen(options?: ListenOptions): Promise<BoundServerAddress> {
    if (this.outerServer) {
      throw new Error("RpcServer is already listening");
    }
    if (options?.basePath !== undefined) {
      this.basePath = normalizeBasePath(options.basePath);
    }
    this.shuttingDown = false;

    const port = options?.port ?? 0;
    const host = options?.host ?? "127.0.0.1";
    const h2Settings: http2.Settings = {
      maxConcurrentStreams: this.options.maxConcurrentStreams ?? 256,
    };
    const maxSessionMemory = this.options.maxSessionMemoryMb ?? 64;

    const h2Server = http2.createServer({
      settings: h2Settings,
      maxSessionMemory,
    });
    this.wireH2Server(h2Server);
    this.h2Server = h2Server;

    const h1Server = http.createServer((req, res) => {
      void this.handleHttp1Request(req, res);
    });
    h1Server.headersTimeout = 30_000;
    this.h1Server = h1Server;

    if (this.options.tls) {
      const tlsOpts = this.options.tls;
      const tlsServer = tls.createServer(
        {
          key: tlsOpts.key,
          cert: tlsOpts.cert,
          ca: tlsOpts.ca,
          requestCert: Boolean(tlsOpts.requireClientCert),
          rejectUnauthorized: Boolean(tlsOpts.requireClientCert),
          ALPNProtocols: ["h2", "http/1.1"],
        },
        (tlsSocket) => {
          this.trackSocket(tlsSocket);
          if (tlsSocket.alpnProtocol === "h2") {
            h2Server.emit("connection", tlsSocket);
          } else {
            h1Server.emit("connection", tlsSocket);
          }
        },
      );
      tlsServer.on("connection", (rawSocket) => {
        this.trackSocket(rawSocket);
      });
      tlsServer.on("tlsClientError", () => {
        // Handled at socket level; prevent unhandled error crash.
      });
      this.outerServer = tlsServer;
    } else {
      const muxServer = net.createServer({ pauseOnConnect: true }, (socket) => {
        this.trackSocket(socket);
        const timer = setTimeout(() => {
          socket.destroy();
        }, 10_000);
        timer.unref();

        const tryDemux = (): void => {
          const chunk = socket.read(4) as Buffer | null;
          if (!chunk) {
            if (socket.readableEnded || socket.destroyed) {
              clearTimeout(timer);
              socket.destroy();
              return;
            }
            socket.once("readable", tryDemux);
            return;
          }
          clearTimeout(timer);
          socket.off("error", onPreMuxError);
          socket.unshift(chunk);
          if (
            chunk.byteLength >= 4 &&
            chunk[0] === 0x50 &&
            chunk[1] === 0x52 &&
            chunk[2] === 0x49 &&
            chunk[3] === 0x20
          ) {
            h2Server.emit("connection", socket);
          } else {
            h1Server.emit("connection", socket);
          }
          socket.resume();
        };

        const onPreMuxError = (): void => {
          clearTimeout(timer);
          socket.destroy();
        };
        socket.once("error", onPreMuxError);
        socket.once("readable", tryDemux);
      });
      this.outerServer = muxServer;
    }

    await new Promise<void>((resolve, reject) => {
      const onError = (err: Error): void => {
        this.outerServer?.off("listening", onListening);
        reject(err);
      };
      const onListening = (): void => {
        this.outerServer?.off("error", onError);
        resolve();
      };
      this.outerServer!.once("error", onError);
      this.outerServer!.once("listening", onListening);
      this.outerServer!.listen(port, host);
    });

    const rawAddr = this.outerServer.address() as net.AddressInfo;
    const protocol = this.options.tls ? "https" : "http";
    const connectHost =
      rawAddr.address === "0.0.0.0" || rawAddr.address === "::"
        ? "127.0.0.1"
        : rawAddr.family === "IPv6"
          ? `[${rawAddr.address}]`
          : rawAddr.address;
    const pathPart = this.basePath === "/" ? "" : this.basePath;

    this.boundAddress = {
      host: rawAddr.address,
      port: rawAddr.port,
      basePath: this.basePath,
      protocol,
      url: `${protocol}://${connectHost}:${rawAddr.port}${pathPart}`,
    };
    return this.boundAddress;
  }

  /**
   * Gracefully drains active RPCs (sending HTTP/2 `GOAWAY` to connected clients
   * and setting overall health to `"NOT_SERVING"`) before closing the server.
   */
  async shutdown(options?: { readonly gracePeriodMs?: number }): Promise<void> {
    if (!this.outerServer || this.shuttingDown) {
      return;
    }
    this.shuttingDown = true;
    this.healthRegistry.setStatus("", "NOT_SERVING");

    const outer = this.outerServer;
    this.outerServer = undefined;
    this.boundAddress = undefined;

    // Stop accepting new TCP connections.
    const closeOuterPromise = new Promise<void>((resolve) => {
      outer.close(() => resolve());
    });

    // Initiate graceful HTTP/2 session close (sends GOAWAY and waits for all
    // open streams to flush their final DATA/END_STREAM frames before closing).
    const graceMs = options?.gracePeriodMs ?? 5_000;
    const h2ClosePromises = [...this.activeH2Sessions].map(
      (session) =>
        new Promise<void>((resolve) => {
          if (session.destroyed) {
            resolve();
            return;
          }
          session.once("close", () => resolve());
          if (!session.closed) {
            try {
              session.close();
            } catch {
              resolve();
            }
          }
        }),
    );

    const drainAll = Promise.all([
      ...h2ClosePromises,
      this.inFlightCalls > 0
        ? new Promise<void>((resolve) => this.drainWaiters.push(resolve))
        : Promise.resolve(),
    ]);

    if (graceMs > 0) {
      await Promise.race([
        drainAll,
        new Promise<void>((resolve) => {
          const t = setTimeout(resolve, graceMs);
          t.unref();
        }),
      ]);
    }

    // Force-destroy any sessions that exceeded the grace period.
    for (const session of this.activeH2Sessions) {
      if (!session.destroyed) {
        session.destroy();
      }
    }
    this.activeH2Sessions.clear();

    // Close idle & active HTTP/1.1 keep-alive connections and remaining sockets.
    this.h1Server?.closeIdleConnections();
    this.h1Server?.closeAllConnections();

    for (const sock of this.activeSockets) {
      if (!sock.destroyed) {
        sock.destroy();
      }
    }
    this.activeSockets.clear();

    this.h1Server?.close();
    this.h2Server?.close();
    this.h1Server = undefined;
    this.h2Server = undefined;

    await closeOuterPromise;
  }

  private registerInternalMethod(
    method: AnyMethod<any, any>,
    isBuiltin: boolean,
    invokeStream: (
      requests: AsyncIterable<unknown>,
      ctx: ServerCallContext<AuthMeta>,
    ) => AsyncIterable<unknown>,
  ): this {
    if (this.methodsByNumber.has(method.number)) {
      throw new Error(
        `Method with number ${method.number} ('${method.name}') is already registered`,
      );
    }
    this.methodsByNumber.set(method.number, {
      method,
      isBuiltin,
      invokeStream,
    });
    return this;
  }

  private trackSocket(socket: net.Socket): void {
    this.activeSockets.add(socket);
    socket.once("close", () => {
      this.activeSockets.delete(socket);
    });
  }

  private wireH2Server(server: http2.Http2Server): void {
    server.on("session", (session) => {
      this.activeH2Sessions.add(session);
      session.once("close", () => {
        this.activeH2Sessions.delete(session);
      });
      session.on("error", () => {
        // Prevent unhandled session error crashes.
      });
    });

    server.on("stream", (stream, headers) => {
      stream.on("error", () => {
        // Handled per-call via close/aborted listeners.
      });
      void this.handleHttp2Stream(stream, headers);
    });
  }

  private onCallStart(): void {
    this.inFlightCalls++;
  }

  private onCallEnd(): void {
    this.inFlightCalls = Math.max(0, this.inFlightCalls - 1);
    if (this.inFlightCalls === 0 && this.drainWaiters.length > 0) {
      while (this.drainWaiters.length > 0) {
        this.drainWaiters.shift()!();
      }
    }
  }

  private getReflectedMethodsPayload(): {
    readonly methods: ReadonlyArray<{
      readonly method: string;
      readonly number: number;
      readonly requestStream: boolean;
      readonly responseStream: boolean;
      readonly request: Json;
      readonly response: Json;
      readonly doc?: string;
    }>;
  } {
    const methods = [];
    for (const entry of this.methodsByNumber.values()) {
      if (!entry.isBuiltin) {
        const m = entry.method;
        methods.push({
          method: m.name,
          number: m.number,
          requestStream: Boolean(m.requestStream),
          responseStream: Boolean(m.responseStream),
          request: m.requestSerializer.typeDescriptor.asJson(),
          response: m.responseSerializer.typeDescriptor.asJson(),
          ...(m.doc ? { doc: m.doc } : {}),
        });
      }
    }
    return { methods };
  }

  private resolveMethodByNumberOrName(
    methodNumber: number | undefined,
    methodName: string | undefined,
  ): RegisteredMethod<AuthMeta> {
    if (methodNumber !== undefined) {
      const found = this.methodsByNumber.get(methodNumber);
      if (!found) {
        throw new RpcError(
          "unimplemented",
          `Method not found: ${methodName || "?"} (number: ${methodNumber})`,
        );
      }
      return found;
    }
    if (!methodName) {
      throw new RpcError("invalid_argument", "Missing method identifier");
    }
    const matches: RegisteredMethod<AuthMeta>[] = [];
    for (const entry of this.methodsByNumber.values()) {
      if (entry.method.name === methodName) {
        matches.push(entry);
      }
    }
    if (matches.length === 0) {
      throw new RpcError("unimplemented", `Method not found: ${methodName}`);
    }
    if (matches.length > 1) {
      throw new RpcError(
        "invalid_argument",
        `Method name '${methodName}' is ambiguous; specify method number`,
      );
    }
    return matches[0]!;
  }

  private parseFramedSubpath(
    pathname: string,
  ): { methodName?: string; methodNumber?: number } | undefined {
    let suffix: string;
    if (this.basePath === "/") {
      if (!pathname.startsWith("/") || pathname.length <= 1) {
        return undefined;
      }
      suffix = pathname.slice(1);
    } else {
      const prefix = this.basePath + "/";
      if (!pathname.startsWith(prefix) || pathname.length <= prefix.length) {
        return undefined;
      }
      suffix = pathname.slice(prefix.length);
    }
    if (suffix.includes("/")) {
      return undefined;
    }
    const decoded = decodeURIComponent(suffix);
    const colonIdx = decoded.lastIndexOf(":");
    if (colonIdx >= 0) {
      const namePart = decoded.slice(0, colonIdx);
      const numPart = decoded.slice(colonIdx + 1);
      if (!/^-?[0-9]+$/.test(numPart)) {
        throw new RpcError(
          "invalid_argument",
          `Invalid method number in path '${pathname}'`,
        );
      }
      return {
        methodName: namePart || undefined,
        methodNumber: Number(numPart),
      };
    }
    if (/^-?[0-9]+$/.test(decoded)) {
      return { methodNumber: Number(decoded) };
    }
    return { methodName: decoded };
  }

  private isHealthHttpPath(pathname: string): boolean {
    if (pathname === "/healthz") {
      return true;
    }
    return this.basePath !== "/" && pathname === `${this.basePath}/healthz`;
  }

  private matchesBasePath(pathname: string): boolean {
    if (this.basePath === "/") {
      return pathname === "/";
    }
    return pathname === this.basePath || pathname === `${this.basePath}/`;
  }

  private corsHeaders(): Record<string, string> {
    if (!(this.options.enableCors ?? true)) {
      return {};
    }
    return {
      "access-control-allow-origin": "*",
      "access-control-allow-methods": "GET, POST, OPTIONS",
      "access-control-allow-headers": "*",
      "access-control-expose-headers": "*",
    };
  }

  private normalizeUnknownError(
    err: unknown,
    method: AnyMethod<any, any>,
    ctx: ServerCallContext<AuthMeta>,
  ): RpcError {
    if (err instanceof RpcError) {
      return err;
    }
    if (err instanceof ServiceError) {
      return serviceErrorToRpcError(err);
    }
    if (ctx.signal.aborted && ctx.signal.reason instanceof RpcError) {
      return ctx.signal.reason;
    }
    const info = {
      error: err,
      method,
      context: ctx,
    };
    if (this.options.errorLogger) {
      this.options.errorLogger(info);
    } else {
      console.error(`Error in method ${method.name}:`, err);
    }
    const allow =
      typeof this.options.canSendUnknownErrorMessage === "function"
        ? this.options.canSendUnknownErrorMessage(info)
        : Boolean(this.options.canSendUnknownErrorMessage);
    const msg = allow ? `server error: ${err}` : "internal server error";
    return new RpcError("internal", msg, { cause: err });
  }

  private buildInterceptorChain(
    registered: RegisteredMethod<AuthMeta>,
    ctx: ServerCallContext<AuthMeta>,
  ): (requests: AsyncIterable<unknown>) => AsyncIterable<unknown> {
    let next = (reqs: AsyncIterable<unknown>): AsyncIterable<unknown> =>
      registered.invokeStream(reqs, ctx);

    for (let i = this.interceptors.length - 1; i >= 0; i--) {
      const interceptor = this.interceptors[i]!;
      const downstream = next;
      next = (reqs: AsyncIterable<unknown>): AsyncIterable<unknown> =>
        interceptor({ context: ctx, requests: reqs }, downstream);
    }
    return next;
  }

  // ===========================================================================
  // HTTP/2 Stream Entry Point (Framed + Simple over HTTP/2)
  // ===========================================================================

  private async handleHttp2Stream(
    stream: http2.ServerHttp2Stream,
    headers: http2.IncomingHttpHeaders,
  ): Promise<void> {
    const httpMethod = (headers[":method"] ?? "GET").toUpperCase();
    const rawPath = headers[":path"] ?? "/";
    const qIndex = rawPath.indexOf("?");
    const pathname = qIndex >= 0 ? rawPath.slice(0, qIndex) : rawPath;
    const rawQuery = qIndex >= 0 ? rawPath.slice(qIndex + 1) : "";

    if (httpMethod === "OPTIONS" && (this.options.enableCors ?? true)) {
      stream.respond(
        { ":status": 204, ...this.corsHeaders() },
        { endStream: true },
      );
      return;
    }

    if (
      httpMethod === "GET" &&
      (this.options.enableHealthService ?? true) &&
      this.isHealthHttpPath(pathname)
    ) {
      const params = new URLSearchParams(rawQuery);
      const svc = params.get("service") ?? "";
      const status = this.healthRegistry.getStatus(svc);
      const code =
        status === "SERVING" ? 200 : status === undefined ? 404 : 503;
      const body = status ?? "SERVICE_UNKNOWN";
      stream.respond({
        ":status": code,
        "content-type": "text/plain; charset=utf-8",
        ...this.corsHeaders(),
      });
      stream.end(body);
      return;
    }

    const contentTypeHeader =
      typeof headers["content-type"] === "string"
        ? headers["content-type"]
        : undefined;

    if (httpMethod === "POST" && isFramedContentType(contentTypeHeader)) {
      const authority =
        (typeof headers[":authority"] === "string"
          ? headers[":authority"]
          : typeof headers["host"] === "string"
            ? headers["host"]
            : "") || "";
      await this.executeFramedCall({
        headers,
        pathname,
        socket: stream.session?.socket,
        authority,
        readable: stream,
        writable: stream,
        isClosed: (): boolean => stream.destroyed || stream.closed,
        sendInitialHeaders: (extra): void => {
          stream.respond({
            ":status": 200,
            ...extra,
          });
        },
        end: (): void => {
          if (!stream.destroyed && !stream.closed && !stream.writableEnded) {
            stream.end();
          }
        },
        onPeerCancel: (cb): (() => void) => {
          stream.once("aborted", cb);
          stream.once("close", cb);
          return (): void => {
            stream.off("aborted", cb);
            stream.off("close", cb);
          };
        },
      });
      return;
    }

    // Unconditional HTTP/1.1 unary protocol compatibility on basePath.
    if (this.matchesBasePath(pathname)) {
      let reqBody: string;
      if (httpMethod === "GET") {
        try {
          reqBody = decodeURIComponent(rawQuery);
        } catch {
          this.sendH2PlainResponse(
            stream,
            400,
            "bad request: invalid query encoding",
          );
          return;
        }
      } else if (httpMethod === "POST") {
        const maxBytes =
          this.options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
        const contentLengthHeader = headers["content-length"];
        if (typeof contentLengthHeader === "string") {
          const parsedLength = Number(contentLengthHeader.trim());
          if (Number.isFinite(parsedLength) && parsedLength > maxBytes) {
            this.sendH2PlainResponse(
              stream,
              413,
              `Request body exceeds maximum size (${maxBytes} bytes)`,
            );
            return;
          }
        }
        try {
          reqBody = await this.readFullH2StreamUtf8(stream);
        } catch (err) {
          if (err instanceof RpcError && err.code === "resource_exhausted") {
            this.sendH2PlainResponse(stream, 413, err.message);
            return;
          }
          this.sendH2PlainResponse(
            stream,
            400,
            "bad request: failed to read body",
          );
          return;
        }
      } else {
        this.sendH2PlainResponse(stream, 405, "Method Not Allowed");
        return;
      }

      const rawResp = await this.executeSimpleRequest(
        reqBody,
        headers,
        stream.session?.socket,
      );
      if (!stream.destroyed && !stream.closed) {
        stream.respond({
          ":status": rawResp.statusCode,
          "content-type": rawResp.contentType,
          ...rawResp.extraHeaders,
          ...this.corsHeaders(),
        });
        stream.end(rawResp.data);
      }
      return;
    }

    this.sendH2PlainResponse(stream, 404, "Not Found");
  }

  private sendH2PlainResponse(
    stream: http2.ServerHttp2Stream,
    status: number,
    body: string,
  ): void {
    if (stream.destroyed || stream.closed) {
      return;
    }
    stream.respond({
      ":status": status,
      "content-type": "text/plain; charset=utf-8",
      ...this.corsHeaders(),
    });
    stream.end(body);
  }

  private async readFullH2StreamUtf8(
    stream: http2.ServerHttp2Stream,
  ): Promise<string> {
    const maxBytes =
      this.options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
    const chunks: Buffer[] = [];
    let total = 0;
    for await (const chunk of stream) {
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      total += buf.byteLength;
      if (total > maxBytes) {
        throw new RpcError(
          "resource_exhausted",
          `Request body exceeds maximum size (${maxBytes} bytes)`,
        );
      }
      chunks.push(buf);
    }
    return Buffer.concat(chunks, total).toString("utf8");
  }

  // ===========================================================================
  // Unified Framed Call Engine (HTTP/2 & HTTP/1.1 `fetch()` Streaming)
  // ===========================================================================

  private async executeFramedCall(
    adapter: ServerRpcTransportAdapter,
  ): Promise<void> {
    if (this.shuttingDown) {
      await this.sendEarlyFramedError(
        adapter,
        new RpcError("unavailable", "Server is shutting down"),
      );
      return;
    }

    this.onCallStart();
    let deadlineTimer: NodeJS.Timeout | undefined;

    try {
      // 1. Parse path & look up method.
      let registered: RegisteredMethod<AuthMeta>;
      try {
        const parsedPath = this.parseFramedSubpath(adapter.pathname);
        if (!parsedPath) {
          throw new RpcError(
            "unimplemented",
            `Invalid SkirRPC endpoint path '${adapter.pathname}'`,
          );
        }
        registered = this.resolveMethodByNumberOrName(
          parsedPath.methodNumber,
          parsedPath.methodName,
        );
      } catch (err) {
        const rpcErr =
          err instanceof RpcError
            ? err
            : new RpcError("invalid_argument", String(err));
        await this.sendEarlyFramedError(adapter, rpcErr);
        return;
      }

      // 2. Negotiate inbound & outbound compression codecs.
      const reqEncodingHeader =
        typeof adapter.headers["skir-encoding"] === "string"
          ? adapter.headers["skir-encoding"]
          : undefined;
      const inboundCodec = this.compressionRegistry.get(reqEncodingHeader);
      if (!inboundCodec) {
        await this.sendEarlyFramedError(
          adapter,
          new RpcError(
            "unimplemented",
            `Unsupported request compression encoding '${reqEncodingHeader}'`,
          ),
        );
        return;
      }

      const acceptEncodingHeader =
        typeof adapter.headers["skir-accept-encoding"] === "string"
          ? adapter.headers["skir-accept-encoding"]
          : undefined;
      let outboundCodec: CompressionCodec = IDENTITY_CODEC;
      if (this.options.responseCompression === "identity") {
        outboundCodec = IDENTITY_CODEC;
      } else if (this.options.responseCompression) {
        const preferred = this.compressionRegistry.get(
          this.options.responseCompression,
        );
        if (
          preferred &&
          acceptEncodingHeader
            ?.split(",")
            .some(
              (e) => e.split(";")[0]?.trim().toLowerCase() === preferred.name,
            )
        ) {
          outboundCodec = preferred;
        }
      } else if (acceptEncodingHeader) {
        outboundCodec =
          this.compressionRegistry.negotiate(acceptEncodingHeader) ??
          IDENTITY_CODEC;
      }

      // 3. Set up deadline & cancellation AbortController.
      const abortController = new AbortController();
      const rawTimeout =
        typeof adapter.headers["skir-timeout"] === "string"
          ? adapter.headers["skir-timeout"]
          : typeof adapter.headers["grpc-timeout"] === "string"
            ? adapter.headers["grpc-timeout"]
            : undefined;
      const timeoutMs = parseTimeoutHeader(rawTimeout);
      const deadlineEpochMs =
        timeoutMs !== undefined ? Date.now() + timeoutMs : undefined;

      if (timeoutMs !== undefined) {
        deadlineTimer = setTimeout(() => {
          abortController.abort(
            new RpcError(
              "deadline_exceeded",
              `Deadline exceeded (${timeoutMs}ms)`,
            ),
          );
        }, timeoutMs);
        deadlineTimer.unref();
      }

      let responseCompleted = false;
      const removePeerCancel = adapter.onPeerCancel(() => {
        if (!responseCompleted && !abortController.signal.aborted) {
          abortController.abort(
            new RpcError("cancelled", "Client cancelled stream"),
          );
        }
      });

      // 4. Construct CallContext & run authExtractor.
      const requestHeaders = headersFromIncomingHeaders(adapter.headers);
      const responseHeaders = new Headers();
      const responseTrailers = new Headers();
      let initialHeadersSent = false;

      const sendInitialHeadersIfNeeded = (): void => {
        if (initialHeadersSent || adapter.isClosed()) {
          return;
        }
        initialHeadersSent = true;
        const outHeaders: OutgoingHeaderMap = {
          "content-type": CONTENT_TYPE_SKIR,
          "skir-accept-encoding":
            this.compressionRegistry.acceptEncodingHeaderValue(),
          ...this.corsHeaders(),
          ...headersToOutgoingHttpHeaders(responseHeaders),
        };
        if (outboundCodec.name !== "identity") {
          outHeaders["skir-encoding"] = outboundCodec.name;
        }
        adapter.sendInitialHeaders(outHeaders);
      };

      const rawSock = adapter.socket;
      const peer = rawSock
        ? `${rawSock.remoteAddress ?? "unknown"}:${rawSock.remotePort ?? 0}`
        : "unknown";
      const tlsPeerCertificate =
        rawSock &&
        "getPeerCertificate" in rawSock &&
        (rawSock as tls.TLSSocket).encrypted
          ? (rawSock as tls.TLSSocket).getPeerCertificate()
          : undefined;

      const ctxBase: Omit<ServerCallContext<AuthMeta>, "auth"> = {
        method: registered.method,
        requestHeaders,
        responseHeaders,
        responseTrailers,
        flushResponseHeaders: sendInitialHeadersIfNeeded,
        signal: abortController.signal,
        deadlineEpochMs,
        remainingTimeMs: () =>
          deadlineEpochMs !== undefined
            ? Math.max(0, deadlineEpochMs - Date.now())
            : undefined,
        peer,
        authority: adapter.authority,
        protocol: "framed",
        tlsPeerCertificate,
      };

      let authValue: AuthMeta;
      try {
        authValue = this.options.authExtractor
          ? await this.options.authExtractor(requestHeaders, ctxBase)
          : (undefined as AuthMeta);
      } catch (authErr) {
        removePeerCancel();
        const tempCtx: ServerCallContext<AuthMeta> = {
          ...ctxBase,
          auth: undefined as AuthMeta,
        };
        const rpcErr = this.normalizeUnknownError(
          authErr,
          registered.method,
          tempCtx,
        );
        sendInitialHeadersIfNeeded();
        await this.writeTerminalStatusFrame(
          adapter,
          outboundCodec,
          rpcErr.code,
          rpcErr.message,
          rpcErr.detail,
          mergeHeaders(responseTrailers, rpcErr.headers),
        );
        return;
      }

      const ctx: ServerCallContext<AuthMeta> = {
        ...ctxBase,
        auth: authValue,
      };

      // 5. Wire inbound FrameDecoder -> AsyncPushQueue<Request> with backpressure.
      const requestQueue = new AsyncPushQueue<unknown>({
        highWaterMark: DEFAULT_INBOUND_STREAM_HIGH_WATER_MARK,
        onPause: (): void => {
          if (!adapter.isClosed()) {
            adapter.readable.pause();
          }
        },
        onResume: (): void => {
          if (!adapter.isClosed()) {
            adapter.readable.resume();
          }
        },
      });

      const decoder = new FrameDecoder({
        maxReceiveMessageBytes:
          this.options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
        codec: inboundCodec,
      });

      const keepUnrecognized = Boolean(this.options.keepUnrecognizedValues);
      const maxNestingDepth = this.options.maxNestingDepth ?? 128;
      let pumpChain = Promise.resolve();

      adapter.readable.on("data", (chunk: Buffer | Uint8Array) => {
        const bytes =
          chunk instanceof Uint8Array
            ? new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength)
            : new Uint8Array(Buffer.from(chunk));
        pumpChain = pumpChain
          .then(async () => {
            const frames = await decoder.push(bytes);
            for (const frame of frames) {
              if (frame.kind === "message") {
                const decoded = deserializeMessage(
                  registered.method.requestSerializer,
                  frame.payload,
                  keepUnrecognized,
                  maxNestingDepth,
                );
                requestQueue.push(decoded);
              }
            }
          })
          .catch((err) => {
            requestQueue.abort(err);
          });
      });

      adapter.readable.once("error", (err) => {
        requestQueue.abort(
          new RpcError(
            "unavailable",
            `Inbound stream error: ${err instanceof Error ? err.message : String(err)}`,
            { cause: err },
          ),
        );
      });

      adapter.readable.once("end", () => {
        void pumpChain
          .then(() => {
            decoder.finish();
            requestQueue.close();
          })
          .catch((err) => {
            requestQueue.abort(err);
          });
      });

      const onAbortQueue = (): void => {
        requestQueue.abort(
          abortController.signal.reason instanceof RpcError
            ? abortController.signal.reason
            : new RpcError("cancelled", "Call cancelled"),
        );
      };
      abortController.signal.addEventListener("abort", onAbortQueue, {
        once: true,
      });

      // 6. Execute interceptor + handler pipeline & stream encoded frames back.
      const pipeline = this.buildInterceptorChain(registered, ctx);
      try {
        const responses = pipeline(requestQueue);
        for await (const resMsg of responses) {
          if (abortController.signal.aborted) {
            throw abortController.signal.reason;
          }
          const rawBytes = serializeMessage(
            registered.method.responseSerializer,
            resMsg,
          );
          const frame = await encodeEnvelopeFrame(rawBytes, {
            codec: outboundCodec,
            minCompressionBytes:
              this.options.minCompressionBytes ?? DEFAULT_MIN_COMPRESSION_BYTES,
            maxSendMessageBytes:
              this.options.maxSendMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
          });
          sendInitialHeadersIfNeeded();
          await writeFrameWithBackpressure(
            adapter.writable,
            frame,
            abortController.signal,
          );
        }

        if (abortController.signal.aborted) {
          throw abortController.signal.reason;
        }

        responseCompleted = true;
        sendInitialHeadersIfNeeded();
        await this.writeTerminalStatusFrame(
          adapter,
          outboundCodec,
          "ok",
          undefined,
          undefined,
          responseTrailers,
        );
      } catch (err) {
        responseCompleted = true;
        const rpcErr = this.normalizeUnknownError(err, registered.method, ctx);
        sendInitialHeadersIfNeeded();
        const mergedTrailers = mergeHeaders(responseTrailers, rpcErr.headers);
        await this.writeTerminalStatusFrame(
          adapter,
          outboundCodec,
          rpcErr.code,
          rpcErr.message,
          rpcErr.detail,
          mergedTrailers,
        );
      } finally {
        abortController.signal.removeEventListener("abort", onAbortQueue);
        removePeerCancel();
      }
    } finally {
      if (deadlineTimer) {
        clearTimeout(deadlineTimer);
      }
      this.onCallEnd();
    }
  }

  private async sendEarlyFramedError(
    adapter: ServerRpcTransportAdapter,
    err: RpcError,
  ): Promise<void> {
    if (adapter.isClosed()) {
      return;
    }
    adapter.sendInitialHeaders({
      "content-type": CONTENT_TYPE_SKIR,
      "skir-accept-encoding":
        this.compressionRegistry.acceptEncodingHeaderValue(),
      ...this.corsHeaders(),
    });
    await this.writeTerminalStatusFrame(
      adapter,
      IDENTITY_CODEC,
      err.code,
      err.message,
      err.detail,
      err.headers,
    );
  }

  private async writeTerminalStatusFrame(
    adapter: ServerRpcTransportAdapter,
    codec: CompressionCodec,
    code: RpcStatusCode,
    message: string | undefined,
    detail: string | undefined,
    trailers: Headers,
  ): Promise<void> {
    if (adapter.isClosed()) {
      return;
    }
    try {
      const endFrame = await encodeEndStreamFrame(
        {
          code,
          message,
          detail,
          trailers,
        },
        {
          codec,
          minCompressionBytes:
            this.options.minCompressionBytes ?? DEFAULT_MIN_COMPRESSION_BYTES,
          maxSendMessageBytes:
            this.options.maxSendMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES,
        },
      );
      await writeFrameWithBackpressure(adapter.writable, endFrame);
    } catch {
      // Peer may have already closed the socket/stream after cancelling.
    } finally {
      adapter.end();
    }
  }

  // ===========================================================================
  // HTTP/1.1 Entry Point (Framed `fetch()` + HTTP/1.1 Unary Compatibility)
  // ===========================================================================

  private async handleHttp1Request(
    req: http.IncomingMessage,
    res: http.ServerResponse,
  ): Promise<void> {
    req.on("error", () => {
      // Handled per-request; prevent unhandled socket error crashes.
    });
    res.on("error", () => {
      // Prevent unhandled socket write error crashes on abrupt peer reset.
    });
    const cors = this.corsHeaders();
    const rawUrl = req.url ?? "/";
    const qIdx = rawUrl.indexOf("?");
    const pathname = qIdx >= 0 ? rawUrl.slice(0, qIdx) : rawUrl;
    const rawQuery = qIdx >= 0 ? rawUrl.slice(qIdx + 1) : "";
    const method = (req.method ?? "GET").toUpperCase();

    if (method === "OPTIONS" && (this.options.enableCors ?? true)) {
      res.writeHead(204, cors);
      res.end();
      return;
    }

    if (
      method === "GET" &&
      (this.options.enableHealthService ?? true) &&
      this.isHealthHttpPath(pathname)
    ) {
      const params = new URLSearchParams(rawQuery);
      const svc = params.get("service") ?? "";
      const status = this.healthRegistry.getStatus(svc);
      const code =
        status === "SERVING" ? 200 : status === undefined ? 404 : 503;
      res.writeHead(code, {
        "content-type": "text/plain; charset=utf-8",
        ...cors,
      });
      res.end(status ?? "SERVICE_UNKNOWN");
      return;
    }

    // Framed POST over HTTP/1.1 (e.g. browser `WebStreamingRpcClient` / `fetch()`).
    const contentTypeHeader =
      typeof req.headers["content-type"] === "string"
        ? req.headers["content-type"]
        : undefined;

    if (method === "POST" && isFramedContentType(contentTypeHeader)) {
      req.socket?.setNoDelay(true);
      const authority =
        typeof req.headers["host"] === "string" ? req.headers["host"] : "";
      await this.executeFramedCall({
        headers: req.headers,
        pathname,
        socket: req.socket,
        authority,
        readable: req,
        writable: res,
        isClosed: (): boolean =>
          res.destroyed || res.closed || res.writableEnded,
        sendInitialHeaders: (extra): void => {
          res.writeHead(200, {
            "cache-control": "no-store",
            "x-content-type-options": "nosniff",
            ...extra,
          });
          res.flushHeaders();
        },
        end: (): void => {
          if (!res.destroyed && !res.closed && !res.writableEnded) {
            res.end();
          }
        },
        onPeerCancel: (cb): (() => void) => {
          const onResClose = (): void => {
            if (!res.writableFinished) {
              cb();
            }
          };
          req.once("aborted", cb);
          res.once("close", onResClose);
          return (): void => {
            req.off("aborted", cb);
            res.off("close", onResClose);
          };
        },
      });
      return;
    }

    // Unconditional HTTP/1.1 unary protocol compatibility on basePath.
    if (!this.matchesBasePath(pathname)) {
      res.writeHead(404, {
        "content-type": "text/plain; charset=utf-8",
        ...cors,
      });
      res.end("Not Found");
      return;
    }

    let reqBody: string;
    if (method === "GET") {
      try {
        reqBody = decodeURIComponent(rawQuery);
      } catch {
        res.writeHead(400, {
          "content-type": "text/plain; charset=utf-8",
          ...cors,
        });
        res.end("bad request: invalid query encoding");
        return;
      }
    } else if (method === "POST") {
      const maxBytes =
        this.options.maxReceiveMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES;
      const contentLengthHeader = req.headers["content-length"];
      if (typeof contentLengthHeader === "string") {
        const parsedLength = Number(contentLengthHeader.trim());
        if (Number.isFinite(parsedLength) && parsedLength > maxBytes) {
          res.writeHead(413, {
            "content-type": "text/plain; charset=utf-8",
            connection: "close",
            ...cors,
          });
          res.end("Payload Too Large");
          return;
        }
      }
      const chunks: Buffer[] = [];
      let total = 0;
      try {
        for await (const chunk of req) {
          const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
          total += buf.byteLength;
          if (total > maxBytes) {
            res.writeHead(413, {
              "content-type": "text/plain; charset=utf-8",
              connection: "close",
              ...cors,
            });
            res.end("Payload Too Large");
            return;
          }
          chunks.push(buf);
        }
        reqBody = Buffer.concat(chunks, total).toString("utf8");
      } catch {
        res.writeHead(400, {
          "content-type": "text/plain; charset=utf-8",
          ...cors,
        });
        res.end("bad request: failed to read request body");
        return;
      }
    } else {
      res.writeHead(405, {
        "content-type": "text/plain; charset=utf-8",
        ...cors,
      });
      res.end("Method Not Allowed");
      return;
    }

    const rawResp = await this.executeSimpleRequest(
      reqBody,
      req.headers,
      req.socket,
    );
    res.writeHead(rawResp.statusCode, {
      "content-type": rawResp.contentType,
      ...rawResp.extraHeaders,
      ...cors,
    });
    res.end(rawResp.data);
  }

  private async executeSimpleRequest(
    reqBody: string,
    incomingHeaders: http.IncomingHttpHeaders,
    socket: net.Socket | undefined,
  ): Promise<{
    statusCode: number;
    contentType: string;
    data: string;
    extraHeaders?: OutgoingHeaderMap;
  }> {
    if (reqBody === "list") {
      if (this.options.exposeSchema === false) {
        return {
          statusCode: 404,
          contentType: "text/plain; charset=utf-8",
          data: "not found",
        };
      }
      const jsonCode = JSON.stringify(
        this.getReflectedMethodsPayload(),
        undefined,
        "  ",
      );
      return {
        statusCode: 200,
        contentType: "application/json",
        data: jsonCode,
      };
    }

    if (reqBody === "" || reqBody === "studio") {
      if (this.options.exposeSchema === false) {
        return {
          statusCode: 404,
          contentType: "text/plain; charset=utf-8",
          data: "not found",
        };
      }
      const html = getStudioHtml(
        this.options.studioAppJsUrl ?? DEFAULT_STUDIO_URL,
      );
      return {
        statusCode: 200,
        contentType: "text/html; charset=utf-8",
        data: html,
      };
    }

    let methodName: string | undefined;
    let methodNumber: number | undefined;
    let format: "dense" | "readable";
    let requestData: ["json", Json] | ["json-code", string];

    const maxNestingDepth = this.options.maxNestingDepth ?? 128;
    const firstChar = reqBody.charAt(0);
    if (/\s/.test(firstChar) || firstChar === "{") {
      if (maxNestingDepth >= 0) {
        const depthErr = checkJsonNestingDepth(reqBody, maxNestingDepth + 1);
        if (depthErr !== undefined) {
          return {
            statusCode: 400,
            contentType: "text/plain; charset=utf-8",
            data: `bad request: ${depthErr}`,
          };
        }
      }
      let parsedJson: Record<string, unknown>;
      try {
        const rawParsed: unknown = JSON.parse(reqBody);
        if (
          typeof rawParsed !== "object" ||
          rawParsed === null ||
          Array.isArray(rawParsed)
        ) {
          return {
            statusCode: 400,
            contentType: "text/plain; charset=utf-8",
            data: "bad request: expected JSON object",
          };
        }
        parsedJson = rawParsed as Record<string, unknown>;
      } catch {
        return {
          statusCode: 400,
          contentType: "text/plain; charset=utf-8",
          data: "bad request: invalid JSON",
        };
      }
      const methodField = parsedJson["method"];
      if (methodField === undefined) {
        return {
          statusCode: 400,
          contentType: "text/plain; charset=utf-8",
          data: "bad request: missing 'method' field in JSON",
        };
      }
      if (typeof methodField === "string") {
        methodName = methodField;
      } else if (typeof methodField === "number") {
        methodNumber = methodField;
      } else {
        return {
          statusCode: 400,
          contentType: "text/plain; charset=utf-8",
          data: "bad request: 'method' field must be a string or a number",
        };
      }
      if (parsedJson["request"] === undefined) {
        return {
          statusCode: 400,
          contentType: "text/plain; charset=utf-8",
          data: "bad request: missing 'request' field in JSON",
        };
      }
      format = "readable";
      requestData = ["json", parsedJson["request"] as Json];
    } else {
      const match = reqBody.match(/^([^:]*):([^:]*):([^:]*):([\S\s]*)$/);
      if (!match) {
        return {
          statusCode: 400,
          contentType: "text/plain; charset=utf-8",
          data: "bad request: invalid request format",
        };
      }
      methodName = match[1] || undefined;
      const numStr = match[2]!;
      format = match[3] === "readable" ? "readable" : "dense";
      requestData = ["json-code", match[4]!];
      if (numStr) {
        if (!/^-?[0-9]+$/.test(numStr)) {
          return {
            statusCode: 400,
            contentType: "text/plain; charset=utf-8",
            data: "bad request: can't parse method number",
          };
        }
        methodNumber = Number(numStr);
      }
    }

    let registered: RegisteredMethod<AuthMeta>;
    try {
      registered = this.resolveMethodByNumberOrName(methodNumber, methodName);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      return {
        statusCode: 400,
        contentType: "text/plain; charset=utf-8",
        data: `bad request: ${msg}`,
      };
    }

    if (registered.method.requestStream || registered.method.responseStream) {
      return {
        statusCode: 400,
        contentType: "text/plain; charset=utf-8",
        data: `bad request: streaming method '${registered.method.name}' requires the SkirRPC framed protocol`,
      };
    }

    const keep = this.options.keepUnrecognizedValues
      ? "keep-unrecognized-values"
      : undefined;
    let decodedReq: unknown;
    try {
      decodedReq =
        requestData[0] === "json"
          ? registered.method.requestSerializer.fromJson(requestData[1], keep)
          : registered.method.requestSerializer.fromJsonCode(
              requestData[1],
              keep,
              maxNestingDepth,
            );
    } catch (e) {
      return {
        statusCode: 400,
        contentType: "text/plain; charset=utf-8",
        data: `bad request: can't parse JSON: ${e}`,
      };
    }

    this.onCallStart();
    try {
      const abortController = new AbortController();
      const requestHeaders = headersFromIncomingHeaders(incomingHeaders);
      const responseHeaders = new Headers();
      const responseTrailers = new Headers();
      const peer = socket
        ? `${socket.remoteAddress ?? "unknown"}:${socket.remotePort ?? 0}`
        : "unknown";
      const tlsPeerCertificate =
        socket &&
        "getPeerCertificate" in socket &&
        (socket as tls.TLSSocket).encrypted
          ? (socket as tls.TLSSocket).getPeerCertificate()
          : undefined;
      const authority =
        typeof incomingHeaders["host"] === "string"
          ? incomingHeaders["host"]
          : "";

      const ctxBase: Omit<ServerCallContext<AuthMeta>, "auth"> = {
        method: registered.method,
        requestHeaders,
        responseHeaders,
        responseTrailers,
        flushResponseHeaders: (): void => {},
        signal: abortController.signal,
        deadlineEpochMs: undefined,
        remainingTimeMs: (): undefined => undefined,
        peer,
        authority,
        protocol: "simple",
        tlsPeerCertificate,
      };

      const authValue = this.options.authExtractor
        ? await this.options.authExtractor(requestHeaders, ctxBase)
        : (undefined as AuthMeta);

      const ctx: ServerCallContext<AuthMeta> = {
        ...ctxBase,
        auth: authValue,
      };

      const pipeline = this.buildInterceptorChain(registered, ctx);
      let responseValue: unknown;
      let hasResponse = false;
      for await (const item of pipeline(singleValueIterable(decodedReq))) {
        responseValue = item;
        hasResponse = true;
      }
      if (!hasResponse) {
        throw new RpcError("internal", "Unary handler produced no response");
      }

      const jsonCode = registered.method.responseSerializer.toJsonCode(
        responseValue,
        format,
      );
      return {
        statusCode: 200,
        contentType: "application/json",
        data: jsonCode,
        extraHeaders: headersToOutgoingHttpHeaders(responseHeaders),
      };
    } catch (err) {
      if (err instanceof ServiceError) {
        const raw = err.toRawResponse();
        return {
          statusCode: raw.statusCode,
          contentType: raw.contentType,
          data: raw.data,
        };
      }
      const dummyCtx = {
        method: registered.method,
        requestHeaders: new Headers(),
        responseHeaders: new Headers(),
        responseTrailers: new Headers(),
        flushResponseHeaders: (): void => {},
        signal: new AbortController().signal,
        deadlineEpochMs: undefined,
        remainingTimeMs: (): undefined => undefined,
        peer: "unknown",
        authority: "",
        protocol: "simple" as const,
        tlsPeerCertificate: undefined,
        auth: undefined as AuthMeta,
      };
      const rpcErr = this.normalizeUnknownError(
        err,
        registered.method,
        dummyCtx,
      );
      const extraHeaders: OutgoingHeaderMap = {};
      if (rpcErr.detail !== "") {
        extraHeaders["skir-detail"] = encodeStatusMessage(rpcErr.detail);
      }
      return {
        statusCode: rpcErrorCodeToHttpStatus(rpcErr.code),
        contentType: "text/plain; charset=utf-8",
        data: rpcErr.message,
        extraHeaders,
      };
    } finally {
      this.onCallEnd();
    }
  }
}

interface RegisteredMethod<AuthMeta> {
  readonly method: AnyMethod<any, any>;
  readonly isBuiltin: boolean;
  readonly invokeStream: (
    requests: AsyncIterable<unknown>,
    ctx: ServerCallContext<AuthMeta>,
  ) => AsyncIterable<unknown>;
}

interface ServerRpcTransportAdapter {
  readonly headers: IncomingHeaderMap;
  readonly pathname: string;
  readonly socket: net.Socket | undefined;
  readonly authority: string;
  readonly readable: NodeJS.ReadableStream & {
    pause(): unknown;
    resume(): unknown;
  };
  readonly writable: WritableRpcStream;
  isClosed(): boolean;
  sendInitialHeaders(headers: OutgoingHeaderMap): void;
  end(): void;
  onPeerCancel(cb: () => void): () => void;
}

const DEFAULT_STUDIO_URL =
  "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

function normalizeBasePath(raw: string | undefined): string {
  if (!raw || raw === "/") {
    return "/";
  }
  let p = raw.trim();
  if (!p.startsWith("/")) {
    p = "/" + p;
  }
  while (p.length > 1 && p.endsWith("/")) {
    p = p.slice(0, -1);
  }
  return p;
}

function getStudioHtml(studioAppJsUrl: string): string {
  const safeUrl = new URL(studioAppJsUrl).toString();
  return `<!DOCTYPE html>
<html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>">
    <script src="${safeUrl}"></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>
`;
}

async function takeSingleRequest<T>(
  requests: AsyncIterable<T>,
  methodName: string,
): Promise<T> {
  const iterator = requests[Symbol.asyncIterator]();
  const first = await iterator.next();
  if (first.done) {
    throw new RpcError(
      "invalid_argument",
      `Missing request message for method '${methodName}'`,
    );
  }
  const second = await iterator.next();
  if (!second.done) {
    throw new RpcError(
      "invalid_argument",
      `Method '${methodName}' expects a single request message, received multiple`,
    );
  }
  return first.value;
}

async function* singleValueIterable<T>(
  promise: Promise<T> | T,
): AsyncIterable<T> {
  yield await promise;
}

function checkJsonNestingDepth(
  jsonCode: string,
  maxNestingDepth: number,
): string | undefined {
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = 0; i < jsonCode.length; i++) {
    const ch = jsonCode.charCodeAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch === 0x5c /* \\ */) {
        escaped = true;
      } else if (ch === 0x22 /* " */) {
        inString = false;
      }
    } else if (ch === 0x22 /* " */) {
      inString = true;
    } else if (ch === 0x5b /* [ */ || ch === 0x7b /* { */) {
      depth++;
      if (depth > maxNestingDepth) {
        return `Maximum JSON nesting depth ${maxNestingDepth} exceeded`;
      }
    } else if (ch === 0x5d /* ] */ || ch === 0x7d /* } */) {
      depth--;
      if (depth < 0) {
        return "Unmatched JSON closing delimiter";
      }
    }
  }
  if (inString || depth !== 0) {
    return "Unterminated JSON string or container";
  }
  return undefined;
}
