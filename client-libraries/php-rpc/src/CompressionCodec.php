<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\RpcError;

/**
 * Pluggable payload compression codec for SkirRPC `application/skir` frames.
 */
interface CompressionCodec
{
    /**
     * Wire encoding identifier advertised in `skir-encoding` / `skir-accept-encoding`
     * (e.g. `'gzip'`, `'deflate'`, `'identity'`, `'zstd'`).
     */
    public function name(): string;

    /**
     * Compresses raw uncompressed payload bytes.
     */
    public function compress(string $data): string;

    /**
     * Decompresses `$data` while bounding output allocation to `$maxOutputBytes`
     * (must throw `RpcError(RpcErrorCode::ResourceExhausted, ...)` if output exceeds `$maxOutputBytes`).
     *
     * @throws RpcError
     */
    public function decompress(string $data, int $maxOutputBytes): string;
}
