<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

/**
 * Represents an active RFC 9113 HTTP/2 stream on either client or server.
 *
 * Buffers early inbound `HEADERS` / `DATA` / `END_STREAM` / `RST_STREAM` events
 * atomically until higher-level SkirRPC stream handlers attach callbacks.
 *
 * @internal
 */
final class H2Stream
{
    public int $sendWindow;
    public int $unackedInboundBytes = 0;
    public bool $inboundPaused = false;

    public bool $headersSent = false;
    public bool $localEnded = false;
    public bool $remoteEnded = false;
    public bool $localReset = false;
    public ?int $remoteResetCode = null;

    /** @var list<array{0: string, 1: string}> */
    public array $initialHeaders = [];

    /** @var list<array{0: string, 1: string}> */
    public array $trailingHeaders = [];

    private bool $receivedInitialHeaders = false;

    /** @var list<string> */
    private array $pendingDataChunks = [];

    private bool $callbacksAttached = false;

    /** @var ?\Closure(list<array{0: string, 1: string}>, bool): void */
    private ?\Closure $onHeadersCb = null;

    /** @var ?\Closure(string): void */
    private ?\Closure $onDataCb = null;

    /** @var ?\Closure(list<array{0: string, 1: string}>): void */
    private ?\Closure $onEndCb = null;

    /** @var ?\Closure(int): void */
    private ?\Closure $onResetCb = null;

    /** @var ?\Closure(\Throwable): void */
    private ?\Closure $onConnectionErrorCb = null;

    /** @var list<Deferred<null>> */
    private array $windowWaiters = [];

    public function __construct(
        public readonly int $id,
        public readonly H2Connection $connection,
        int $initialSendWindow,
    ) {
        $this->sendWindow = $initialSendWindow;
    }

    public function isClosed(): bool
    {
        return ($this->localEnded && $this->remoteEnded)
            || $this->localReset
            || $this->remoteResetCode !== null
            || $this->connection->isClosed();
    }

    /**
     * Attaches inbound stream event callbacks and atomically replays any buffered events.
     *
     * @param ?\Closure(list<array{0: string, 1: string}>, bool): void $onHeaders
     * @param \Closure(string): void $onData
     * @param \Closure(list<array{0: string, 1: string}>): void $onEnd
     * @param \Closure(int): void $onReset
     * @param ?\Closure(\Throwable): void $onConnectionError
     */
    public function attachCallbacks(
        ?\Closure $onHeaders,
        \Closure $onData,
        \Closure $onEnd,
        \Closure $onReset,
        ?\Closure $onConnectionError = null,
    ): void {
        $this->onHeadersCb = $onHeaders;
        $this->onDataCb = $onData;
        $this->onEndCb = $onEnd;
        $this->onResetCb = $onReset;
        $this->onConnectionErrorCb = $onConnectionError;
        $this->callbacksAttached = true;

        if ($this->receivedInitialHeaders && $onHeaders !== null) {
            $onHeaders($this->initialHeaders, $this->remoteEnded && $this->pendingDataChunks === [] && $this->trailingHeaders === []);
        }

        if ($this->pendingDataChunks !== []) {
            $chunks = $this->pendingDataChunks;
            $this->pendingDataChunks = [];
            foreach ($chunks as $chunk) {
                $onData($chunk);
            }
        }

        if ($this->remoteResetCode !== null) {
            $onReset($this->remoteResetCode);
        } elseif ($this->remoteEnded) {
            $onEnd($this->trailingHeaders);
        }
    }

    public function setInboundPaused(bool $paused): void
    {
        if ($this->inboundPaused === $paused) {
            return;
        }
        $this->inboundPaused = $paused;
        if (!$paused && $this->unackedInboundBytes > 0 && !$this->remoteEnded && !$this->isClosed()) {
            $inc = $this->unackedInboundBytes;
            $this->unackedInboundBytes = 0;
            $this->connection->sendWindowUpdate($this->id, $inc);
        }
    }

    /**
     * Sends initial or trailing HTTP/2 `HEADERS` (and `CONTINUATION` frames if needed).
     *
     * @param list<array{0: string, 1: string}> $headers
     */
    public function sendHeaders(array $headers, bool $endStream = false): void
    {
        if ($this->localEnded || $this->localReset) {
            return;
        }
        if ($this->remoteResetCode !== null) {
            throw new RpcError(RpcErrorCode::Cancelled, 'HTTP/2 stream was reset by peer');
        }
        $this->headersSent = true;
        if ($endStream) {
            $this->localEnded = true;
        }
        $this->connection->sendHeadersFrame($this->id, $headers, $endStream);
        $this->connection->checkStreamCleanup($this->id);
    }

    /**
     * Writes `$data` over one or more flow-controlled HTTP/2 `DATA` frames,
     * suspending the current Fiber whenever stream or connection flow-control credit is exhausted.
     */
    public function writeData(string $data, bool $endStream = false): void
    {
        if ($this->localEnded) {
            throw new RpcError(RpcErrorCode::FailedPrecondition, 'Cannot write DATA after END_STREAM');
        }
        if ($this->connection->isClosed()) {
            throw new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 connection closed');
        }

        $totalLen = \strlen($data);
        if ($totalLen === 0) {
            if ($this->localReset || $this->remoteResetCode !== null) {
                throw new RpcError(RpcErrorCode::Cancelled, 'HTTP/2 stream was reset');
            }
            if ($endStream) {
                $this->localEnded = true;
                $this->connection->enqueueFrame(H2Constants::FRAME_DATA, H2Constants::FLAG_END_STREAM, $this->id, '');
                $this->connection->checkStreamCleanup($this->id);
            }
            return;
        }

        $offset = 0;
        while ($offset < $totalLen) {
            if ($this->localReset || $this->remoteResetCode !== null) {
                throw new RpcError(RpcErrorCode::Cancelled, 'HTTP/2 stream reset during write');
            }
            if ($this->connection->isClosed()) {
                throw new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 connection closed during write');
            }

            $avail = \min($this->sendWindow, $this->connection->connectionSendWindow());
            if ($avail <= 0) {
                /** @var Deferred<null> $waiter */
                $waiter = new Deferred();
                $this->windowWaiters[] = $waiter;
                $waiter->await();
                continue;
            }

            $remaining = $totalLen - $offset;
            $chunkLen = \min($remaining, $avail, $this->connection->peerMaxFrameSize());
            $chunk = \substr($data, $offset, $chunkLen);
            $offset += $chunkLen;

            $isLast = $offset >= $totalLen;
            $flags = ($isLast && $endStream) ? H2Constants::FLAG_END_STREAM : 0;
            if ($isLast && $endStream) {
                $this->localEnded = true;
            }

            $this->sendWindow -= $chunkLen;
            $this->connection->consumeConnectionSendWindow($chunkLen);
            $this->connection->enqueueFrame(H2Constants::FRAME_DATA, $flags, $this->id, $chunk);
            $this->connection->waitWriteBufferDrain();
        }

        $this->connection->checkStreamCleanup($this->id);
    }

    /**
     * Sends an HTTP/2 `RST_STREAM` frame for this stream if not already closed.
     */
    public function reset(int $errorCode = H2Constants::CANCEL): void
    {
        if ($this->localReset || ($this->localEnded && $this->remoteEnded) || $this->remoteResetCode !== null) {
            return;
        }
        $this->localReset = true;
        $this->wakeWindowWaiters();
        if (!$this->connection->isClosed()) {
            $this->connection->sendRstStream($this->id, $errorCode);
        }
        $this->connection->checkStreamCleanup($this->id);
    }

    /**
     * @internal Called by {@see H2Connection} when decoded `HEADERS` arrive.
     * @param list<array{0: string, 1: string}> $headers
     */
    public function handleInboundHeaders(array $headers, bool $endStream): void
    {
        if (!$this->receivedInitialHeaders) {
            // Check for informational 1xx response status on client streams
            foreach ($headers as [$k, $v]) {
                if ($k === ':status' && \str_starts_with($v, '1') && \strlen($v) === 3 && !$endStream) {
                    return;
                }
            }
            $this->receivedInitialHeaders = true;
            $this->initialHeaders = $headers;
            if ($endStream) {
                $this->remoteEnded = true;
            }
            if ($this->callbacksAttached) {
                if ($this->onHeadersCb !== null) {
                    ($this->onHeadersCb)($headers, $endStream);
                }
                if ($endStream && $this->onEndCb !== null) {
                    ($this->onEndCb)([]);
                }
            }
        } else {
            // Trailing headers (RFC 9113 §8.1: trailing HEADERS must carry END_STREAM)
            $this->trailingHeaders = $headers;
            $this->remoteEnded = true;
            if ($this->callbacksAttached && $this->onEndCb !== null) {
                ($this->onEndCb)($headers);
            }
        }
    }

    /**
     * @internal Called by {@see H2Connection} when a `DATA` frame arrives.
     */
    public function handleInboundData(string $payload, bool $endStream): void
    {
        if ($payload !== '') {
            if ($this->callbacksAttached && $this->onDataCb !== null) {
                ($this->onDataCb)($payload);
            } else {
                $this->pendingDataChunks[] = $payload;
            }
        }

        if ($endStream && !$this->remoteEnded) {
            $this->remoteEnded = true;
            if ($this->callbacksAttached && $this->onEndCb !== null) {
                ($this->onEndCb)($this->trailingHeaders);
            }
        }
    }

    /**
     * @internal Called by {@see H2Connection} when `RST_STREAM` arrives.
     */
    public function handleInboundReset(int $errorCode): void
    {
        $this->remoteResetCode = $errorCode;
        $this->wakeWindowWaiters();
        if ($this->callbacksAttached && $this->onResetCb !== null) {
            ($this->onResetCb)($errorCode);
        }
    }

    /**
     * @internal Called by {@see H2Connection} when the underlying TCP/TLS connection drops or receives GOAWAY > id.
     */
    public function handleConnectionAbort(\Throwable $err): void
    {
        $this->wakeWindowWaiters();
        if ($this->callbacksAttached && $this->onConnectionErrorCb !== null) {
            ($this->onConnectionErrorCb)($err);
        } elseif ($this->callbacksAttached && $this->onResetCb !== null) {
            ($this->onResetCb)(H2Constants::CONNECT_ERROR);
        }
    }

    public function adjustSendWindow(int $delta): void
    {
        $this->sendWindow += $delta;
        if ($this->sendWindow > 0) {
            $this->wakeWindowWaiters();
        }
    }

    public function wakeWindowWaiters(): void
    {
        if ($this->windowWaiters === []) {
            return;
        }
        $waiters = $this->windowWaiters;
        $this->windowWaiters = [];
        foreach ($waiters as $w) {
            $w->resolve(null);
        }
    }
}
