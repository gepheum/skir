<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

/**
 * Manages the pool of multiplexed {@see H2Connection} sessions for a single resolved endpoint origin.
 *
 * @internal
 */
final class EndpointSubchannel
{
    /** @var array<int, H2Connection> */
    public array $sessions = [];

    /** @var array<int, int> Keepalive timer IDs keyed by session object ID */
    public array $keepaliveTimers = [];

    public int $connectingCount = 0;

    /** @var list<Deferred<null>> */
    public array $slotWaiters = [];

    public bool $retired = false;

    public function __construct(
        public readonly ParsedEndpoint $endpoint,
    ) {}

    public function hasHealthyCapacity(): bool
    {
        foreach ($this->sessions as $session) {
            if ($session->canOpenNewClientStream()) {
                return true;
            }
        }
        return false;
    }

    public function notifySlotAvailable(): void
    {
        if ($this->slotWaiters !== []) {
            $waiter = \array_shift($this->slotWaiters);
            $waiter->resolve(null);
        }
        if ($this->retired) {
            $this->closeIdleSessions();
        }
    }

    public function closeIdleSessions(): void
    {
        $loop = EventLoop::current();
        foreach ($this->sessions as $id => $session) {
            if ($session->activeStreamCount() === 0) {
                if (isset($this->keepaliveTimers[$id])) {
                    $loop->cancelTimer($this->keepaliveTimers[$id]);
                    unset($this->keepaliveTimers[$id]);
                }
                unset($this->sessions[$id]);
                $session->close(sendGoaway: true);
            }
        }
    }

    public function closeAll(): void
    {
        $loop = EventLoop::current();
        foreach ($this->keepaliveTimers as $timerId) {
            $loop->cancelTimer($timerId);
        }
        $this->keepaliveTimers = [];

        $sessions = $this->sessions;
        $this->sessions = [];
        foreach ($sessions as $session) {
            $session->close(sendGoaway: true);
        }

        $waiters = $this->slotWaiters;
        $this->slotWaiters = [];
        foreach ($waiters as $w) {
            $w->resolve(null);
        }
    }
}
