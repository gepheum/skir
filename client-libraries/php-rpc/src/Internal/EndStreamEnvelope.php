<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\Headers;
use SkirClient\PackedErrorDetail;
use SkirClient\RpcErrorCode;

/**
 * Terminal End-Of-Stream status & trailing headers decoded from a `0x02` frame.
 *
 * When `$errorCode === null`, the RPC completed with `OK` (`code = 0`).
 *
 * @internal
 */
final readonly class EndStreamEnvelope
{
    /**
     * @param ?RpcErrorCode $errorCode `null` for `OK` (`0`), or the canonical non-OK error code (`1..16`).
     * @param list<PackedErrorDetail> $details
     */
    public function __construct(
        public ?RpcErrorCode $errorCode,
        public ?string $message = null,
        public array $details = [],
        public Headers $trailers = new Headers(),
    ) {}

    public function isOk(): bool
    {
        return $this->errorCode === null;
    }
}
