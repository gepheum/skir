<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\CompressionCodec;
use SkirRpc\IdentityCodec;

/**
 * Stateful streaming decoder for 5-byte length-prefixed SkirRPC frames.
 *
 * Handles arbitrary TCP/HTTP chunk splits, bounded decompression, `0x02` End-Of-Stream
 * envelopes, and detects truncated trailing bytes (`DATA_LOSS`) at EOF.
 *
 * @internal
 */
final class FrameDecoder
{
    private string $buffer = '';
    private bool $endStreamReceived = false;
    private readonly CompressionCodec $codec;

    public function __construct(
        private readonly int $maxReceiveMessageBytes = Framing::DEFAULT_MAX_MESSAGE_BYTES,
        ?CompressionCodec $codec = null,
    ) {
        $this->codec = $codec ?? new IdentityCodec();
    }

    public function hasReceivedEndStream(): bool
    {
        return $this->endStreamReceived;
    }

    /**
     * Pushes an incoming `DATA` chunk and returns all complete decoded frames.
     *
     * @return list<DecodedFrame>
     */
    public function push(string $chunk): array
    {
        if ($chunk === '') {
            return [];
        }
        $this->buffer .= $chunk;

        $frames = [];
        while (\strlen($this->buffer) >= 5) {
            if ($this->endStreamReceived) {
                throw new RpcError(
                    RpcErrorCode::Internal,
                    'Received trailing frame after SkirRPC end-of-stream frame',
                );
            }

            /** @var array{flags: int, len: int} $hdr */
            $hdr = \unpack('Cflags/Nlen', \substr($this->buffer, 0, 5));
            $flags = $hdr['flags'];
            $length = $hdr['len'];

            if (($flags & ~Framing::KNOWN_FRAME_FLAGS) !== 0) {
                throw new RpcError(
                    RpcErrorCode::Internal,
                    'Unsupported envelope frame flags: 0x' . \dechex($flags),
                );
            }
            if ($length > $this->maxReceiveMessageBytes) {
                throw new RpcError(
                    RpcErrorCode::ResourceExhausted,
                    "Inbound frame size ({$length} bytes) exceeds maximum ({$this->maxReceiveMessageBytes} bytes)",
                );
            }
            if (\strlen($this->buffer) < 5 + $length) {
                break;
            }

            $payloadSlice = \substr($this->buffer, 5, $length);
            $this->buffer = \substr($this->buffer, 5 + $length);

            if (($flags & Framing::FRAME_FLAG_COMPRESSED) !== 0) {
                if ($this->codec->name() === 'identity') {
                    throw new RpcError(
                        RpcErrorCode::Internal,
                        'Received compressed frame without a negotiated skir-encoding header',
                    );
                }
                $uncompressed = $this->codec->decompress($payloadSlice, $this->maxReceiveMessageBytes);
                if (\strlen($uncompressed) > $this->maxReceiveMessageBytes) {
                    throw new RpcError(
                        RpcErrorCode::ResourceExhausted,
                        "Decompressed '{$this->codec->name()}' message exceeds maximum size ({$this->maxReceiveMessageBytes} bytes)",
                    );
                }
            } else {
                $uncompressed = $payloadSlice;
            }

            if (($flags & Framing::FRAME_FLAG_END_STREAM) !== 0) {
                $this->endStreamReceived = true;
                $frames[] = DecodedFrame::endStream(Framing::decodeEndStreamPayload($uncompressed));
            } else {
                $frames[] = DecodedFrame::message($uncompressed);
            }
        }

        return $frames;
    }

    /**
     * Must be called at stream EOF to ensure no truncated partial frame bytes remain.
     */
    public function finish(): void
    {
        $leftover = \strlen($this->buffer);
        if ($leftover > 0) {
            throw new RpcError(
                RpcErrorCode::DataLoss,
                "Truncated SkirRPC frame at end of stream ({$leftover} trailing bytes)",
            );
        }
    }
}
