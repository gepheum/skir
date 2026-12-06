export function encodeUtf8(str: string): Uint8Array {
  return UTF8_ENCODER.encode(str);
}

export function decodeUtf8(bytes: Uint8Array): string {
  return UTF8_DECODER.decode(bytes);
}

export function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.byteLength; i++) {
    binary += String.fromCharCode(bytes[i]!);
  }
  return btoa(binary);
}

/**
 * Decodes standard, unpadded, or URL-safe Base64 into a `Uint8Array`
 * (per gRPC HTTP/2 binary metadata rules).
 */
export function base64ToBytes(b64: string): Uint8Array {
  const normalized = b64
    .replace(/[\r\n\s]/g, "")
    .replace(/-/g, "+")
    .replace(/_/g, "/");
  let binary: string;
  try {
    binary = atob(normalized);
  } catch (err) {
    throw new Error(
      `Invalid base64 binary payload: ${err instanceof Error ? err.message : String(err)}`,
      { cause: err },
    );
  }
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

const UTF8_ENCODER = new TextEncoder();
const UTF8_DECODER = new TextDecoder();
