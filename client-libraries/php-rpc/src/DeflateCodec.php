<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

/**
 * Built-in `'deflate'` (RFC 1950 zlib / RFC 1951 raw fallback) codec with incremental zip-bomb protection.
 */
final readonly class DeflateCodec implements CompressionCodec
{
    public function name(): string
    {
        return 'deflate';
    }

    public function compress(string $data): string
    {
        $encoded = \zlib_encode($data, \ZLIB_ENCODING_DEFLATE, 6);
        if ($encoded === false) {
            throw new RpcError(RpcErrorCode::Internal, "Failed to compress 'deflate' payload");
        }
        return $encoded;
    }

    public function decompress(string $data, int $maxOutputBytes): string
    {
        try {
            return GzipCodec::incrementalInflate($data, \ZLIB_ENCODING_DEFLATE, 'deflate', $maxOutputBytes);
        } catch (RpcError $e) {
            if ($e->errorCode === RpcErrorCode::ResourceExhausted) {
                throw $e;
            }
            return GzipCodec::incrementalInflate($data, \ZLIB_ENCODING_RAW, 'deflate', $maxOutputBytes);
        }
    }
}
