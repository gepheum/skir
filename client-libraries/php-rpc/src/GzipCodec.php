<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

/**
 * Built-in RFC 1952 `'gzip'` codec with incremental `inflate_add` zip-bomb protection.
 */
final readonly class GzipCodec implements CompressionCodec
{
    private const int INFLATE_SLICE_BYTES = 512;

    public function name(): string
    {
        return 'gzip';
    }

    public function compress(string $data): string
    {
        $encoded = \gzencode($data, 6);
        if ($encoded === false) {
            throw new RpcError(RpcErrorCode::Internal, "Failed to compress 'gzip' payload");
        }
        return $encoded;
    }

    public function decompress(string $data, int $maxOutputBytes): string
    {
        return self::incrementalInflate($data, \ZLIB_ENCODING_GZIP, 'gzip', $maxOutputBytes);
    }

    /**
     * @internal
     */
    public static function incrementalInflate(
        string $data,
        int $encoding,
        string $codecName,
        int $maxOutputBytes,
    ): string {
        $ctx = @\inflate_init($encoding);
        if ($ctx === false) {
            throw new RpcError(RpcErrorCode::Internal, "Failed to initialize '{$codecName}' decompressor");
        }

        $inLen = \strlen($data);
        if ($inLen === 0) {
            throw new RpcError(RpcErrorCode::Internal, "Failed to decompress empty '{$codecName}' payload");
        }

        $chunks = [];
        $totalOut = 0;
        for ($offset = 0; $offset < $inLen; $offset += self::INFLATE_SLICE_BYTES) {
            $slice = \substr($data, $offset, self::INFLATE_SLICE_BYTES);
            $isLast = ($offset + self::INFLATE_SLICE_BYTES) >= $inLen;
            $out = @\inflate_add($ctx, $slice, $isLast ? \ZLIB_FINISH : \ZLIB_NO_FLUSH);
            if ($out === false) {
                throw new RpcError(RpcErrorCode::Internal, "Failed to decompress '{$codecName}' message");
            }
            $outLen = \strlen($out);
            if ($outLen > 0) {
                $totalOut += $outLen;
                if ($totalOut > $maxOutputBytes) {
                    throw new RpcError(
                        RpcErrorCode::ResourceExhausted,
                        "Decompressed '{$codecName}' message exceeds maximum size ({$maxOutputBytes} bytes)",
                    );
                }
                $chunks[] = $out;
            }
        }

        if (\inflate_get_status($ctx) !== \ZLIB_STREAM_END) {
            throw new RpcError(RpcErrorCode::Internal, "Truncated '{$codecName}' compressed stream");
        }

        return \implode('', $chunks);
    }
}
