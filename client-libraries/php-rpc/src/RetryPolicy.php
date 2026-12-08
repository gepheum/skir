<?php

declare(strict_types=1);

namespace SkirRpc;

use SkirClient\RpcErrorCode;

/**
 * Unary retry policy with exponential backoff and optional jitter for {@see StreamingRpcClient}.
 */
final readonly class RetryPolicy
{
    /** @var list<RpcErrorCode> */
    public array $retryableStatusCodes;

    /**
     * @param int $maxAttempts Total attempts including the initial call (`>= 1`). Defaults to `3`.
     * @param float $initialBackoffSecs Initial retry delay in seconds. Defaults to `0.05` (50ms).
     * @param float $maxBackoffSecs Maximum retry delay cap in seconds. Defaults to `2.0`.
     * @param float $backoffMultiplier Exponential multiplier per retry. Defaults to `2.0`.
     * @param bool $jitter Whether to apply uniform jitter (`[0.5x, 1.0x]`) to retry backoff delays. Defaults to `true`.
     * @param list<RpcErrorCode|string> $retryableStatusCodes Error codes eligible for retry. Defaults to `[RpcErrorCode::Unavailable]`.
     */
    public function __construct(
        public int $maxAttempts = 3,
        public float $initialBackoffSecs = 0.05,
        public float $maxBackoffSecs = 2.0,
        public float $backoffMultiplier = 2.0,
        public bool $jitter = true,
        array $retryableStatusCodes = [RpcErrorCode::Unavailable],
    ) {
        $codes = [];
        foreach ($retryableStatusCodes as $c) {
            if ($c instanceof RpcErrorCode) {
                $codes[] = $c;
            } else {
                $parsed = RpcErrorCode::fromCode($c);
                if ($parsed !== null) {
                    $codes[] = $parsed;
                }
            }
        }
        $this->retryableStatusCodes = $codes;
    }

    public function isRetryable(RpcErrorCode $code): bool
    {
        return \in_array($code, $this->retryableStatusCodes, true);
    }
}
