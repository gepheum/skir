import type { Timestamp } from "skir-client";

/** Converts a deadline (`Date`, Skir `Timestamp`, or epoch ms) into Unix epoch milliseconds. */
export function deadlineToEpochMillis(
  input: Date | Timestamp | number,
): number {
  if (typeof input === "number") {
    return input;
  }
  if (input instanceof Date) {
    return input.getTime();
  }
  return input.unixMillis;
}

/**
 * Formats a timeout duration in milliseconds into the compact wire format used
 * by `skir-timeout` (identical to gRPC's `grpc-timeout` grammar: up to 8 ASCII
 * digits followed by `n`, `u`, `m`, `S`, `M`, or `H`).
 */
export function formatTimeoutHeader(timeoutMs: number): string {
  const clampedMs = Math.max(1, Math.ceil(timeoutMs));
  if (clampedMs < 100_000_000) {
    return `${clampedMs}m`;
  }
  const seconds = Math.ceil(clampedMs / 1_000);
  if (seconds < 100_000_000) {
    return `${seconds}S`;
  }
  const minutes = Math.ceil(seconds / 60);
  if (minutes < 100_000_000) {
    return `${minutes}M`;
  }
  const hours = Math.min(99_999_999, Math.ceil(minutes / 60));
  return `${hours}H`;
}

/**
 * Parses a `skir-timeout` (or `grpc-timeout`) wire header value into
 * milliseconds, or returns `undefined` if absent/invalid.
 */
export function parseTimeoutHeader(
  raw: string | undefined,
): number | undefined {
  if (!raw) {
    return undefined;
  }
  const match = raw.trim().match(/^([0-9]{1,8})([HMSeumn])$/);
  if (!match) {
    return undefined;
  }
  const value = Number(match[1]!);
  const unit = match[2]!;
  switch (unit) {
    case "H":
      return value * 3_600_000;
    case "M":
      return value * 60_000;
    case "S":
      return value * 1_000;
    case "m":
      return value;
    case "u":
      return Math.max(1, Math.ceil(value / 1_000));
    case "n":
      return Math.max(1, Math.ceil(value / 1_000_000));
    default:
      return undefined;
  }
}

/** Resolves the effective epoch-ms deadline from call options & parent context. */
export function resolveEffectiveDeadlineMs(options: {
  readonly timeoutMs?: number;
  readonly deadline?: Date | Timestamp | number;
  readonly parentDeadlineEpochMs?: number;
}): number | undefined {
  let result = options.parentDeadlineEpochMs;
  if (options.deadline !== undefined) {
    const d = deadlineToEpochMillis(options.deadline);
    result = result === undefined ? d : Math.min(result, d);
  }
  if (options.timeoutMs !== undefined) {
    const d = Date.now() + options.timeoutMs;
    result = result === undefined ? d : Math.min(result, d);
  }
  return result;
}
