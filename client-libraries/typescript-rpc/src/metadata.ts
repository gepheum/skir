import { base64ToBytes, bytesToBase64 } from "./base64.js";

/** Runtime-agnostic header map shapes (compatible with Node `http`/`http2` and plain records). */
export type IncomingHeaderMap = Readonly<
  Record<string, string | string[] | undefined>
>;

export type OutgoingHeaderMap = Record<string, string | string[]>;

/** Accepted initializer forms for {@link Metadata}. */
export type MetadataInit =
  | Metadata
  | Readonly<
      Record<
        string,
        string | Uint8Array | readonly (string | Uint8Array)[] | undefined
      >
    >
  | Iterable<readonly [string, string | Uint8Array]>;

/**
 * Case-insensitive multi-value RPC metadata container used for initial request
 * headers, initial response headers, and trailing response metadata.
 *
 * Keys ending in `"-bin"` hold binary `Uint8Array` values (base64-encoded on
 * the wire, matching gRPC); all other keys hold ASCII strings.
 */
export class Metadata implements Iterable<[string, string | Uint8Array]> {
  private readonly map = new Map<string, string[]>();

  constructor(init?: MetadataInit) {
    if (!init) {
      return;
    }
    if (init instanceof Metadata) {
      for (const [k, vals] of init.map.entries()) {
        this.map.set(k, [...vals]);
      }
    } else if (Symbol.iterator in init) {
      for (const [k, v] of init) {
        this.appendAny(k, v);
      }
    } else {
      for (const [k, raw] of Object.entries(init)) {
        if (raw === undefined) {
          continue;
        }
        if (Array.isArray(raw)) {
          for (const item of raw) {
            this.appendAny(k, item);
          }
        } else {
          this.appendAny(k, raw as MetadataValue);
        }
      }
    }
  }

  static from(init?: MetadataInit): Metadata {
    return init instanceof Metadata ? init.clone() : new Metadata(init);
  }

  /** Replaces all values for an ASCII metadata key. */
  set(key: string, value: string): this {
    const k = normalizeKey(key);
    if (isBinaryKey(k)) {
      throw new Error(`Use setBinary() for '-bin' metadata key '${key}'`);
    }
    this.map.set(k, [sanitizeAsciiValue(key, value)]);
    return this;
  }

  /** Appends a value for an ASCII metadata key. */
  append(key: string, value: string): this {
    const k = normalizeKey(key);
    if (isBinaryKey(k)) {
      throw new Error(`Use appendBinary() for '-bin' metadata key '${key}'`);
    }
    this.appendWireRaw(k, sanitizeAsciiValue(key, value));
    return this;
  }

  /** Replaces all values for a `*-bin` binary metadata key. */
  setBinary(key: string, value: Uint8Array): this {
    const k = normalizeKey(key);
    if (!isBinaryKey(k)) {
      throw new Error(`Binary metadata key '${key}' must end with '-bin'`);
    }
    this.map.set(k, [bytesToBase64(value)]);
    return this;
  }

  /** Appends a binary value for a `*-bin` metadata key. */
  appendBinary(key: string, value: Uint8Array): this {
    const k = normalizeKey(key);
    if (!isBinaryKey(k)) {
      throw new Error(`Binary metadata key '${key}' must end with '-bin'`);
    }
    this.appendWireRaw(k, bytesToBase64(value));
    return this;
  }

  /** Returns the first string value for an ASCII key, or `undefined`. */
  get(key: string): string | undefined {
    const k = normalizeKey(key);
    if (isBinaryKey(k)) {
      return undefined;
    }
    return this.map.get(k)?.[0];
  }

  /** Returns all string values for an ASCII key. */
  getAll(key: string): readonly string[] {
    const k = normalizeKey(key);
    if (isBinaryKey(k)) {
      return [];
    }
    return this.map.get(k) ?? [];
  }

  /** Returns the first decoded `Uint8Array` value for a `*-bin` key, or `undefined`. */
  getBinary(key: string): Uint8Array | undefined {
    const k = normalizeKey(key);
    if (!isBinaryKey(k)) {
      return undefined;
    }
    const b64 = this.map.get(k)?.[0];
    return b64 !== undefined ? base64ToBytes(b64) : undefined;
  }

  /** Returns all decoded `Uint8Array` values for a `*-bin` key. */
  getAllBinary(key: string): readonly Uint8Array[] {
    const k = normalizeKey(key);
    if (!isBinaryKey(k)) {
      return [];
    }
    const list = this.map.get(k);
    if (!list) {
      return [];
    }
    return list.map((b64) => base64ToBytes(b64));
  }

  has(key: string): boolean {
    const k = normalizeKey(key);
    return (this.map.get(k)?.length ?? 0) > 0;
  }

  delete(key: string): boolean {
    return this.map.delete(normalizeKey(key));
  }

  get size(): number {
    return this.map.size;
  }

  clone(): Metadata {
    return new Metadata(this);
  }

  /** Merges entries from `other` into `this` (appending values for existing keys). */
  merge(other?: MetadataInit): this {
    if (!other) {
      return this;
    }
    const m = other instanceof Metadata ? other : new Metadata(other);
    for (const [k, vals] of m.map.entries()) {
      for (const v of vals) {
        this.appendWireRaw(k, v);
      }
    }
    return this;
  }

  *[Symbol.iterator](): Iterator<[string, string | Uint8Array]> {
    for (const [k, vals] of this.map.entries()) {
      const bin = isBinaryKey(k);
      for (const v of vals) {
        yield [k, bin ? base64ToBytes(v) : v];
      }
    }
  }

  /** Serializes user metadata to outgoing HTTP headers, filtering reserved protocol headers. */
  toOutgoingHttpHeaders(): OutgoingHeaderMap {
    const headers: OutgoingHeaderMap = {};
    for (const [k, vals] of this.map.entries()) {
      if (RESERVED_PROTOCOL_HEADERS.has(k) || vals.length === 0) {
        continue;
      }
      headers[k] = vals.length === 1 ? vals[0]! : [...vals];
    }
    return headers;
  }

  /** Serializes user metadata to a `Record<string, string[]>` for the `0x02` End-Of-Stream JSON envelope. */
  toWireMultiMap(): Record<string, string[]> {
    const out: Record<string, string[]> = {};
    for (const [k, vals] of this.map.entries()) {
      if (RESERVED_PROTOCOL_HEADERS.has(k) || vals.length === 0) {
        continue;
      }
      out[k] = [...vals];
    }
    return out;
  }

  /** Parses a `Record<string, string[]>` from a `0x02` End-Of-Stream JSON envelope. */
  static fromWireMultiMap(
    record: Readonly<Record<string, readonly string[]>> | undefined,
  ): Metadata {
    const meta = new Metadata();
    if (!record) {
      return meta;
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
          meta.appendWireRaw(k, v);
        }
      }
    }
    return meta;
  }

  /** Parses Web `Headers` (e.g. from browser `fetch()`) into a {@link Metadata} instance. */
  static fromFetchHeaders(headers: Headers): Metadata {
    const meta = new Metadata();
    headers.forEach((rawVal, rawKey) => {
      const k = rawKey.toLowerCase();
      if (RESERVED_PROTOCOL_HEADERS.has(k) || !VALID_HEADER_KEY.test(k)) {
        return;
      }
      if (isBinaryKey(k)) {
        for (const part of rawVal.split(",")) {
          meta.appendWireRaw(k, part.trim());
        }
      } else {
        meta.appendWireRaw(k, rawVal);
      }
    });
    return meta;
  }

  /** Parses incoming Node HTTP/1.1 or HTTP/2 headers/trailers into a {@link Metadata} instance. */
  static fromIncomingHeaders(headers: IncomingHeaderMap): Metadata {
    const meta = new Metadata();
    for (const [rawKey, rawVal] of Object.entries(headers)) {
      if (rawVal === undefined || rawKey.startsWith(":")) {
        continue;
      }
      const k = rawKey.toLowerCase();
      if (RESERVED_PROTOCOL_HEADERS.has(k) || !VALID_HEADER_KEY.test(k)) {
        continue;
      }
      if (Array.isArray(rawVal)) {
        for (const item of rawVal) {
          if (isBinaryKey(k)) {
            for (const part of item.split(",")) {
              meta.appendWireRaw(k, part.trim());
            }
          } else {
            meta.appendWireRaw(k, item);
          }
        }
      } else if (isBinaryKey(k)) {
        for (const part of rawVal.split(",")) {
          meta.appendWireRaw(k, part.trim());
        }
      } else {
        meta.appendWireRaw(k, rawVal);
      }
    }
    return meta;
  }

  private appendAny(key: string, value: MetadataValue): void {
    const k = normalizeKey(key);
    if (isBinaryKey(k)) {
      const bytes = typeof value === "string" ? base64ToBytes(value) : value;
      this.appendWireRaw(k, bytesToBase64(bytes));
    } else {
      if (typeof value !== "string") {
        throw new Error(
          `Binary Uint8Array metadata requires a '-bin' key suffix (got '${key}')`,
        );
      }
      this.appendWireRaw(k, sanitizeAsciiValue(key, value));
    }
  }

  private appendWireRaw(normalizedKey: string, wireValue: string): void {
    const existing = this.map.get(normalizedKey);
    if (existing) {
      existing.push(wireValue);
    } else {
      this.map.set(normalizedKey, [wireValue]);
    }
  }
}

const VALID_HEADER_KEY = /^[a-z0-9._-]+$/;
const PRINTABLE_ASCII_VALUE = /^[\x20-\x7e]*$/;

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

function normalizeKey(key: string): string {
  const lower = key.trim().toLowerCase();
  if (!lower || lower.startsWith(":") || !VALID_HEADER_KEY.test(lower)) {
    throw new Error(`Invalid metadata key: '${key}'`);
  }
  return lower;
}

function sanitizeAsciiValue(key: string, value: string): string {
  const trimmed = value.trim();
  if (!PRINTABLE_ASCII_VALUE.test(trimmed)) {
    throw new Error(
      `Metadata value for key '${key}' must contain only printable ASCII characters (use a '-bin' key for binary or non-ASCII data)`,
    );
  }
  return trimmed;
}

function isBinaryKey(normalizedKey: string): boolean {
  return normalizedKey.endsWith("-bin");
}

type MetadataValue = string | Uint8Array;
