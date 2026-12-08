<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\ServerCallContext;
use SkirRpc\ServingStatus;

/**
 * Manages per-service health state and pushes deduplicated updates to active `HealthWatch` streams.
 *
 * @internal
 */
final class HealthRegistry
{
    /** @var array<string, ServingStatus> */
    private array $statuses = [
        '' => ServingStatus::Serving,
    ];

    private int $nextWatcherId = 1;

    /** @var array<string, array<int, \Closure(ServingStatus): void>> */
    private array $watchers = [];

    public function setStatus(string $service, ServingStatus $status): void
    {
        $this->statuses[$service] = $status;
        $listeners = $this->watchers[$service] ?? [];
        foreach ($listeners as $fn) {
            $fn($status);
        }
    }

    public function getStatus(string $service): ?ServingStatus
    {
        return $this->statuses[$service] ?? null;
    }

    public function handleCheck(string $service): string
    {
        $status = $this->statuses[$service] ?? null;
        if ($status === null) {
            throw new RpcError(RpcErrorCode::NotFound, "Unknown health service '{$service}'");
        }
        return $status->value;
    }

    /**
     * @param ServerCallContext<mixed> $ctx
     * @return \Generator<int, string>
     */
    public function handleWatch(string $service, ServerCallContext $ctx): \Generator
    {
        if ($ctx->isCancelled()) {
            return;
        }
        /** @var FiberQueue<ServingStatus> $queue */
        $queue = new FiberQueue(16);
        $initial = $this->statuses[$service] ?? ServingStatus::ServiceUnknown;
        $queue->push($initial);
        $lastSent = $initial;

        $watcherId = $this->nextWatcherId++;
        $this->watchers[$service][$watcherId] = static function (ServingStatus $next) use ($queue, &$lastSent): void {
            if ($next !== $lastSent) {
                $lastSent = $next;
                $queue->push($next);
            }
        };

        $ctx->addCancelCallback(function () use ($service, $watcherId, $queue): void {
            unset($this->watchers[$service][$watcherId]);
            $queue->close();
        });

        try {
            foreach ($queue as $status) {
                yield $status->value;
                if ($ctx->isCancelled()) {
                    break;
                }
            }
        } finally {
            unset($this->watchers[$service][$watcherId]);
        }
    }
}
