import type { Method } from "./method.js";
import type { Serializer } from "./serializers/base.js";
import type { Timestamp } from "./timestamp.js";

/**
 * Simple HTTP/1.1 SkirRPC client built on standard `fetch()` for Node.js,
 * browsers, and edge runtimes.
 *
 * Compatible with HTTP/1.1 and HTTP/2 SkirRPC services. For streaming RPCs, message
 * compression, interceptors, trailing headers, and typed {@link RpcError} details,
 * use `StreamingRpcClient` (in `skir-rpc` package) or `WebStreamingRpcClient`.
 */
export class SimpleRpcClient {
  private readonly serviceUrl: string;
  private readonly options: SimpleRpcClientOptions;
  private readonly legacyGetRequestMetadata:
    | ((m: Method<unknown, unknown>) => Promise<RequestMeta> | RequestMeta)
    | undefined;

  constructor(serviceUrl: string, options?: SimpleRpcClientOptions);
  /**
   * @deprecated Pass {@link SimpleRpcClientOptions} (`{ headers, credentials, ... }`) instead.
   */
  constructor(
    serviceUrl: string,
    getRequestMetadata?: (
      m: Method<unknown, unknown>,
    ) => Promise<RequestMeta> | RequestMeta,
  );
  constructor(
    serviceUrl: string,
    optionsOrGetRequestMetadata?:
      | SimpleRpcClientOptions
      | ((m: Method<unknown, unknown>) => Promise<RequestMeta> | RequestMeta),
  ) {
    const url = new URL(serviceUrl);
    if (url.search) {
      throw new Error("Service URL must not contain a query string");
    }
    this.serviceUrl = serviceUrl;
    if (typeof optionsOrGetRequestMetadata === "function") {
      this.legacyGetRequestMetadata = optionsOrGetRequestMetadata;
      this.options = {};
    } else {
      this.options = optionsOrGetRequestMetadata ?? {};
    }
  }

  /**
   * Invokes `method` on the remote server over HTTP/1.1 (`"POST"` by default,
   * or `"GET"` via `{ httpMethod: "GET" }`).
   */
  invokeRemote<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    options?: SimpleCallOptions,
  ): Promise<Response>;
  /**
   * @deprecated Pass `{ httpMethod: "GET" | "POST" }` in {@link SimpleCallOptions} instead.
   */
  invokeRemote<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    httpMethod: "GET" | "POST",
  ): Promise<Response>;
  async invokeRemote<Request, Response>(
    method: Method<Request, Response>,
    request: Request,
    optionsOrHttpMethod?: SimpleCallOptions | "GET" | "POST",
  ): Promise<Response> {
    const callOptions =
      typeof optionsOrHttpMethod === "string" ? undefined : optionsOrHttpMethod;
    const httpMethod: "GET" | "POST" =
      typeof optionsOrHttpMethod === "string"
        ? optionsOrHttpMethod
        : (optionsOrHttpMethod?.httpMethod ?? "POST");

    const requestJson = method.requestSerializer.toJsonCode(request);
    const requestBody = [method.name, method.number, "", requestJson].join(":");

    const legacyMeta: RequestMeta = this.legacyGetRequestMetadata
      ? await Promise.resolve(this.legacyGetRequestMetadata(method))
      : {};
    const requestInit: RequestInit = {
      ...legacyMeta,
    };
    if (this.options.credentials !== undefined) {
      requestInit.credentials = this.options.credentials;
    }

    const defaultHeadersInit =
      typeof this.options.headers === "function"
        ? await this.options.headers(method)
        : this.options.headers;
    if (
      legacyMeta.headers !== undefined ||
      defaultHeadersInit !== undefined ||
      callOptions?.headers !== undefined
    ) {
      let merged = new Headers(legacyMeta.headers);
      merged = overrideHeaders(merged, defaultHeadersInit);
      merged = overrideHeaders(merged, callOptions?.headers);
      requestInit.headers = merged;
    }

    const deadlineEpochMs = resolveSimpleDeadlineMs(
      callOptions,
      this.options.defaultTimeoutMs,
    );
    const userSignal = callOptions?.signal ?? legacyMeta.signal ?? undefined;
    if (userSignal?.aborted) {
      throw new RpcError("cancelled", "Call cancelled before start");
    }

    let timeoutId: ReturnType<typeof setTimeout> | undefined;
    let timedOut = false;
    if (deadlineEpochMs !== undefined) {
      const remaining = deadlineEpochMs - Date.now();
      if (remaining <= 0) {
        throw new RpcError(
          "deadline_exceeded",
          `Deadline exceeded before calling ${method.name}`,
        );
      }
      const timeoutCtrl = new AbortController();
      timeoutId = setTimeout(() => {
        timedOut = true;
        timeoutCtrl.abort();
      }, remaining);
      requestInit.signal = userSignal
        ? AbortSignal.any([userSignal, timeoutCtrl.signal])
        : timeoutCtrl.signal;
    } else if (userSignal) {
      requestInit.signal = userSignal;
    }

    const url = new URL(this.serviceUrl);
    requestInit.method = httpMethod;
    if (httpMethod === "POST") {
      requestInit.body = requestBody;
    } else {
      url.search = encodeURIComponent(requestBody);
    }

    const fetchFn = this.options.fetch ?? globalThis.fetch;
    try {
      let httpResponse: Awaited<ReturnType<typeof fetch>>;
      try {
        httpResponse = await fetchFn(url, requestInit);
      } catch (err) {
        if (timedOut) {
          throw new RpcError(
            "deadline_exceeded",
            `Deadline exceeded calling ${method.name}`,
            { cause: err },
          );
        }
        if (userSignal?.aborted) {
          throw new RpcError("cancelled", "Call cancelled", { cause: err });
        }
        throw new RpcError(
          "unavailable",
          `Network error calling ${method.name}: ${err instanceof Error ? err.message : String(err)}`,
          { cause: err },
        );
      }

      const responseHeaders = new Headers(httpResponse.headers);
      if (callOptions?.onHeaders) {
        callOptions.onHeaders(responseHeaders);
      }

      let responseData: Blob;
      try {
        responseData = await httpResponse.blob();
      } catch (err) {
        if (timedOut) {
          throw new RpcError(
            "deadline_exceeded",
            `Deadline exceeded calling ${method.name}`,
            { cause: err },
          );
        }
        if (userSignal?.aborted) {
          throw new RpcError("cancelled", "Call cancelled", { cause: err });
        }
        throw new RpcError(
          "unavailable",
          `Network error reading response for ${method.name}: ${err instanceof Error ? err.message : String(err)}`,
          { cause: err },
        );
      }

      if (httpResponse.ok) {
        const jsonCode = await responseData.text();
        return (this.options.keepUnrecognizedValues ?? true)
          ? method.responseSerializer.fromJsonCode(
              jsonCode,
              "keep-unrecognized-values",
            )
          : method.responseSerializer.fromJsonCode(jsonCode);
      } else {
        let detailText = "";
        if (/text\/plain\b/.test(responseData.type)) {
          detailText = await responseData.text();
        }
        throw new RpcError(
          httpStatusToRpcErrorCode(httpResponse.status),
          detailText || `HTTP status ${httpResponse.status}`,
          { headers: responseHeaders },
        );
      }
    } finally {
      if (timeoutId !== undefined) {
        clearTimeout(timeoutId);
      }
    }
  }

  /** No-op close method for lifecycle symmetry with streaming clients. */
  async close(): Promise<void> {}
}

/** Configuration options for {@link SimpleRpcClient}. */
export interface SimpleRpcClientOptions {
  /**
   * Default HTTP headers (or async provider, e.g. OAuth bearer token refresh)
   * sent on every outgoing RPC.
   */
  readonly headers?:
    | HeadersInit
    | ((method: Method<any, any>) => Promise<HeadersInit> | HeadersInit);

  /** Default per-call timeout in milliseconds if not overridden in {@link SimpleCallOptions}. */
  readonly defaultTimeoutMs?: number;

  /** Whether to retain unrecognized schema fields/variants in responses. Defaults to `true`. */
  readonly keepUnrecognizedValues?: boolean;

  /** Custom `fetch` implementation (defaults to `globalThis.fetch`). */
  readonly fetch?: typeof globalThis.fetch;

  /** Browser `fetch` credentials mode (`"omit"`, `"same-origin"`, `"include"`). */
  readonly credentials?: "omit" | "same-origin" | "include";
}

/** Per-call options for {@link SimpleRpcClient.invokeRemote}. */
export interface SimpleCallOptions {
  /** HTTP method (`"POST"` by default, or `"GET"` for cacheable query-string requests). */
  readonly httpMethod?: "GET" | "POST";

  /** Additional per-call HTTP headers overriding matching client default header keys. */
  readonly headers?: HeadersInit;

  /** Relative timeout in milliseconds for this call. */
  readonly timeoutMs?: number;

  /** Absolute deadline (`Date`, Skir `Timestamp`, or epoch milliseconds). */
  readonly deadline?: Date | Timestamp | number;

  /** External `AbortSignal` to cancel the in-flight HTTP request. */
  readonly signal?: AbortSignal;

  /** Invoked once HTTP response headers arrive. */
  readonly onHeaders?: (headers: Headers) => void;
}

/** Accepted initializer forms for HTTP/RPC {@link Headers}. */
export type HeadersInit =
  | Headers
  | Readonly<Record<string, string | readonly string[] | undefined>>
  | Iterable<readonly [string, string]>;

/**
 * Structured error thrown by SkirRPC method handlers on the server and
 * surfaced to callers on the client.
 */
export class RpcError extends Error {
  readonly code: RpcErrorCode;
  readonly headers: Headers;
  readonly cause?: unknown;

  constructor(
    code: RpcErrorCode,
    message?: string,
    options?: {
      readonly headers?: HeadersInit;
      readonly cause?: unknown;
    },
  ) {
    const resolvedCode: RpcErrorCode = VALID_RPC_ERROR_CODES.has(code)
      ? code
      : "unknown";
    super(message ?? resolvedCode);
    this.name = "RpcError";
    this.code = resolvedCode;
    this.headers = toHeaders(options?.headers);
    if (options?.cause !== undefined) {
      this.cause = options.cause;
    }
    Object.defineProperty(this, ERROR_DETAILS_SYMBOL, {
      value: [] as PackedErrorDetail[],
      writable: true,
      enumerable: false,
      configurable: true,
    });
  }

  /** Attaches a typed Skir detail payload to this error and returns `this`. */
  withDetail<T>(serializer: Serializer<T>, value: T): this {
    getErrorDetailList(this).push({
      typeId: getSerializerTypeId(serializer),
      payload: UTF8_ENCODER.encode(serializer.toJsonCode(value)),
    });
    return this;
  }

  /** Decodes the first attached detail matching `serializer`, or `undefined`. */
  getDetail<T>(
    serializer: Serializer<T>,
    keep?: "keep-unrecognized-values",
  ): T | undefined {
    const targetId = getSerializerTypeId(serializer);
    for (const entry of getErrorDetailList(this)) {
      if (entry.typeId === targetId) {
        const ab = entry.payload.buffer.slice(
          entry.payload.byteOffset,
          entry.payload.byteOffset + entry.payload.byteLength,
        ) as ArrayBuffer;
        return serializer.fromBytes(ab, keep ?? "keep-unrecognized-values");
      }
    }
    return undefined;
  }

  /** Decodes all attached details matching `serializer`. */
  getDetails<T>(
    serializer: Serializer<T>,
    keep?: "keep-unrecognized-values",
  ): T[] {
    const targetId = getSerializerTypeId(serializer);
    const out: T[] = [];
    for (const entry of getErrorDetailList(this)) {
      if (entry.typeId === targetId) {
        const ab = entry.payload.buffer.slice(
          entry.payload.byteOffset,
          entry.payload.byteOffset + entry.payload.byteLength,
        ) as ArrayBuffer;
        out.push(serializer.fromBytes(ab, keep ?? "keep-unrecognized-values"));
      }
    }
    return out;
  }
}

/**
 * Canonical error status codes for SkirRPC, aligned 1:1 with the 16 non-OK
 * gRPC status codes (`1` through `16`).
 */
export type RpcErrorCode =
  | "cancelled"
  | "unknown"
  | "invalid_argument"
  | "deadline_exceeded"
  | "not_found"
  | "already_exists"
  | "permission_denied"
  | "resource_exhausted"
  | "failed_precondition"
  | "aborted"
  | "out_of_range"
  | "unimplemented"
  | "internal"
  | "unavailable"
  | "data_loss"
  | "unauthenticated";

/**
 * Alias for {@link SimpleRpcClient}, retained for backward compatibility.
 *
 * @deprecated Use {@link SimpleRpcClient} instead.
 */
export const ServiceClient = SimpleRpcClient;
/**
 * Alias for {@link SimpleRpcClient}, retained for backward compatibility.
 *
 * @deprecated Use {@link SimpleRpcClient} instead.
 */
export type ServiceClient = SimpleRpcClient;

/**
 * Metadata of an HTTP request sent by a legacy {@link ServiceClient} callback.
 * @deprecated Use {@link SimpleRpcClientOptions} (`{ headers, credentials, ... }`) instead.
 */
export type RequestMeta = Omit<RequestInit, "body" | "method">;

// =============================================================================
// Un-exported Implementation Details
// =============================================================================

interface PackedErrorDetail {
  readonly typeId: string;
  readonly payload: Uint8Array;
}

const ERROR_DETAILS_SYMBOL = Symbol.for("skir.rpc.errorDetails");

const UTF8_ENCODER = new TextEncoder();

const VALID_RPC_ERROR_CODES: ReadonlySet<string> = new Set<RpcErrorCode>([
  "cancelled",
  "unknown",
  "invalid_argument",
  "deadline_exceeded",
  "not_found",
  "already_exists",
  "permission_denied",
  "resource_exhausted",
  "failed_precondition",
  "aborted",
  "out_of_range",
  "unimplemented",
  "internal",
  "unavailable",
  "data_loss",
  "unauthenticated",
]);

function getErrorDetailList(err: RpcError): PackedErrorDetail[] {
  const carrier = err as unknown as Record<
    symbol,
    PackedErrorDetail[] | undefined
  >;
  let list = carrier[ERROR_DETAILS_SYMBOL];
  if (!list) {
    list = [];
    Object.defineProperty(err, ERROR_DETAILS_SYMBOL, {
      value: list,
      writable: true,
      enumerable: false,
      configurable: true,
    });
  }
  return list;
}

function toHeaders(init?: HeadersInit): Headers {
  const out = new Headers();
  if (!init) {
    return out;
  }
  if (init instanceof Headers) {
    init.forEach((value, key) => {
      out.append(key, value);
    });
  } else if (Symbol.iterator in init) {
    for (const [key, value] of init) {
      out.append(key, value);
    }
  } else {
    for (const [key, raw] of Object.entries(init)) {
      if (raw === undefined) {
        continue;
      }
      if (Array.isArray(raw)) {
        for (const item of raw) {
          out.append(key, item);
        }
      } else {
        out.set(key, raw as string);
      }
    }
  }
  return out;
}

function overrideHeaders(base: Headers, extra?: HeadersInit): Headers {
  const out = new Headers(base);
  if (!extra) {
    return out;
  }
  const parsed = toHeaders(extra);
  parsed.forEach((_val, key) => {
    out.delete(key);
  });
  parsed.forEach((val, key) => {
    out.append(key, val);
  });
  return out;
}

export function httpStatusToRpcErrorCode(httpStatus: number): RpcErrorCode {
  switch (httpStatus) {
    case 400:
    case 422:
      return "invalid_argument";
    case 401:
      return "unauthenticated";
    case 403:
      return "permission_denied";
    case 404:
      return "not_found";
    case 409:
      return "already_exists";
    case 412:
      return "failed_precondition";
    case 416:
      return "out_of_range";
    case 429:
      return "resource_exhausted";
    case 499:
      return "cancelled";
    case 501:
      return "unimplemented";
    case 502:
    case 503:
      return "unavailable";
    case 504:
    case 408:
      return "deadline_exceeded";
    default:
      return httpStatus >= 400 && httpStatus < 500
        ? "failed_precondition"
        : "internal";
  }
}

export function rpcErrorCodeToHttpStatus(code: RpcErrorCode): number {
  switch (code) {
    case "cancelled":
      return 499;
    case "unknown":
      return 500;
    case "invalid_argument":
      return 400;
    case "deadline_exceeded":
      return 504;
    case "not_found":
      return 404;
    case "already_exists":
      return 409;
    case "permission_denied":
      return 403;
    case "resource_exhausted":
      return 429;
    case "failed_precondition":
      return 400;
    case "aborted":
      return 409;
    case "out_of_range":
      return 400;
    case "unimplemented":
      return 501;
    case "internal":
      return 500;
    case "unavailable":
      return 503;
    case "data_loss":
      return 500;
    case "unauthenticated":
      return 401;
  }
}

function getSerializerTypeId<T>(serializer: Serializer<T>): string {
  const desc = serializer.typeDescriptor.asJson() as {
    readonly type?: {
      readonly kind?: string;
      readonly value?: unknown;
    };
  };
  const sig = desc?.type;
  if (sig && typeof sig.kind === "string") {
    if (typeof sig.value === "string") {
      return `${sig.kind}:${sig.value}`;
    }
    return `${sig.kind}:${JSON.stringify(sig.value)}`;
  }
  return "unknown";
}

function resolveSimpleDeadlineMs(
  options: SimpleCallOptions | undefined,
  defaultTimeoutMs: number | undefined,
): number | undefined {
  let result: number | undefined;
  if (options?.deadline !== undefined) {
    result =
      typeof options.deadline === "number"
        ? options.deadline
        : options.deadline instanceof Date
          ? options.deadline.getTime()
          : options.deadline.unixMillis;
  }
  const effectiveTimeoutMs = options?.timeoutMs ?? defaultTimeoutMs;
  if (effectiveTimeoutMs !== undefined) {
    const d = Date.now() + effectiveTimeoutMs;
    result = result === undefined ? d : Math.min(result, d);
  }
  return result;
}
