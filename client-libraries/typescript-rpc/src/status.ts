import { ServiceError, type Serializer } from "skir-client";
import {
  base64ToBytes,
  bytesToBase64,
  decodeUtf8,
  encodeUtf8,
} from "./base64.js";
import { Metadata, type MetadataInit } from "./metadata.js";

/**
 * Canonical RPC status codes for SkirRPC, aligned 1:1 with the 17 canonical
 * gRPC status codes (`0` through `16`) for seamless cross-ecosystem mapping.
 */
export enum RpcCode {
  OK = 0,
  CANCELLED = 1,
  UNKNOWN = 2,
  INVALID_ARGUMENT = 3,
  DEADLINE_EXCEEDED = 4,
  NOT_FOUND = 5,
  ALREADY_EXISTS = 6,
  PERMISSION_DENIED = 7,
  RESOURCE_EXHAUSTED = 8,
  FAILED_PRECONDITION = 9,
  ABORTED = 10,
  OUT_OF_RANGE = 11,
  UNIMPLEMENTED = 12,
  INTERNAL = 13,
  UNAVAILABLE = 14,
  DATA_LOSS = 15,
  UNAUTHENTICATED = 16,
}

/** Returns the canonical uppercase name of an {@link RpcCode}. */
export function rpcCodeName(code: RpcCode): string {
  return RPC_CODE_NAMES[code] ?? `CODE_${code}`;
}

/** Parses a wire status value into a valid {@link RpcCode}. */
export function parseRpcCode(raw: string | number | undefined): RpcCode {
  if (raw === undefined || raw === "") {
    return RpcCode.UNKNOWN;
  }
  const parsed =
    typeof raw === "number"
      ? raw
      : /^[0-9]+$/.test(raw)
        ? Number(raw)
        : Number.NaN;
  if (
    Number.isInteger(parsed) &&
    parsed >= RpcCode.OK &&
    parsed <= RpcCode.UNAUTHENTICATED
  ) {
    return parsed as RpcCode;
  }
  return RpcCode.UNKNOWN;
}

/** Maps an HTTP status code (e.g. from a SkirRPC Lite `ServiceError` or proxy) to {@link RpcCode}. */
export function httpStatusToRpcCode(httpStatus: number): RpcCode {
  switch (httpStatus) {
    case 200:
      return RpcCode.OK;
    case 400:
    case 422:
      return RpcCode.INVALID_ARGUMENT;
    case 401:
      return RpcCode.UNAUTHENTICATED;
    case 403:
      return RpcCode.PERMISSION_DENIED;
    case 404:
      return RpcCode.NOT_FOUND;
    case 409:
      return RpcCode.ALREADY_EXISTS;
    case 412:
      return RpcCode.FAILED_PRECONDITION;
    case 416:
      return RpcCode.OUT_OF_RANGE;
    case 429:
      return RpcCode.RESOURCE_EXHAUSTED;
    case 499:
      return RpcCode.CANCELLED;
    case 501:
      return RpcCode.UNIMPLEMENTED;
    case 502:
    case 503:
      return RpcCode.UNAVAILABLE;
    case 504:
    case 408:
      return RpcCode.DEADLINE_EXCEEDED;
    default:
      return httpStatus >= 400 && httpStatus < 500
        ? RpcCode.FAILED_PRECONDITION
        : RpcCode.INTERNAL;
  }
}

/** Maps an {@link RpcCode} to its closest HTTP status code (used for SkirRPC Lite fallback). */
export function rpcCodeToHttpStatus(code: RpcCode): number {
  switch (code) {
    case RpcCode.OK:
      return 200;
    case RpcCode.CANCELLED:
      return 499;
    case RpcCode.UNKNOWN:
      return 500;
    case RpcCode.INVALID_ARGUMENT:
      return 400;
    case RpcCode.DEADLINE_EXCEEDED:
      return 504;
    case RpcCode.NOT_FOUND:
      return 404;
    case RpcCode.ALREADY_EXISTS:
      return 409;
    case RpcCode.PERMISSION_DENIED:
      return 403;
    case RpcCode.RESOURCE_EXHAUSTED:
      return 429;
    case RpcCode.FAILED_PRECONDITION:
      return 400;
    case RpcCode.ABORTED:
      return 409;
    case RpcCode.OUT_OF_RANGE:
      return 400;
    case RpcCode.UNIMPLEMENTED:
      return 501;
    case RpcCode.INTERNAL:
      return 500;
    case RpcCode.UNAVAILABLE:
      return 503;
    case RpcCode.DATA_LOSS:
      return 500;
    case RpcCode.UNAUTHENTICATED:
      return 401;
  }
}

/**
 * Serialized error detail attached to an {@link RpcError} (SkirRPC's typed
 * equivalent of `google.rpc.Status.details` / `google.protobuf.Any`).
 */
export interface PackedErrorDetail {
  /** Stable Skir type identifier, e.g. `"record:errors.skir:QuotaFailure"` or `"primitive:string"`. */
  readonly typeId: string;
  /** Skir binary representation of the detail value. */
  readonly payload: Uint8Array;
}

/** Computes a deterministic type identifier for any Skir {@link Serializer}. */
export function getSerializerTypeId<T>(serializer: Serializer<T>): string {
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

/** Packs a typed Skir value into a {@link PackedErrorDetail} (serialized as dense JSON UTF-8; decoded via `fromBytes`). */
export function packErrorDetail<T>(
  serializer: Serializer<T>,
  value: T,
): PackedErrorDetail {
  return {
    typeId: getSerializerTypeId(serializer),
    payload: encodeUtf8(serializer.toJsonCode(value)),
  };
}

/**
 * Encodes a list of {@link PackedErrorDetail} entries into a compact binary
 * wire buffer.
 *
 * Wire layout:
 * `[count: u16 BE] ( [typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload] )*`
 */
export function encodeErrorDetailsWire(
  details: readonly PackedErrorDetail[],
): Uint8Array {
  const encodedIds = details.map((d) => encodeUtf8(d.typeId));
  let totalBytes = 2;
  for (let i = 0; i < details.length; i++) {
    totalBytes +=
      2 + encodedIds[i]!.byteLength + 4 + details[i]!.payload.byteLength;
  }
  const out = new Uint8Array(totalBytes);
  const view = new DataView(out.buffer, out.byteOffset, out.byteLength);
  let offset = 0;
  view.setUint16(offset, details.length, false);
  offset += 2;
  for (let i = 0; i < details.length; i++) {
    const idBytes = encodedIds[i]!;
    const payload = details[i]!.payload;
    view.setUint16(offset, idBytes.byteLength, false);
    offset += 2;
    out.set(idBytes, offset);
    offset += idBytes.byteLength;
    view.setUint32(offset, payload.byteLength, false);
    offset += 4;
    out.set(payload, offset);
    offset += payload.byteLength;
  }
  return out;
}

/** Decodes a binary error-details buffer back into {@link PackedErrorDetail}s. */
export function decodeErrorDetailsWire(
  buf: Uint8Array,
): readonly PackedErrorDetail[] {
  if (buf.byteLength < 2) {
    return [];
  }
  const view = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  const count = view.getUint16(0, false);
  let offset = 2;
  const result: PackedErrorDetail[] = [];
  for (let i = 0; i < count; i++) {
    if (offset + 2 > buf.byteLength) {
      break;
    }
    const idLen = view.getUint16(offset, false);
    offset += 2;
    if (offset + idLen + 4 > buf.byteLength) {
      break;
    }
    const typeId = decodeUtf8(buf.subarray(offset, offset + idLen));
    offset += idLen;
    const payloadLen = view.getUint32(offset, false);
    offset += 4;
    if (offset + payloadLen > buf.byteLength) {
      break;
    }
    const payload = buf.slice(offset, offset + payloadLen);
    offset += payloadLen;
    result.push({ typeId, payload });
  }
  return result;
}

export function encodeErrorDetailsBase64(
  details: readonly PackedErrorDetail[],
): string {
  return bytesToBase64(encodeErrorDetailsWire(details));
}

export function decodeErrorDetailsBase64(
  b64: string,
): readonly PackedErrorDetail[] {
  return decodeErrorDetailsWire(base64ToBytes(b64));
}

/**
 * Structured error thrown by SkirRPC method handlers on the server and
 * surfaced to callers on the client.
 */
export class RpcError extends Error {
  readonly code: RpcCode;
  readonly metadata: Metadata;

  constructor(
    code: RpcCode,
    message?: string,
    options?: {
      readonly metadata?: MetadataInit;
      readonly cause?: unknown;
    },
  ) {
    const resolvedCode = code === RpcCode.OK ? RpcCode.UNKNOWN : code;
    const defaultMsg = rpcCodeName(resolvedCode);
    super(
      message ?? defaultMsg,
      options?.cause ? { cause: options.cause } : undefined,
    );
    this.name = "RpcError";
    this.code = resolvedCode;
    this.metadata = Metadata.from(options?.metadata);
    ERROR_DETAILS_MAP.set(this, []);
  }

  /** Canonical name of {@link code}, e.g. `"NOT_FOUND"`. */
  get codeName(): string {
    return rpcCodeName(this.code);
  }

  /** Attaches a typed Skir detail payload to this error and returns `this`. */
  withDetail<T>(serializer: Serializer<T>, value: T): this {
    let list = ERROR_DETAILS_MAP.get(this);
    if (!list) {
      list = [];
      ERROR_DETAILS_MAP.set(this, list);
    }
    list.push(packErrorDetail(serializer, value));
    return this;
  }

  /** Decodes the first attached detail matching `serializer`, or `undefined`. */
  getDetail<T>(
    serializer: Serializer<T>,
    keep?: "keep-unrecognized-values",
  ): T | undefined {
    const targetId = getSerializerTypeId(serializer);
    const list = ERROR_DETAILS_MAP.get(this) ?? [];
    for (const entry of list) {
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
    const list = ERROR_DETAILS_MAP.get(this) ?? [];
    const out: T[] = [];
    for (const entry of list) {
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

export function attachPackedErrorDetails(
  err: RpcError,
  details: readonly PackedErrorDetail[] | undefined,
): RpcError {
  if (details && details.length > 0) {
    ERROR_DETAILS_MAP.set(err, [...details]);
  }
  return err;
}

export function getPackedErrorDetails(
  err: RpcError,
): readonly PackedErrorDetail[] {
  return ERROR_DETAILS_MAP.get(err) ?? [];
}

/** Converts a SkirRPC Lite {@link ServiceError} into a SkirRPC {@link RpcError}. */
export function serviceErrorToRpcError(err: ServiceError): RpcError {
  return new RpcError(httpStatusToRpcCode(err.statusCode), err.message, {
    cause: err,
  });
}

/** Percent-encodes non-ASCII / control characters for HTTP/2 `skir-message` header/trailer safety. */
export function encodeStatusMessage(message: string): string {
  return message.replace(/[^\x20-\x24\x26-\x7e]|%/gu, (ch) =>
    Array.from(encodeUtf8(ch)).reduce(
      (acc, byte) =>
        acc + "%" + byte.toString(16).toUpperCase().padStart(2, "0"),
      "",
    ),
  );
}

/** Decodes a percent-encoded `skir-message` header/trailer back into UTF-8. */
export function decodeStatusMessage(encoded: string | undefined): string {
  if (!encoded) {
    return "";
  }
  try {
    return decodeURIComponent(encoded);
  } catch {
    return encoded;
  }
}

const RPC_CODE_NAMES: Readonly<Record<RpcCode, string>> = {
  [RpcCode.OK]: "OK",
  [RpcCode.CANCELLED]: "CANCELLED",
  [RpcCode.UNKNOWN]: "UNKNOWN",
  [RpcCode.INVALID_ARGUMENT]: "INVALID_ARGUMENT",
  [RpcCode.DEADLINE_EXCEEDED]: "DEADLINE_EXCEEDED",
  [RpcCode.NOT_FOUND]: "NOT_FOUND",
  [RpcCode.ALREADY_EXISTS]: "ALREADY_EXISTS",
  [RpcCode.PERMISSION_DENIED]: "PERMISSION_DENIED",
  [RpcCode.RESOURCE_EXHAUSTED]: "RESOURCE_EXHAUSTED",
  [RpcCode.FAILED_PRECONDITION]: "FAILED_PRECONDITION",
  [RpcCode.ABORTED]: "ABORTED",
  [RpcCode.OUT_OF_RANGE]: "OUT_OF_RANGE",
  [RpcCode.UNIMPLEMENTED]: "UNIMPLEMENTED",
  [RpcCode.INTERNAL]: "INTERNAL",
  [RpcCode.UNAVAILABLE]: "UNAVAILABLE",
  [RpcCode.DATA_LOSS]: "DATA_LOSS",
  [RpcCode.UNAUTHENTICATED]: "UNAUTHENTICATED",
};

const ERROR_DETAILS_MAP = new WeakMap<RpcError, PackedErrorDetail[]>();
