<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

/**
 * Bounded-backpressure Fiber-aware iterable queue bridging event-driven stream
 * frames into idiomatic `foreach ($stream as $msg)` iteration.
 *
 * @internal
 * @template TItem
 * @implements \IteratorAggregate<int, TItem>
 */
final class FiberQueue implements \IteratorAggregate
{
    /** @var list<TItem> */
    private array $buffer = [];

    /** @var list<Deferred<QueueShiftResult<TItem>>> */
    private array $waiters = [];

    /** @var list<Deferred<null>> */
    private array $drainWaiters = [];

    private bool $ended = false;
    private ?\Throwable $failure = null;
    private bool $paused = false;
    private readonly int $highWaterMark;
    private readonly int $lowWaterMark;

    /**
     * @param ?\Closure(): void $onPause
     * @param ?\Closure(): void $onResume
     * @param ?\Closure(): void $onConsumerBreak Optional cleanup callback if consumer exits `foreach` early.
     */
    public function __construct(
        int $highWaterMark = 16,
        private readonly ?\Closure $onPause = null,
        private readonly ?\Closure $onResume = null,
        private ?\Closure $onConsumerBreak = null,
    ) {
        $this->highWaterMark = \max(2, $highWaterMark);
        $this->lowWaterMark = \max(1, \intdiv($this->highWaterMark, 2));
    }

    /**
     * @param ?\Closure(): void $cb
     */
    public function setOnConsumerBreak(?\Closure $cb): void
    {
        $this->onConsumerBreak = $cb;
    }

    public function isEnded(): bool
    {
        return $this->ended || $this->failure !== null;
    }

    public function isPaused(): bool
    {
        return $this->paused;
    }

    /**
     * Non-blocking push from an event-loop I/O reader.
     *
     * @param TItem $item
     */
    public function push(mixed $item): void
    {
        if ($this->ended || $this->failure !== null) {
            return;
        }
        $waiter = \array_shift($this->waiters);
        if ($waiter !== null) {
            /** @var QueueShiftResult<TItem> $res */
            $res = new QueueShiftResult(true, $item);
            $waiter->resolve($res);
            return;
        }
        $this->buffer[] = $item;
        if (!$this->paused && \count($this->buffer) >= $this->highWaterMark) {
            $this->paused = true;
            if ($this->onPause !== null) {
                ($this->onPause)();
            }
        }
    }

    /**
     * Push with Fiber backpressure when internal buffer reaches `highWaterMark`.
     *
     * @param TItem $item
     * @param ?\Closure(): ?\Throwable $cancelReasonFn
     */
    public function pushAwait(mixed $item, ?\Closure $cancelReasonFn = null): void
    {
        if ($cancelReasonFn !== null) {
            $err = $cancelReasonFn();
            if ($err !== null) {
                throw $err;
            }
        }
        if ($this->failure !== null) {
            throw $this->failure;
        }
        if ($this->ended) {
            throw new RpcError(RpcErrorCode::FailedPrecondition, 'Stream already closed');
        }
        $this->push($item);
        if (!$this->paused) {
            return;
        }
        /** @var Deferred<null> $drain */
        $drain = new Deferred();
        $this->drainWaiters[] = $drain;
        $drain->await();
        if ($cancelReasonFn !== null) {
            $err = $cancelReasonFn();
            if ($err !== null) {
                throw $err;
            }
        }
    }

    public function close(): void
    {
        if ($this->ended || $this->failure !== null) {
            return;
        }
        $this->ended = true;
        while ($this->waiters !== []) {
            $w = \array_shift($this->waiters);
            /** @var QueueShiftResult<TItem> $endRes */
            $endRes = new QueueShiftResult(false, null);
            $w->resolve($endRes);
        }
        while ($this->drainWaiters !== []) {
            $dw = \array_shift($this->drainWaiters);
            $dw->resolve(null);
        }
    }

    public function abort(\Throwable $err): void
    {
        if ($this->ended || $this->failure !== null) {
            return;
        }
        $this->failure = $err;
        while ($this->waiters !== []) {
            $w = \array_shift($this->waiters);
            $w->reject($err);
        }
        while ($this->drainWaiters !== []) {
            $dw = \array_shift($this->drainWaiters);
            $dw->reject($err);
        }
    }

    /**
     * Pulls the next item, returning `QueueShiftResult<TItem>` (`hasValue = false` on normal completion).
     *
     * @return QueueShiftResult<TItem>
     */
    public function shift(): QueueShiftResult
    {
        if ($this->buffer !== []) {
            $item = \array_shift($this->buffer);
            if ($this->paused && \count($this->buffer) <= $this->lowWaterMark) {
                $this->paused = false;
                if ($this->onResume !== null) {
                    ($this->onResume)();
                }
                while ($this->drainWaiters !== []) {
                    $dw = \array_shift($this->drainWaiters);
                    $dw->resolve(null);
                }
            }
            return new QueueShiftResult(true, $item);
        }
        if ($this->failure !== null) {
            throw $this->failure;
        }
        if ($this->ended) {
            /** @var QueueShiftResult<TItem> $eof */
            $eof = new QueueShiftResult(false, null);
            return $eof;
        }
        /** @var Deferred<QueueShiftResult<TItem>> $d */
        $d = new Deferred();
        $this->waiters[] = $d;
        return $d->await();
    }

    /**
     * @return \Generator<int, TItem>
     */
    public function getIterator(): \Generator
    {
        $completedNormally = false;
        try {
            while (true) {
                $res = $this->shift();
                if (!$res->hasValue) {
                    $completedNormally = true;
                    break;
                }
                /** @var TItem $typedItem */
                $typedItem = $res->value;
                yield $typedItem;
            }
        } finally {
            if (!$completedNormally && !$this->ended && $this->failure === null && $this->onConsumerBreak !== null) {
                $cb = $this->onConsumerBreak;
                $this->onConsumerBreak = null;
                $cb();
            }
        }
    }
}
