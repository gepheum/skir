<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Cooperative non-blocking `\Fiber` + `stream_select()` event loop for pure-PHP
 * HTTP/2 multiplexing, full-duplex bidirectional streaming, timers, and TLS handshakes.
 *
 * @internal
 */
final class EventLoop
{
    private static ?self $instance = null;

    private int $nextId = 1;

    /** @var \SplQueue<\Closure(): void> */
    private \SplQueue $microtasks;

    /**
     * @var array<int, array{stream: resource, streamId: int, callback: \Closure(): void}>
     */
    private array $readWatchers = [];

    /**
     * @var array<int, array{stream: resource, streamId: int, callback: \Closure(): void}>
     */
    private array $writeWatchers = [];

    /**
     * @var array<int, array{dueAt: float, callback: \Closure(): void}>
     */
    private array $timers = [];

    private function __construct()
    {
        /** @var \SplQueue<\Closure(): void> $q */
        $q = new \SplQueue();
        $this->microtasks = $q;
    }

    public static function current(): self
    {
        return self::$instance ??= new self();
    }

    /**
     * Enqueues a callback to execute on the next microtask turn.
     *
     * @param \Closure(): void $callback
     */
    public function defer(\Closure $callback): void
    {
        $this->microtasks->enqueue($callback);
    }

    /**
     * Spawns and immediately starts a new `\Fiber` managed by this event loop.
     *
     * @param \Closure(): mixed $fn
     * @return \Fiber<mixed, mixed, mixed, mixed>
     */
    public function spawn(\Closure $fn): \Fiber
    {
        $fiber = new \Fiber($fn);
        $fiber->start();
        return $fiber;
    }

    /**
     * Registers a persistent or one-shot readability watcher on a non-blocking stream.
     *
     * @param resource $stream
     * @param \Closure(): void $callback
     */
    public function onReadable(mixed $stream, \Closure $callback): int
    {
        $id = $this->nextId++;
        $this->readWatchers[$id] = [
            'stream' => $stream,
            'streamId' => \get_resource_id($stream),
            'callback' => $callback,
        ];
        return $id;
    }

    /**
     * Registers a writability watcher on a non-blocking stream.
     *
     * @param resource $stream
     * @param \Closure(): void $callback
     */
    public function onWritable(mixed $stream, \Closure $callback): int
    {
        $id = $this->nextId++;
        $this->writeWatchers[$id] = [
            'stream' => $stream,
            'streamId' => \get_resource_id($stream),
            'callback' => $callback,
        ];
        return $id;
    }

    public function removeWatcher(int $watcherId): void
    {
        unset($this->readWatchers[$watcherId], $this->writeWatchers[$watcherId]);
    }

    /**
     * @param resource $stream
     */
    public function removeAllForStream(mixed $stream): void
    {
        if (!\is_resource($stream)) {
            return;
        }
        $sid = \get_resource_id($stream);
        foreach ($this->readWatchers as $id => $entry) {
            if ($entry['streamId'] === $sid) {
                unset($this->readWatchers[$id]);
            }
        }
        foreach ($this->writeWatchers as $id => $entry) {
            if ($entry['streamId'] === $sid) {
                unset($this->writeWatchers[$id]);
            }
        }
    }

    /**
     * Schedules a one-shot timer firing after `$delaySecs` seconds.
     *
     * @param \Closure(): void $callback
     */
    public function addTimer(float $delaySecs, \Closure $callback): int
    {
        $id = $this->nextId++;
        $this->timers[$id] = [
            'dueAt' => \microtime(true) + \max(0.0, $delaySecs),
            'callback' => $callback,
        ];
        return $id;
    }

    public function cancelTimer(int $timerId): void
    {
        unset($this->timers[$timerId]);
    }

    /**
     * Non-blockingly sleeps the current Fiber (or pumps the event loop) for `$delaySecs`.
     */
    public function sleep(float $delaySecs): void
    {
        if ($delaySecs <= 0.0) {
            /** @var Deferred<null> $d */
            $d = new Deferred();
            $this->defer(static fn() => $d->resolve(null));
            $this->await($d);
            return;
        }
        /** @var Deferred<null> $d */
        $d = new Deferred();
        $this->addTimer($delaySecs, static fn() => $d->resolve(null));
        $this->await($d);
    }

    /**
     * Suspends the current Fiber until `$stream` becomes readable (or `$timeoutSecs` elapses).
     *
     * @param resource $stream
     */
    public function waitForReadable(mixed $stream, ?float $timeoutSecs = null): bool
    {
        /** @var Deferred<bool> $d */
        $d = new Deferred();
        /** @var ?int $timerId */
        $timerId = null;
        /** @var ?int $watcherId */
        $watcherId = null;
        $watcherId = $this->onReadable($stream, function () use ($d, &$watcherId, &$timerId): void {
            if ($watcherId !== null) {
                $this->removeWatcher($watcherId);
            }
            if ($timerId !== null) {
                $this->cancelTimer($timerId);
            }
            $d->resolve(true);
        });
        if ($timeoutSecs !== null) {
            $timerId = $this->addTimer($timeoutSecs, function () use ($d, $watcherId): void {
                $this->removeWatcher($watcherId);
                $d->resolve(false);
            });
        }
        return $this->await($d);
    }

    /**
     * Suspends the current Fiber until `$stream` becomes writable (or `$timeoutSecs` elapses).
     *
     * @param resource $stream
     */
    public function waitForWritable(mixed $stream, ?float $timeoutSecs = null): bool
    {
        /** @var Deferred<bool> $d */
        $d = new Deferred();
        /** @var ?int $timerId */
        $timerId = null;
        /** @var ?int $watcherId */
        $watcherId = null;
        $watcherId = $this->onWritable($stream, function () use ($d, &$watcherId, &$timerId): void {
            if ($watcherId !== null) {
                $this->removeWatcher($watcherId);
            }
            if ($timerId !== null) {
                $this->cancelTimer($timerId);
            }
            $d->resolve(true);
        });
        if ($timeoutSecs !== null) {
            $timerId = $this->addTimer($timeoutSecs, function () use ($d, $watcherId): void {
                $this->removeWatcher($watcherId);
                $d->resolve(false);
            });
        }
        return $this->await($d);
    }

    /**
     * Awaits `$deferred`: suspends the active `\Fiber` if running inside one,
     * or pumps `tick()` until `$deferred` settles when called from top-level PHP.
     *
     * @template TAwait
     * @param Deferred<TAwait> $deferred
     * @return TAwait
     */
    public function await(Deferred $deferred): mixed
    {
        return $deferred->await();
    }

    /**
     * Runs one iteration of microtasks, due timers, and non-blocking `stream_select()`.
     */
    public function tick(float $maxWaitSecs = 0.01): void
    {
        $this->drainMicrotasks();
        $this->fireDueTimers();
        $this->drainMicrotasks();

        // Purge any closed stream resources before calling stream_select
        $reads = [];
        foreach ($this->readWatchers as $id => $entry) {
            if (!\is_resource($entry['stream'])) {
                unset($this->readWatchers[$id]);
            } else {
                $reads[$entry['streamId']] = $entry['stream'];
            }
        }

        $writes = [];
        foreach ($this->writeWatchers as $id => $entry) {
            if (!\is_resource($entry['stream'])) {
                unset($this->writeWatchers[$id]);
            } else {
                $writes[$entry['streamId']] = $entry['stream'];
            }
        }

        $waitSecs = $this->computeSelectTimeout($maxWaitSecs);

        if ($reads === [] && $writes === []) {
            if ($waitSecs > 0.0 && $this->microtasks->isEmpty()) {
                \usleep((int) \round($waitSecs * 1_000_000));
            }
            $this->fireDueTimers();
            $this->drainMicrotasks();
            return;
        }

        $sec = (int) \floor($waitSecs);
        $usec = (int) \round(($waitSecs - $sec) * 1_000_000);
        $excepts = null;

        $ready = @\stream_select($reads, $writes, $excepts, $sec, $usec);
        if ($ready !== false && $ready > 0) {
            $readyReadIds = [];
            foreach ($reads as $stream) {
                if (\is_resource($stream)) {
                    $readyReadIds[\get_resource_id($stream)] = true;
                }
            }
            $readyWriteIds = [];
            foreach ($writes as $stream) {
                if (\is_resource($stream)) {
                    $readyWriteIds[\get_resource_id($stream)] = true;
                }
            }

            foreach ($this->readWatchers as $id => $entry) {
                if (isset($readyReadIds[$entry['streamId']]) && \array_key_exists($id, $this->readWatchers)) {
                    ($entry['callback'])();
                }
            }
            foreach ($this->writeWatchers as $id => $entry) {
                if (isset($readyWriteIds[$entry['streamId']]) && \array_key_exists($id, $this->writeWatchers)) {
                    ($entry['callback'])();
                }
            }
        }

        $this->fireDueTimers();
        $this->drainMicrotasks();
    }

    private function drainMicrotasks(): void
    {
        $limit = 10_000;
        while (!$this->microtasks->isEmpty() && $limit-- > 0) {
            $task = $this->microtasks->dequeue();
            $task();
        }
    }

    private function fireDueTimers(): void
    {
        if ($this->timers === []) {
            return;
        }
        $now = \microtime(true);
        foreach ($this->timers as $id => $timer) {
            if ($timer['dueAt'] <= $now) {
                unset($this->timers[$id]);
                ($timer['callback'])();
            }
        }
    }

    private function computeSelectTimeout(float $maxWaitSecs): float
    {
        if (!$this->microtasks->isEmpty()) {
            return 0.0;
        }
        $wait = \max(0.0, $maxWaitSecs);
        if ($this->timers !== []) {
            $now = \microtime(true);
            foreach ($this->timers as $timer) {
                $rem = \max(0.0, $timer['dueAt'] - $now);
                if ($rem < $wait) {
                    $wait = $rem;
                }
            }
        }
        return $wait;
    }
}
