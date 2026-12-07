import type { HeadersInit } from "skir-client";

export type { HeadersInit };

/** Runtime-agnostic header map shapes (compatible with Node `http`/`http2` and plain records). */
export type IncomingHeaderMap = Readonly<
  Record<string, string | string[] | undefined>
>;

export type OutgoingHeaderMap = Record<string, string | string[]>;

/** Converts any {@link HeadersInit} value into a fresh {@link Headers} instance. */
export function toHeaders(init?: HeadersInit): Headers {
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

/** Clones `base` and replaces any header keys present in `extra`. */
export function overrideHeaders(base: Headers, extra?: HeadersInit): Headers {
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

/** Clones `base` and appends all entries from `extra`. */
export function mergeHeaders(base: Headers, extra?: HeadersInit): Headers {
  const out = new Headers(base);
  if (!extra) {
    return out;
  }
  const parsed = toHeaders(extra);
  parsed.forEach((value, key) => {
    out.append(key, value);
  });
  return out;
}

/** Serializes user `Headers` to outgoing HTTP headers, filtering reserved protocol headers. */
export function headersToOutgoingHttpHeaders(
  headers: Headers,
): OutgoingHeaderMap {
  const out: OutgoingHeaderMap = {};
  const cookies =
    typeof headers.getSetCookie === "function"
      ? headers.getSetCookie()
      : undefined;
  if (cookies && cookies.length > 0) {
    out["set-cookie"] = cookies.length === 1 ? cookies[0]! : cookies;
  }
  headers.forEach((value, rawKey) => {
    const k = rawKey.toLowerCase();
    if (k === "set-cookie" || RESERVED_PROTOCOL_HEADERS.has(k)) {
      return;
    }
    out[k] = value;
  });
  return out;
}

/** Serializes user `Headers` to a `Record<string, string[]>` for the `0x02` End-Of-Stream JSON envelope. */
export function headersToWireMultiMap(
  headers: Headers,
): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  const cookies =
    typeof headers.getSetCookie === "function"
      ? headers.getSetCookie()
      : undefined;
  if (cookies && cookies.length > 0) {
    out["set-cookie"] = [...cookies];
  }
  headers.forEach((value, rawKey) => {
    const k = rawKey.toLowerCase();
    if (k === "set-cookie" || RESERVED_PROTOCOL_HEADERS.has(k)) {
      return;
    }
    out[k] = [value];
  });
  return out;
}

/** Parses a `Record<string, string[]>` from a `0x02` End-Of-Stream JSON envelope into Web `Headers`. */
export function headersFromWireMultiMap(
  record: Readonly<Record<string, readonly string[]>> | undefined,
): Headers {
  const headers = new Headers();
  if (!record) {
    return headers;
  }
  for (const [rawKey, vals] of Object.entries(record)) {
    const k = rawKey.toLowerCase();
    if (
      RESERVED_PROTOCOL_HEADERS.has(k) ||
      !VALID_HEADER_KEY.test(k) ||
      !Array.isArray(vals)
    ) {
      continue;
    }
    for (const v of vals) {
      if (typeof v === "string") {
        try {
          headers.append(k, v);
        } catch {
          // Ignore malformed wire header values.
        }
      }
    }
  }
  return headers;
}

/** Clones Web `Headers` (e.g. from `fetch()`), filtering reserved SkirRPC protocol headers. */
export function headersFromFetchHeaders(fetchHeaders: Headers): Headers {
  const out = new Headers();
  fetchHeaders.forEach((rawVal, rawKey) => {
    const k = rawKey.toLowerCase();
    if (RESERVED_PROTOCOL_HEADERS.has(k) || !VALID_HEADER_KEY.test(k)) {
      return;
    }
    out.append(k, rawVal);
  });
  return out;
}

/** Converts incoming Node HTTP/1.1 or HTTP/2 headers/trailers into Web `Headers`. */
export function headersFromIncomingHeaders(
  incoming: IncomingHeaderMap,
): Headers {
  const out = new Headers();
  for (const [rawKey, rawVal] of Object.entries(incoming)) {
    if (rawVal === undefined || rawKey.startsWith(":")) {
      continue;
    }
    const k = rawKey.toLowerCase();
    if (RESERVED_PROTOCOL_HEADERS.has(k) || !VALID_HEADER_KEY.test(k)) {
      continue;
    }
    if (Array.isArray(rawVal)) {
      for (const item of rawVal) {
        try {
          out.append(k, item);
        } catch {
          // Ignore invalid header values.
        }
      }
    } else {
      try {
        out.append(k, rawVal);
      } catch {
        // Ignore invalid header values.
      }
    }
  }
  return out;
}

const VALID_HEADER_KEY = /^[a-z0-9._-]+$/;

const RESERVED_PROTOCOL_HEADERS = new Set([
  "content-type",
  "content-length",
  "content-encoding",
  "transfer-encoding",
  "connection",
  "keep-alive",
  "upgrade",
  "host",
  "te",
  "skir-status",
  "skir-message",
  "skir-error-details-bin",
  "skir-encoding",
  "skir-accept-encoding",
  "skir-timeout",
]);
