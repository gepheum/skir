<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Single-assignment future resolved or rejected asynchronously inside the {@see EventLoop}.
 *
 * @internal
 * @template TDeferred
 */
final class Deferred
{
    private bool $settled = false;
    /** @var TDeferred|null */
    private mixed $value = null;
    private ?\Throwable $error = null;
    /** @var list<\Closure(): void> */
    private array $callbacks = [];

    public function isSettled(): bool
    {
        return $this->settled;
    }

    /**
     * @param TDeferred $value
     */
    public function resolve(mixed $value = null): void
    {
        if ($this->settled) {
            return;
        }
        $this->settled = true;
        $this->value = $value;
        $cbs = $this->callbacks;
        $this->callbacks = [];
        foreach ($cbs as $cb) {
            EventLoop::current()->defer($cb);
        }
    }

    public function reject(\Throwable $error): void
    {
        if ($this->settled) {
            return;
        }
        $this->settled = true;
        $this->error = $error;
        $cbs = $this->callbacks;
        $this->callbacks = [];
        foreach ($cbs as $cb) {
            EventLoop::current()->defer($cb);
        }
    }

    /**
     * @param \Closure(): void $callback
     */
    public function onSettle(\Closure $callback): void
    {
        if ($this->settled) {
            EventLoop::current()->defer($callback);
            return;
        }
        $this->callbacks[] = $callback;
    }

    /**
     * Must only be called once `isSettled()` is `true`.
     *
     * @return TDeferred
     */
    public function unwrap(): mixed
    {
        if (!$this->settled) {
            throw new \LogicException('Deferred is not settled yet');
        }
        if ($this->error !== null) {
            throw $this->error;
        }
        /** @var TDeferred $val */
        $val = $this->value;
        return $val;
    }

    /**
     * Suspends the current Fiber (or pumps the event loop from top-level) until settled.
     *
     * @return TDeferred
     */
    public function await(): mixed
    {
        if ($this->settled) {
            return $this->unwrap();
        }

        $loop = EventLoop::current();
        $fiber = \Fiber::getCurrent();
        if ($fiber !== null) {
            $this->onSettle(static function () use ($fiber): void {
                if ($fiber->isSuspended()) {
                    $fiber->resume();
                }
            });
            \Fiber::suspend();
            return $this->unwrap();
        }

        while (true) {
            $loop->tick(0.02);
            if ($this->hasSettledFlag()) {
                return $this->unwrap();
            }
        }
    }

    private function hasSettledFlag(): bool
    {
        return $this->settled;
    }
}
