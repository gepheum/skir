import { decodeNumber, InputStream } from "./binary-io.js";

/**
 * Rejects JSON whose container nesting exceeds `maxNestingDepth`, without
 * recursive parsing. Scalars have depth 0; arrays and objects add one level,
 * even when empty. This is a depth check, not a full JSON validator.
 */
export function expectJsonDepthWithinLimit(
  jsonCode: string,
  maxNestingDepth: number,
): void {
  if (maxNestingDepth < 0) {
    throw new Error("maxNestingDepth must be non-negative");
  }
  let depth = 0;
  let inString = false;
  let escaped = false;
  for (let i = 0; i < jsonCode.length; ++i) {
    const ch = jsonCode.charCodeAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch === 0x5c /* '\\' */) {
        escaped = true;
      } else if (ch === 0x22 /* '"' */) {
        inString = false;
      }
    } else {
      if (ch === 0x22 /* '"' */) {
        inString = true;
      } else if (ch === 0x5b /* '[' */ || ch === 0x7b /* '{' */) {
        depth++;
        if (depth > maxNestingDepth) {
          throw new Error(
            `Maximum JSON nesting depth ${maxNestingDepth} exceeded`,
          );
        }
      } else if (ch === 0x5d /* ']' */ || ch === 0x7d /* '}' */) {
        depth--;
        if (depth < 0) {
          throw new Error("Unmatched JSON closing delimiter");
        }
      }
    }
  }
  if (inString || depth !== 0) {
    throw new Error("Unterminated JSON string or container");
  }
}

function decodeNonNegativeLength(
  input: InputStream,
  errorMessage: string,
): number {
  const raw = decodeNumber(input);
  if (typeof raw === "bigint") {
    if (raw < BigInt(0)) {
      throw new Error(errorMessage);
    }
    if (raw > BigInt(Number.MAX_SAFE_INTEGER)) {
      throw new RangeError("Truncated binary payload");
    }
    return Number(raw);
  }
  if (!Number.isFinite(raw) || raw < 0) {
    throw new Error(errorMessage);
  }
  return Math.trunc(raw);
}

/**
 * Checks Skir binary data starting at `offset` (positioned right after the
 * "skir" prefix when called from `fromBytes`). Leaves the caller's buffer
 * unchanged. Binary arrays and value-bearing enum wrappers add one nesting
 * level; scalar values have depth 0.
 */
export function expectBinaryDepthWithinLimit(
  buffer: ArrayBuffer,
  offset: number,
  maxNestingDepth: number,
): void {
  if (maxNestingDepth < 0) {
    throw new Error("maxNestingDepth must be non-negative");
  }
  const input = new InputStream(buffer);
  input.offset = offset;
  const remaining: number[] = [1];
  while (remaining.length > 0) {
    const top = remaining[remaining.length - 1]!;
    if (top === 0) {
      remaining.pop();
      continue;
    }
    remaining[remaining.length - 1] = top - 1;
    const wire = input.readUint8();
    let children = 0;
    switch (wire) {
      case 232:
      case 236:
        input.skip(2);
        break;
      case 233:
      case 237:
      case 240:
        input.skip(4);
        break;
      case 234:
      case 238:
      case 239:
      case 241:
        input.skip(8);
        break;
      case 235:
        input.skip(1);
        break;
      case 243:
      case 245: {
        const length = decodeNonNegativeLength(
          input,
          "Negative binary byte length",
        );
        input.skip(length);
        break;
      }
      case 247:
      case 251:
      case 252:
      case 253:
      case 254:
        children = 1;
        break;
      case 248:
        children = 2;
        break;
      case 249:
        children = 3;
        break;
      case 250:
        children = decodeNonNegativeLength(
          input,
          "Negative binary element count",
        );
        break;
      default:
        break;
    }
    if (wire >= 246 && wire <= 254) {
      if (remaining.length > maxNestingDepth) {
        throw new Error(
          `Maximum binary nesting depth ${maxNestingDepth} exceeded`,
        );
      }
    }
    if (children > 0) {
      remaining.push(children);
    }
  }
  if (input.offset !== buffer.byteLength) {
    throw new Error("Extra bytes after binary value");
  }
}
