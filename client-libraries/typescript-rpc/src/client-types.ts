import type { AnyMethod } from "skir-client";
import type { Metadata } from "./metadata.js";
import type { RpcCode } from "./status.js";

/** Automatic retry policy for unary RPCs. */
export interface RetryPolicy {
  /** Maximum total attempts including the initial call (e.g. `3` = 1 call + up to 2 retries). */
  readonly maxAttempts: number;
  /** Initial backoff delay in milliseconds. Defaults to `50`. */
  readonly initialBackoffMs?: number;
  /** Maximum backoff cap in milliseconds. Defaults to `2000`. */
  readonly maxBackoffMs?: number;
  /** Exponential multiplier per attempt. Defaults to `2`. */
  readonly backoffMultiplier?: number;
  /** Whether to apply ±20% random jitter to backoff delays. Defaults to `true`. */
  readonly jitter?: boolean;
  /** Status codes eligible for retry. Defaults to `[RpcCode.UNAVAILABLE]`. */
  readonly retryableStatusCodes?: readonly RpcCode[];
}

/** Streaming call handle returned by `invoke` for server-streaming and bidirectional-streaming methods. */
export interface ServerStreamingCall<Response> extends AsyncIterable<Response> {
  readonly headers: Promise<Metadata>;
  readonly trailers: Promise<Metadata>;
  cancel(reason?: string): void;
}

/** Context visible to {@link ClientInterceptor}s. */
export interface ClientInterceptCall {
  readonly method: AnyMethod<any, any>;
  readonly metadata: Metadata;
  readonly deadlineEpochMs: number | undefined;
  readonly signal: AbortSignal | undefined;
}

/** Low-level transport result wrapped by {@link ClientInterceptor}s. */
export interface InterceptedClientStream {
  readonly headers: Promise<Metadata>;
  readonly trailers: Promise<Metadata>;
  readonly responses: AsyncIterable<unknown>;
  cancel(reason?: string): void;
}

/**
 * Unified client interceptor supporting all 4 RPC cardinalities (logging, auth
 * token injection, distributed tracing, metrics, client-side rate limiting).
 */
export type ClientInterceptor = (
  call: ClientInterceptCall,
  requests: AsyncIterable<unknown>,
  next: (
    call: ClientInterceptCall,
    requests: AsyncIterable<unknown>,
  ) => InterceptedClientStream,
) => InterceptedClientStream;
