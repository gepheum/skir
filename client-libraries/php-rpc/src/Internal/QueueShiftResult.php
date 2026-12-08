<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Typed shift result for {@see FiberQueue}.
 *
 * @internal
 * @template TShift
 */
final readonly class QueueShiftResult
{
    /**
     * @param TShift|null $value
     */
    public function __construct(
        public bool $hasValue,
        public mixed $value = null,
    ) {}
}
