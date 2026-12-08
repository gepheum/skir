<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

/**
 * No-op `'identity'` pass-through codec.
 */
final readonly class IdentityCodec implements CompressionCodec
{
    public function name(): string
    {
        return 'identity';
    }

    public function compress(string $data): string
    {
        return $data;
    }

    public function decompress(string $data, int $maxOutputBytes): string
    {
        if (\strlen($data) > $maxOutputBytes) {
            throw new RpcError(
                RpcErrorCode::ResourceExhausted,
                "Decompressed 'identity' message exceeds maximum size ({$maxOutputBytes} bytes)",
            );
        }
        return $data;
    }
}
