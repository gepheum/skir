import { promisify } from "node:util";
import {
  brotliCompress,
  brotliDecompress,
  deflate,
  gunzip,
  gzip,
  inflate,
  constants as zlibConstants,
} from "node:zlib";
import { RpcCode, RpcError } from "./status.js";
import {
  IDENTITY_CODEC,
  WebCompressionRegistry,
  type CompressionCodec,
} from "./web-compression.js";

export { IDENTITY_CODEC };
export type { CompressionCodec };

export const GZIP_CODEC: CompressionCodec = {
  name: "gzip",
  async compress(data: Uint8Array): Promise<Uint8Array> {
    const out = await gzipAsync(data);
    return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
  },
  async decompress(
    data: Uint8Array,
    maxOutputBytes: number,
  ): Promise<Uint8Array> {
    try {
      const out = await gunzipAsync(data, { maxOutputLength: maxOutputBytes });
      return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
    } catch (err) {
      return wrapDecompressError(err, "gzip", maxOutputBytes);
    }
  },
};

export const DEFLATE_CODEC: CompressionCodec = {
  name: "deflate",
  async compress(data: Uint8Array): Promise<Uint8Array> {
    const out = await deflateAsync(data);
    return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
  },
  async decompress(
    data: Uint8Array,
    maxOutputBytes: number,
  ): Promise<Uint8Array> {
    try {
      const out = await inflateAsync(data, { maxOutputLength: maxOutputBytes });
      return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
    } catch (err) {
      return wrapDecompressError(err, "deflate", maxOutputBytes);
    }
  },
};

export const BROTLI_CODEC: CompressionCodec = {
  name: "br",
  async compress(data: Uint8Array): Promise<Uint8Array> {
    const out = await brotliCompressAsync(data, {
      params: {
        [zlibConstants.BROTLI_PARAM_QUALITY]: 4,
      },
    });
    return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
  },
  async decompress(
    data: Uint8Array,
    maxOutputBytes: number,
  ): Promise<Uint8Array> {
    try {
      const out = await brotliDecompressAsync(data, {
        maxOutputLength: maxOutputBytes,
      });
      return new Uint8Array(out.buffer, out.byteOffset, out.byteLength);
    } catch (err) {
      return wrapDecompressError(err, "br", maxOutputBytes);
    }
  },
};

/** Registry of named {@link CompressionCodec}s used by Node clients and servers. */
export class CompressionRegistry extends WebCompressionRegistry {
  constructor(customCodecs?: readonly CompressionCodec[]) {
    super();
    this.register(IDENTITY_CODEC);
    this.register(GZIP_CODEC);
    this.register(DEFLATE_CODEC);
    this.register(BROTLI_CODEC);
    if (customCodecs) {
      for (const codec of customCodecs) {
        this.register(codec);
      }
    }
  }
}

const gzipAsync = promisify(gzip);
const gunzipAsync = promisify(gunzip);
const deflateAsync = promisify(deflate);
const inflateAsync = promisify(inflate);
const brotliCompressAsync = promisify(brotliCompress);
const brotliDecompressAsync = promisify(brotliDecompress);

function wrapDecompressError(
  err: unknown,
  encoding: string,
  maxBytes: number,
): never {
  const code = (err as { code?: string })?.code;
  if (code === "ERR_BUFFER_TOO_LARGE") {
    throw new RpcError(
      RpcCode.RESOURCE_EXHAUSTED,
      `Decompressed '${encoding}' message exceeds maximum size (${maxBytes} bytes)`,
      { cause: err },
    );
  }
  throw new RpcError(
    RpcCode.INTERNAL,
    `Failed to decompress '${encoding}' message: ${err}`,
    { cause: err },
  );
}
