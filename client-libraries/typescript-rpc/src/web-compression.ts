import { RpcCode, RpcError } from "./status.js";

/** Pluggable message compression codec (e.g. `gzip`, `br`, `deflate`, `zstd`). */
export interface CompressionCodec {
  readonly name: string;
  compress(data: Uint8Array): Promise<Uint8Array>;
  decompress(data: Uint8Array, maxOutputBytes: number): Promise<Uint8Array>;
}

export const IDENTITY_CODEC: CompressionCodec = {
  name: "identity",
  async compress(data: Uint8Array): Promise<Uint8Array> {
    return data;
  },
  async decompress(
    data: Uint8Array,
    maxOutputBytes: number,
  ): Promise<Uint8Array> {
    if (data.byteLength > maxOutputBytes) {
      throw new RpcError(
        RpcCode.RESOURCE_EXHAUSTED,
        `Message size (${data.byteLength} bytes) exceeds maximum (${maxOutputBytes} bytes)`,
      );
    }
    return data;
  },
};

/** Browser / Edge runtime `gzip` codec powered by Web `CompressionStream`. */
export const WEB_GZIP_CODEC: CompressionCodec = makeWebStreamCodec("gzip");

/** Browser / Edge runtime `deflate` codec powered by Web `CompressionStream`. */
export const WEB_DEFLATE_CODEC: CompressionCodec =
  makeWebStreamCodec("deflate");

/**
 * Runtime-agnostic compression codec registry using Web `CompressionStream`
 * (`gzip`, `deflate`) with zero Node.js dependencies.
 */
export class WebCompressionRegistry {
  protected readonly codecs = new Map<string, CompressionCodec>();

  constructor(customCodecs?: readonly CompressionCodec[]) {
    this.register(IDENTITY_CODEC);
    if (
      typeof CompressionStream !== "undefined" &&
      typeof DecompressionStream !== "undefined"
    ) {
      this.register(WEB_GZIP_CODEC);
      this.register(WEB_DEFLATE_CODEC);
    }
    if (customCodecs) {
      for (const codec of customCodecs) {
        this.register(codec);
      }
    }
  }

  register(codec: CompressionCodec): this {
    this.codecs.set(codec.name.trim().toLowerCase(), codec);
    return this;
  }

  get(name: string | undefined): CompressionCodec | undefined {
    if (!name || name === "identity") {
      return IDENTITY_CODEC;
    }
    return this.codecs.get(name.trim().toLowerCase());
  }

  /** Comma-separated list of non-identity encodings for `skir-accept-encoding`. */
  acceptEncodingHeaderValue(): string {
    const names: string[] = [];
    for (const name of this.codecs.keys()) {
      if (name !== "identity") {
        names.push(name);
      }
    }
    return names.join(",");
  }

  /** Negotiates the first mutually supported encoding requested by the peer. */
  negotiate(
    acceptEncodingHeader: string | undefined,
  ): CompressionCodec | undefined {
    if (!acceptEncodingHeader) {
      return undefined;
    }
    for (const part of acceptEncodingHeader.split(",")) {
      const candidate = part.split(";")[0]?.trim().toLowerCase();
      if (candidate && candidate !== "identity") {
        const codec = this.codecs.get(candidate);
        if (codec) {
          return codec;
        }
      }
    }
    return undefined;
  }
}

function makeWebStreamCodec(format: "gzip" | "deflate"): CompressionCodec {
  return {
    name: format,
    async compress(data: Uint8Array): Promise<Uint8Array> {
      if (typeof CompressionStream === "undefined") {
        throw new RpcError(
          RpcCode.UNIMPLEMENTED,
          `Web CompressionStream ('${format}') is not available in this runtime`,
        );
      }
      const cs = new CompressionStream(format);
      const writer = cs.writable.getWriter();
      const writePromise = writer
        .write(data as Uint8Array<ArrayBuffer>)
        .then(() => writer.close());

      const reader = cs.readable.getReader();
      const chunks: Uint8Array[] = [];
      let total = 0;
      for (;;) {
        const { done, value } = await reader.read();
        if (done) {
          break;
        }
        chunks.push(value);
        total += value.byteLength;
      }
      await writePromise;
      return concatChunks(chunks, total);
    },
    async decompress(
      data: Uint8Array,
      maxOutputBytes: number,
    ): Promise<Uint8Array> {
      if (typeof DecompressionStream === "undefined") {
        throw new RpcError(
          RpcCode.UNIMPLEMENTED,
          `Web DecompressionStream ('${format}') is not available in this runtime`,
        );
      }
      try {
        const ds = new DecompressionStream(format);
        const writer = ds.writable.getWriter();
        const writePromise = writer
          .write(data as Uint8Array<ArrayBuffer>)
          .then(() => writer.close())
          .catch(() => {});

        const reader = ds.readable.getReader();
        const chunks: Uint8Array[] = [];
        let total = 0;
        for (;;) {
          const { done, value } = await reader.read();
          if (done) {
            break;
          }
          total += value.byteLength;
          if (total > maxOutputBytes) {
            await reader.cancel().catch(() => {});
            throw new RpcError(
              RpcCode.RESOURCE_EXHAUSTED,
              `Decompressed '${format}' message exceeds maximum size (${maxOutputBytes} bytes)`,
            );
          }
          chunks.push(value);
        }
        await writePromise;
        return concatChunks(chunks, total);
      } catch (err) {
        if (err instanceof RpcError) {
          throw err;
        }
        throw new RpcError(
          RpcCode.INTERNAL,
          `Failed to decompress '${format}' message: ${err}`,
          { cause: err },
        );
      }
    },
  };
}

function concatChunks(
  chunks: readonly Uint8Array[],
  totalBytes: number,
): Uint8Array {
  if (chunks.length === 0) {
    return new Uint8Array(0);
  }
  if (chunks.length === 1) {
    return chunks[0]!;
  }
  const out = new Uint8Array(totalBytes);
  let offset = 0;
  for (const c of chunks) {
    out.set(c, offset);
    offset += c.byteLength;
  }
  return out;
}
