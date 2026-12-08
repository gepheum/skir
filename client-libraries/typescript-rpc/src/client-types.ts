import type { AnyMethod, Method, Timestamp } from "skir-client";
import { overrideHeaders, toHeaders, type HeadersInit } from "./headers.js";
import { RpcError, type RpcErrorCode } from "./status.js";
import { resolveEffectiveDeadlineMs } from "./timeout.js";

/**
 * Policy controlling automatic client retries on transient unary RPC failures.
 */
export interface RetryPolicy {
  /** Maximum total attempts (including the initial attempt). Defaults to `3`. */
  readonly maxAttempts?: number;
  /** Initial backoff delay in milliseconds before attempt #2. Defaults to `100`. */
  readonly initialBackoffMs?: number;
  /** Maximum backoff cap in milliseconds. Defaults to `5000`. */
  readonly maxBackoffMs?: number;
  /** Exponential backoff multiplier. Defaults to `2`. */
  readonly backoffMultiplier?: number;
  /** Status codes eligible for retry. Defaults to `["unavailable"]`. */
  readonly retryableStatusCodes?: readonly RpcErrorCode[];
  /**
   * Symmetric random jitter ratio applied to backoff intervals (`0.2` adds +/-20%
   * jitter; `false` or `0` disables jitter; `true` is equivalent to `0.2`).
   * Defaults to `0.2`.
   */
  readonly jitter?: number | boolean;
}

/** Per-call options accepted by `WebStreamingRpcClient` and `StreamingRpcClient`. */
export interface CallOptions {
  /** Additional per-call HTTP headers overriding matching client default header keys. */
  readonly headers?: HeadersInit;

  /** Relative timeout in milliseconds for this call. */
  readonly timeoutMs?: number;

  /** Absolute deadline (`Date`, Skir `Timestamp`, or epoch milliseconds). */
  readonly deadline?: Date | Timestamp | number;

  /**
   * Propagates remaining deadline budget and cooperative cancellation (`signal`)
   * from an incoming server handler context to a downstream outgoing RPC.
   */
  readonly parentContext?: {
    readonly deadlineEpochMs?: number;
    readonly signal?: AbortSignal;
  };

  /** External `AbortSignal` to cancel the RPC (sends HTTP/2 `RST_STREAM` or aborts `fetch`). */
  readonly signal?: AbortSignal;

  /** Per-call unary retry policy override (`false` disables retries for this call). */
  readonly retryPolicy?: RetryPolicy | false;

  /** Per-call request compression override (`"identity"`, `"gzip"`, `"deflate"`, `"br"`, etc.). */
  readonly requestCompression?:
    "identity" | "gzip" | "deflate" | "br" | (string & {});

  /** Per-call `waitForReady` override (`StreamingRpcClient` only). */
  readonly waitForReady?: boolean;

  /** Invoked once initial response headers arrive. */
  readonly onHeaders?: (headers: Headers) => void;

  /** Invoked once trailing headers arrive at the end of the call. */
  readonly onTrailers?: (trailers: Headers) => void;
}

/**
 * Returned by response-streaming (and iterable-input bidi-streaming) client calls.
 * Can be consumed directly via `for await (const msg of call)` while exposing
 * `.headers`, `.trailers`, and `.cancel()`.
 */
export interface ServerStreamingCall<Response> extends AsyncIterable<Response> {
  /** Resolves when initial response headers are received from the server. */
  readonly headers: Promise<Headers>;
  /** Resolves when response trailers are received at stream completion. */
  readonly trailers: Promise<Headers>;
  /** Cancels the in-flight stream immediately. */
  cancel(reason?: string): void;
}

/**
 * Returned by `client.openStream(requestStreamingMethod)` for imperative push-based
 * request streaming (`write` / `end` / `await call.response`).
 */
export interface ClientWritableCall<Request, Response> {
  /** Writes a request message to the outbound stream (respecting stream backpressure). */
  write(message: Request): Promise<void>;
  /** Signals half-close (end of client requests) so the server can finish and respond. */
  end(): void;
  /** Resolves to the server's unary response once the call completes. */
  readonly response: Promise<Response>;
  readonly headers: Promise<Headers>;
  readonly trailers: Promise<Headers>;
  cancel(reason?: string): void;
}

/**
 * Returned by `client.openStream(bidiStreamingMethod)` for full-duplex bidirectional
 * streaming: push requests via `.write()` / `.end()` while concurrently reading
 * responses via `for await (const reply of call)`.
 */
export interface BidiDuplexCall<
  Request,
  Response,
> extends ServerStreamingCall<Response> {
  /** Writes a request message to the outbound stream (respecting stream backpressure). */
  write(message: Request): Promise<void>;
  /** Signals half-close (end of client requests) while continuing to read server responses. */
  end(): void;
}

/** Call descriptor passed into {@link ClientInterceptor}s. */
export interface ClientInterceptCall {
  readonly method: AnyMethod<any, any>;
  readonly headers: Headers;
  readonly deadlineEpochMs: number | undefined;
  readonly signal: AbortSignal | undefined;
}

/** Low-level duplex stream abstraction returned through the client interceptor chain. */
export interface InterceptedClientStream {
  readonly headers: Promise<Headers>;
  readonly trailers: Promise<Headers>;
  readonly responses: AsyncIterable<unknown>;
  cancel(reason?: string): void;
}

/**
 * Unified client-side interceptor wrapping unary, response-streaming,
 * request-streaming, and bidirectional-streaming RPCs.
 */
export type ClientInterceptor = (
  call: ClientInterceptCall,
  requests: AsyncIterable<unknown>,
  next: (
    call: ClientInterceptCall,
    requests: AsyncIterable<unknown>,
  ) => InterceptedClientStream,
) => InterceptedClientStream;

export function unrefTimerIfPossible(
  timer: ReturnType<typeof setTimeout>,
): void {
  (timer as { unref?: () => void }).unref?.();
}

export function combineAbortSignals(
  a?: AbortSignal,
  b?: AbortSignal,
): AbortSignal | undefined {
  if (a && b) {
    return AbortSignal.any([a, b]);
  }
  return a ?? b;
}

export async function* singleItemAsyncIterable<T>(item: T): AsyncIterable<T> {
  yield item;
}

export async function* toAsyncIterable<T>(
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

export function sleepWithAbort(
  ms: number,
  signal?: AbortSignal,
): Promise<void> {
  if (ms <= 0) {
    return Promise.resolve();
  }
  if (signal?.aborted) {
    return Promise.reject(
      signal.reason instanceof RpcError
        ? signal.reason
        : new RpcError("cancelled", "Call cancelled"),
    );
  }
  return new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => {
      signal?.removeEventListener("abort", onAbort);
      resolve();
    }, ms);
    unrefTimerIfPossible(timer);
    const onAbort = (): void => {
      clearTimeout(timer);
      reject(
        signal?.reason instanceof RpcError
          ? signal.reason
          : new RpcError("cancelled", "Call cancelled"),
      );
    };
    signal?.addEventListener("abort", onAbort, { once: true });
  });
}

export function createLazyServerStreamingCall<Response>(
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
    get headers(): Promise<Headers> {
      return ensureStarted().then((s) => s.headers);
    },
    get trailers(): Promise<Headers> {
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

export async function collectSingleResponse<Response>(
  stream: InterceptedClientStream,
  methodName: string,
): Promise<Response> {
  let responseValue: Response | undefined;
  let gotValue = false;
  for await (const item of stream.responses) {
    if (gotValue) {
      stream.cancel("Received multiple responses for single-response call");
      throw new RpcError(
        "internal",
        `Received multiple response messages for '${methodName}'`,
      );
    }
    responseValue = item as Response;
    gotValue = true;
  }
  if (!gotValue) {
    throw new RpcError(
      "internal",
      `Server closed stream without returning a response for '${methodName}'`,
    );
  }
  await Promise.all([stream.headers, stream.trailers]);
  return responseValue as Response;
}

export async function executeClientCallPipeline(params: {
  readonly method: AnyMethod<any, any>;
  readonly requests: AsyncIterable<unknown>;
  readonly callOptions: CallOptions | undefined;
  readonly defaultHeaders:
    | HeadersInit
    | ((method: AnyMethod<any, any>) => Promise<HeadersInit> | HeadersInit)
    | undefined;
  readonly defaultTimeoutMs: number | undefined;
  readonly interceptors: readonly ClientInterceptor[];
  readonly invokeTransport: (
    call: ClientInterceptCall,
    requests: AsyncIterable<unknown>,
    options?: CallOptions,
  ) => InterceptedClientStream;
}): Promise<InterceptedClientStream> {
  const {
    method,
    requests,
    callOptions,
    defaultHeaders,
    defaultTimeoutMs,
    interceptors,
    invokeTransport,
  } = params;

  const baseHeadersInit =
    typeof defaultHeaders === "function"
      ? await defaultHeaders(method)
      : defaultHeaders;
  const headers = overrideHeaders(
    toHeaders(baseHeadersInit),
    callOptions?.headers,
  );

  const deadlineEpochMs = resolveEffectiveDeadlineMs({
    timeoutMs: callOptions?.timeoutMs ?? defaultTimeoutMs,
    deadline: callOptions?.deadline,
    parentDeadlineEpochMs: callOptions?.parentContext?.deadlineEpochMs,
  });

  const combinedSignal = combineAbortSignals(
    callOptions?.signal,
    callOptions?.parentContext?.signal,
  );

  const callInfo: ClientInterceptCall = {
    method,
    headers,
    deadlineEpochMs,
    signal: combinedSignal,
  };

  let transportNext = (
    c: ClientInterceptCall,
    reqs: AsyncIterable<unknown>,
  ): InterceptedClientStream => invokeTransport(c, reqs, callOptions);

  for (let i = interceptors.length - 1; i >= 0; i--) {
    const interceptor = interceptors[i]!;
    const downstream = transportNext;
    transportNext = (
      c: ClientInterceptCall,
      reqs: AsyncIterable<unknown>,
    ): InterceptedClientStream => interceptor(c, reqs, downstream);
  }

  const stream = transportNext(callInfo, requests);
  if (callOptions?.onHeaders) {
    const onHeaders = callOptions.onHeaders;
    stream.headers.then(
      (h) => onHeaders(h),
      () => {},
    );
  }
  if (callOptions?.onTrailers) {
    const onTrailers = callOptions.onTrailers;
    stream.trailers.then(
      (t) => onTrailers(t),
      () => {},
    );
  }
  return stream;
}

export async function invokeUnaryWithRetry<Request, Response>(params: {
  readonly method: Method<Request, Response>;
  readonly request: Request;
  readonly callOptions: CallOptions | undefined;
  readonly defaultRetryPolicy: RetryPolicy | undefined;
  readonly defaultTimeoutMs: number | undefined;
  readonly isClosed?: () => boolean;
  readonly startPipeline: (
    method: Method<Request, Response>,
    requests: AsyncIterable<Request>,
    options: CallOptions,
  ) => Promise<InterceptedClientStream>;
}): Promise<Response> {
  const {
    method,
    request,
    callOptions,
    defaultRetryPolicy,
    defaultTimeoutMs,
    isClosed,
    startPipeline,
  } = params;

  const retryPolicy =
    callOptions?.retryPolicy === false
      ? undefined
      : (callOptions?.retryPolicy ?? defaultRetryPolicy);

  const maxAttempts = retryPolicy
    ? Math.max(1, retryPolicy.maxAttempts ?? 3)
    : 1;
  const retryable = new Set<RpcErrorCode>(
    retryPolicy?.retryableStatusCodes ?? ["unavailable"],
  );
  let backoffMs = retryPolicy?.initialBackoffMs ?? 100;
  const maxBackoffMs = retryPolicy?.maxBackoffMs ?? 5_000;
  const multiplier = retryPolicy?.backoffMultiplier ?? 2;
  const rawJitter = retryPolicy?.jitter ?? 0.2;
  const jitterRatio =
    rawJitter === false
      ? 0
      : rawJitter === true
        ? 0.2
        : Math.max(0, Math.min(1, rawJitter));

  const overallDeadlineEpochMs = resolveEffectiveDeadlineMs({
    timeoutMs: callOptions?.timeoutMs ?? defaultTimeoutMs,
    deadline: callOptions?.deadline,
    parentDeadlineEpochMs: callOptions?.parentContext?.deadlineEpochMs,
  });
  const combinedSignal = combineAbortSignals(
    callOptions?.signal,
    callOptions?.parentContext?.signal,
  );

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    try {
      const attemptOpts: CallOptions = {
        ...callOptions,
        deadline: overallDeadlineEpochMs,
        timeoutMs: undefined,
      };
      const stream = await startPipeline(
        method,
        singleItemAsyncIterable(request),
        attemptOpts,
      );
      return await collectSingleResponse<Response>(stream, method.name);
    } catch (err) {
      if (
        isClosed?.() ||
        combinedSignal?.aborted ||
        attempt >= maxAttempts ||
        !(err instanceof RpcError) ||
        !retryable.has(err.code)
      ) {
        throw err;
      }
      const jitterFactor =
        jitterRatio > 0 ? 1 + (Math.random() * 2 - 1) * jitterRatio : 1;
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
  throw new RpcError("internal", "Unreachable retry state");
}
