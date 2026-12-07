import {
  RpcError,
  ServiceError,
  type RpcErrorCode,
  type Serializer,
} from "skir-client";
import {
  base64ToBytes,
  bytesToBase64,
  decodeUtf8,
  encodeUtf8,
} from "./base64.js";

export { RpcError };
export type { RpcErrorCode };

/** Internal wire status code (`"ok"` or an {@link RpcErrorCode}). */
export type RpcStatusCode = "ok" | RpcErrorCode;

/**
 * Serialized error detail attached to an {@link RpcError}.
 */
export interface PackedErrorDetail {
  /** Stable Skir type identifier, e.g. `"record:errors.skir:QuotaFailure"` or `"primitive:string"`. */
  readonly typeId: string;
  /** Encoded representation of the detail value. */
  readonly payload: Uint8Array;
}

const WIRE_NUMBER_TO_STATUS_CODE: readonly RpcStatusCode[] = [
  "ok",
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
];

const STATUS_CODE_TO_WIRE_NUMBER: Readonly<Record<RpcStatusCode, number>> = {
  ok: 0,
  cancelled: 1,
  unknown: 2,
  invalid_argument: 3,
  deadline_exceeded: 4,
  not_found: 5,
  already_exists: 6,
  permission_denied: 7,
  resource_exhausted: 8,
  failed_precondition: 9,
  aborted: 10,
  out_of_range: 11,
  unimplemented: 12,
  internal: 13,
  unavailable: 14,
  data_loss: 15,
  unauthenticated: 16,
};

/** Maps an {@link RpcStatusCode} to its compact canonical wire integer (`0`..`16`). */
export function rpcStatusCodeToWireNumber(code: RpcStatusCode): number {
  return STATUS_CODE_TO_WIRE_NUMBER[code] ?? 2;
}

/** Parses a wire status value (`0..16`, `"0".."16"`, or status name) into a valid {@link RpcStatusCode}. */
export function parseRpcStatusCode(
  raw: string | number | undefined,
): RpcStatusCode {
  if (raw === undefined || raw === "") {
    return "unknown";
  }
  if (typeof raw === "number") {
    if (
      Number.isInteger(raw) &&
      raw >= 0 &&
      raw < WIRE_NUMBER_TO_STATUS_CODE.length
    ) {
      return WIRE_NUMBER_TO_STATUS_CODE[raw]!;
    }
    return "unknown";
  }
  if (/^[0-9]+$/.test(raw)) {
    const parsed = Number(raw);
    if (parsed >= 0 && parsed < WIRE_NUMBER_TO_STATUS_CODE.length) {
      return WIRE_NUMBER_TO_STATUS_CODE[parsed]!;
    }
    return "unknown";
  }
  const normalized = raw.trim().toLowerCase() as RpcStatusCode;
  if (normalized in STATUS_CODE_TO_WIRE_NUMBER) {
    return normalized;
  }
  return "unknown";
}

/** Maps a non-200 HTTP status code (e.g. from a `ServiceError` or proxy) to {@link RpcErrorCode}. */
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

/** Maps an {@link RpcErrorCode} to its closest HTTP status code (used for HTTP/1.1 unary responses). */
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

export function attachPackedErrorDetails(
  err: RpcError,
  details: readonly PackedErrorDetail[] | undefined,
): RpcError {
  if (details && details.length > 0) {
    Object.defineProperty(err, ERROR_DETAILS_SYMBOL, {
      value: [...details],
      writable: true,
      enumerable: false,
      configurable: true,
    });
  }
  return err;
}

export function getPackedErrorDetails(
  err: RpcError,
): readonly PackedErrorDetail[] {
  return (
    (
      err as unknown as Record<symbol, readonly PackedErrorDetail[] | undefined>
    )[ERROR_DETAILS_SYMBOL] ?? []
  );
}

/** Converts a {@link ServiceError} (`skir-client`) into an {@link RpcError}. */
export function serviceErrorToRpcError(err: ServiceError): RpcError {
  return new RpcError(httpStatusToRpcErrorCode(err.statusCode), err.message, {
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

const ERROR_DETAILS_SYMBOL = Symbol.for("skir.rpc.errorDetails");
