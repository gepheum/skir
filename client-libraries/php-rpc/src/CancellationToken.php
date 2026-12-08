<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * Cooperative cancellation token for cancelling in-flight client RPC calls.
 */
final class CancellationToken
{
    private bool $cancelled = false;
    private ?string $reason = null;

    /** @var list<\Closure(string): void> */
    private array $callbacks = [];

    public function isCancelled(): bool
    {
        return $this->cancelled;
    }

    public function reason(): ?string
    {
        return $this->reason;
    }

    public function cancel(string $reason = 'Call cancelled'): void
    {
        if ($this->cancelled) {
            return;
        }
        $this->cancelled = true;
        $this->reason = $reason;
        $cbs = $this->callbacks;
        $this->callbacks = [];
        foreach ($cbs as $cb) {
            $cb($reason);
        }
    }

    /**
     * @param \Closure(string): void $callback
     */
    public function onCancel(\Closure $callback): void
    {
        if ($this->cancelled) {
            $callback($this->reason ?? 'Call cancelled');
            return;
        }
        $this->callbacks[] = $callback;
    }
}
