<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Discriminated frame decoded by {@see FrameDecoder}.
 *
 * @internal
 */
final readonly class DecodedFrame
{
    public function __construct(
        public bool $isEndStream,
        public string $payload = '',
        public ?EndStreamEnvelope $envelope = null,
    ) {}

    public static function message(string $payload): self
    {
        return new self(isEndStream: false, payload: $payload);
    }

    public static function endStream(EndStreamEnvelope $envelope): self
    {
        return new self(isEndStream: true, envelope: $envelope);
    }
}
