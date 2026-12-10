<?php

declare(strict_types=1);

namespace SkirRpc\Internal;

use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

/**
 * Pure-PHP RFC 9113 HTTP/2 connection engine over non-blocking PHP stream sockets.
 *
 * Supports both client (`isServer = false`) and server (`isServer = true`) roles,
 * HPACK compression, `CONTINUATION` assembly, stream/connection flow control,
 * `SETTINGS` negotiation, `PING` keepalives, `RST_STREAM`, and graceful `GOAWAY`.
 *
 * @internal
 */
final class H2Connection
{
    private const int LOCAL_INITIAL_WINDOW_SIZE = 1_048_576; // 1 MiB per stream
    private const int LOCAL_CONNECTION_WINDOW_TARGET = 16_777_215; // ~16 MiB connection window
    private const int WRITE_BUFFER_HIGH_WATER = 262_144;
    private const float RAPID_RESET_WINDOW_SECS = 10.0;

    private readonly Hpack $encoder;
    private readonly Hpack $decoder;

    private string $readBuffer;
    private string $writeBuffer = '';
    private bool $prefaceReceived;

    private int $nextClientStreamId = 1;
    private int $lastPeerStreamId = 0;

    private int $connectionSendWindow = H2Constants::DEFAULT_INITIAL_WINDOW_SIZE;
    private int $unackedConnectionInboundBytes = 0;

    private int $peerInitialWindowSize = H2Constants::DEFAULT_INITIAL_WINDOW_SIZE;
    private int $peerMaxFrameSize = H2Constants::DEFAULT_MAX_FRAME_SIZE;
    private int $peerMaxConcurrentStreams = \PHP_INT_MAX;
    private bool $peerSettingsReceived = false;

    private int $localMaxConcurrentStreams;
    private int $localMaxHeaderListSize = 1_048_576;
    private readonly int $maxRapidResets;
    private readonly int $headerReadTimeoutMs;
    private readonly int $idleTimeoutMs;

    private float $rstWindowStart = 0.0;
    private int $rstCountInWindow = 0;
    private ?int $prefaceTimerId = null;
    private ?int $idleTimerId = null;

    /** @var array<int, H2Stream> */
    private array $streams = [];

    private ?int $continuationStreamId = null;
    private bool $continuationEndStream = false;
    private string $continuationBuffer = '';

    private bool $goawaySent = false;
    private bool $goawayReceived = false;

    private bool $closed = false;
    private ?int $readWatcherId = null;
    private ?int $writeWatcherId = null;

    /** @var list<Deferred<null>> */
    private array $writeDrainWaiters = [];

    /** @var array<string, Deferred<string>> */
    private array $pingWaiters = [];

    /** @var Deferred<null> */
    private readonly Deferred $readyDeferred;

    /**
     * @param resource $socket Non-blocking TCP or TLS stream socket.
     * @param ?\Closure(H2Stream): void $onServerStream Invoked on server whenever a new client stream's initial HEADERS arrive.
     * @param ?\Closure(self): void $onClose Invoked once when the connection closes.
     * @param ?\Closure(int, int): void $onGoaway Invoked when peer sends GOAWAY (`$lastStreamId, $errorCode`).
     * @param ?\Closure(): void $onSettingsChanged Invoked whenever peer SETTINGS (e.g. `MAX_CONCURRENT_STREAMS`) update.
     */
    public function __construct(
        private mixed $socket,
        public readonly bool $isServer,
        int $localMaxConcurrentStreams = 256,
        string $initialReadBytes = '',
        public readonly string $peerAddress = '',
        /** @var ?array<string, mixed> */
        public readonly ?array $tlsPeerCertificate = null,
        private readonly ?\Closure $onServerStream = null,
        private readonly ?\Closure $onClose = null,
        private readonly ?\Closure $onGoaway = null,
        private readonly ?\Closure $onSettingsChanged = null,
        int $maxRapidResets = 0,
        int $headerReadTimeoutMs = 30_000,
        int $idleTimeoutMs = 60_000,
    ) {
        $this->encoder = new Hpack(4096);
        $this->decoder = new Hpack(4096);
        $this->localMaxConcurrentStreams = \max(1, $localMaxConcurrentStreams);
        $this->maxRapidResets = $maxRapidResets > 0 ? $maxRapidResets : \max($this->localMaxConcurrentStreams * 2, 100);
        $this->headerReadTimeoutMs = $headerReadTimeoutMs;
        $this->idleTimeoutMs = $idleTimeoutMs;
        $this->readBuffer = $initialReadBytes;
        $this->prefaceReceived = !$isServer;
        /** @var Deferred<null> $rd */
        $rd = new Deferred();
        $this->readyDeferred = $rd;
        @\stream_set_blocking($this->socket, false);
    }

    /**
     * Starts reading/writing frames on the event loop and sends the HTTP/2 preface + initial `SETTINGS`.
     */
    public function start(): void
    {
        if ($this->closed) {
            return;
        }
        if (!$this->isServer) {
            $this->writeBuffer .= H2Constants::CLIENT_PREFACE;
        }
        $settingsPayload = \pack(
            'nNnN',
            H2Constants::SETTINGS_MAX_CONCURRENT_STREAMS,
            $this->localMaxConcurrentStreams,
            H2Constants::SETTINGS_INITIAL_WINDOW_SIZE,
            self::LOCAL_INITIAL_WINDOW_SIZE,
        );
        if (!$this->isServer) {
            $settingsPayload .= \pack('nN', H2Constants::SETTINGS_ENABLE_PUSH, 0);
        }
        $this->enqueueFrame(H2Constants::FRAME_SETTINGS, 0, 0, $settingsPayload);

        // Increase connection-level receive window from 65535 to ~16 MiB
        $connIncrement = self::LOCAL_CONNECTION_WINDOW_TARGET - H2Constants::DEFAULT_INITIAL_WINDOW_SIZE;
        $this->enqueueFrame(H2Constants::FRAME_WINDOW_UPDATE, 0, 0, \pack('N', $connIncrement));

        $loop = EventLoop::current();
        $this->readWatcherId = $loop->onReadable($this->socket, function (): void {
            $this->onSocketReadable();
        });

        $this->flushWriteBuffer();

        if ($this->isServer && !$this->prefaceReceived && $this->headerReadTimeoutMs > 0) {
            $this->prefaceTimerId = $loop->addTimer($this->headerReadTimeoutMs / 1000.0, function (): void {
                $this->prefaceTimerId = null;
                if (!$this->closed && !$this->prefaceReceived) {
                    $this->closeWithError(new RpcError(RpcErrorCode::DeadlineExceeded, 'Timed out waiting for HTTP/2 client preface'));
                }
            });
        } elseif ($this->isServer && $this->prefaceReceived) {
            $this->resetIdleTimer();
        }

        if ($this->readBuffer !== '') {
            $loop->defer(function (): void {
                $this->processReadBuffer();
            });
        }
    }

    /**
     * Awaits receipt of the peer's initial `SETTINGS` frame (connection handshake verification).
     */
    public function waitUntilReady(?float $timeoutSecs = 5.0): void
    {
        if ($this->peerSettingsReceived) {
            return;
        }
        if ($timeoutSecs === null) {
            $this->readyDeferred->await();
            return;
        }
        $timerId = EventLoop::current()->addTimer($timeoutSecs, function (): void {
            if (!$this->readyDeferred->isSettled()) {
                $err = new RpcError(RpcErrorCode::Unavailable, 'Timed out waiting for HTTP/2 peer SETTINGS');
                $this->readyDeferred->reject($err);
                $this->closeWithError($err);
            }
        });
        try {
            $this->readyDeferred->await();
        } finally {
            EventLoop::current()->cancelTimer($timerId);
        }
    }

    public function isClosed(): bool
    {
        return $this->closed;
    }

    public function isDraining(): bool
    {
        return $this->closed || $this->goawayReceived || $this->goawaySent;
    }

    public function activeStreamCount(): int
    {
        return \count($this->streams);
    }

    public function peerMaxConcurrentStreams(): int
    {
        return $this->peerMaxConcurrentStreams;
    }

    public function peerMaxFrameSize(): int
    {
        return $this->peerMaxFrameSize;
    }

    public function connectionSendWindow(): int
    {
        return $this->connectionSendWindow;
    }

    public function consumeConnectionSendWindow(int $bytes): void
    {
        $this->connectionSendWindow -= $bytes;
    }

    public function canOpenNewClientStream(): bool
    {
        if ($this->isServer || $this->isDraining()) {
            return false;
        }
        if ($this->nextClientStreamId > 0x7ffffffd) {
            return false;
        }
        return \count($this->streams) < $this->peerMaxConcurrentStreams;
    }

    /**
     * Allocates a new odd-numbered client HTTP/2 stream.
     */
    public function openClientStream(): H2Stream
    {
        if ($this->isServer) {
            throw new \LogicException('Server H2Connection cannot open client streams');
        }
        if ($this->closed) {
            throw new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 session is closed');
        }
        if ($this->goawayReceived) {
            throw new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 session received GOAWAY');
        }
        $streamId = $this->nextClientStreamId;
        $this->nextClientStreamId += 2;
        $stream = new H2Stream($streamId, $this, $this->peerInitialWindowSize);
        $this->streams[$streamId] = $stream;
        return $stream;
    }

    /**
     * Sends an HTTP/2 `PING` frame and returns a {@see Deferred} resolving with the 8-byte payload on ACK.
     *
     * @return Deferred<string>
     */
    public function sendPing(?string $opaque8 = null): Deferred
    {
        /** @var Deferred<string> $d */
        $d = new Deferred();
        if ($this->closed) {
            $d->reject(new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 session is closed'));
            return $d;
        }
        $payload = $opaque8 !== null && \strlen($opaque8) === 8
            ? $opaque8
            : \random_bytes(8);
        $this->pingWaiters[$payload] = $d;
        $this->enqueueFrame(H2Constants::FRAME_PING, 0, 0, $payload);
        return $d;
    }

    /**
     * Sends an HTTP/2 `GOAWAY` frame to initiate graceful connection draining or report a connection error.
     */
    public function sendGoaway(
        int $errorCode = H2Constants::NO_ERROR,
        ?int $lastStreamId = null,
        string $debugData = '',
    ): void {
        if ($this->closed || $this->goawaySent) {
            return;
        }
        $this->goawaySent = true;
        $lastId = ($lastStreamId ?? $this->lastPeerStreamId) & 0x7fffffff;
        $payload = \pack('NN', $lastId, $errorCode) . $debugData;
        $this->enqueueFrame(H2Constants::FRAME_GOAWAY, 0, 0, $payload);
    }

    public function sendRstStream(int $streamId, int $errorCode): void
    {
        if ($this->closed) {
            return;
        }
        $this->enqueueFrame(H2Constants::FRAME_RST_STREAM, 0, $streamId, \pack('N', $errorCode));
    }

    public function sendWindowUpdate(int $streamId, int $increment): void
    {
        if ($this->closed || $increment <= 0) {
            return;
        }
        $this->enqueueFrame(H2Constants::FRAME_WINDOW_UPDATE, 0, $streamId, \pack('N', $increment & 0x7fffffff));
    }

    /**
     * HPACK-encodes `$headers` and transmits `HEADERS` (+ `CONTINUATION` if exceeding `peerMaxFrameSize`).
     *
     * @param list<array{0: string, 1: string}> $headers
     */
    public function sendHeadersFrame(int $streamId, array $headers, bool $endStream): void
    {
        if ($this->closed) {
            throw new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 connection closed');
        }
        $block = $this->encoder->encode($headers);
        $maxFrame = $this->peerMaxFrameSize;
        $total = \strlen($block);

        if ($total <= $maxFrame) {
            $flags = H2Constants::FLAG_END_HEADERS | ($endStream ? H2Constants::FLAG_END_STREAM : 0);
            $this->enqueueFrame(H2Constants::FRAME_HEADERS, $flags, $streamId, $block);
            return;
        }

        $firstChunk = \substr($block, 0, $maxFrame);
        $firstFlags = $endStream ? H2Constants::FLAG_END_STREAM : 0;
        $this->enqueueFrame(H2Constants::FRAME_HEADERS, $firstFlags, $streamId, $firstChunk);

        $offset = $maxFrame;
        while ($offset < $total) {
            $len = \min($maxFrame, $total - $offset);
            $chunk = \substr($block, $offset, $len);
            $offset += $len;
            $contFlags = $offset >= $total ? H2Constants::FLAG_END_HEADERS : 0;
            $this->enqueueFrame(H2Constants::FRAME_CONTINUATION, $contFlags, $streamId, $chunk);
        }
    }

    public function enqueueFrame(int $type, int $flags, int $streamId, string $payload): void
    {
        if ($this->closed) {
            return;
        }
        $len = \strlen($payload);
        $header = \chr(($len >> 16) & 0xff)
            . \chr(($len >> 8) & 0xff)
            . \chr($len & 0xff)
            . \chr($type & 0xff)
            . \chr($flags & 0xff)
            . \pack('N', $streamId & 0x7fffffff);
        $this->writeBuffer .= $header . $payload;
        $this->flushWriteBuffer();
    }

    public function waitWriteBufferDrain(): void
    {
        if ($this->closed || \strlen($this->writeBuffer) <= self::WRITE_BUFFER_HIGH_WATER) {
            return;
        }
        /** @var Deferred<null> $d */
        $d = new Deferred();
        $this->writeDrainWaiters[] = $d;
        $d->await();
    }

    public function checkStreamCleanup(int $streamId): void
    {
        $stream = $this->streams[$streamId] ?? null;
        if ($stream === null) {
            return;
        }
        if (($stream->localEnded && $stream->remoteEnded) || $stream->localReset || $stream->remoteResetCode !== null) {
            unset($this->streams[$streamId]);
            if ($this->isServer && $this->streams === [] && !$this->closed) {
                $this->resetIdleTimer();
            }
            if ($this->onSettingsChanged !== null) {
                ($this->onSettingsChanged)();
            }
        }
    }

    /**
     * Closes the HTTP/2 connection and aborts any remaining open streams.
     */
    public function close(bool $sendGoaway = true, int $errorCode = H2Constants::NO_ERROR): void
    {
        if ($this->closed) {
            return;
        }
        if ($sendGoaway && !$this->goawaySent) {
            $this->sendGoaway($errorCode);
            $this->flushWriteBuffer();
        }
        $this->closeWithError(new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 connection closed'));
    }

    private function onSocketReadable(): void
    {
        if ($this->closed || !\is_resource($this->socket)) {
            $this->closeWithError(new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 socket closed'));
            return;
        }

        $readAny = false;
        while (\is_resource($this->socket)) {
            $chunk = @\fread($this->socket, 65_536);
            if ($chunk === false || $chunk === '') {
                break;
            }
            $this->readBuffer .= $chunk;
            $readAny = true;
            if (\strlen($chunk) < 65_536) {
                break;
            }
        }

        if ($readAny) {
            $this->processReadBuffer();
            if ($this->isServer && !$this->closed && $this->prefaceReceived && $this->streams === []) {
                $this->resetIdleTimer();
            }
        }

        if (!$this->closed && (!\is_resource($this->socket) || @\feof($this->socket))) {
            if ($this->readBuffer !== '') {
                $this->processReadBuffer();
            }
            if (!$this->closed) {
                $this->closeWithError(new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 peer closed connection'));
            }
        }
    }

    private function flushWriteBuffer(): void
    {
        if ($this->closed || $this->writeBuffer === '') {
            return;
        }
        if (!\is_resource($this->socket)) {
            $this->closeWithError(new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 socket closed while writing'));
            return;
        }

        while ($this->writeBuffer !== '') {
            $written = @\fwrite($this->socket, $this->writeBuffer);
            if ($written === false) {
                $this->closeWithError(new RpcError(RpcErrorCode::Unavailable, 'HTTP/2 socket write failed'));
                return;
            }
            if ($written === 0) {
                break;
            }
            $this->writeBuffer = \substr($this->writeBuffer, $written);
        }

        if (\strlen($this->writeBuffer) <= self::WRITE_BUFFER_HIGH_WATER && $this->writeDrainWaiters !== []) {
            $waiters = $this->writeDrainWaiters;
            $this->writeDrainWaiters = [];
            foreach ($waiters as $w) {
                $w->resolve(null);
            }
        }

        if ($this->writeBuffer !== '' && $this->writeWatcherId === null) {
            $this->writeWatcherId = EventLoop::current()->onWritable($this->socket, function (): void {
                if ($this->writeWatcherId !== null) {
                    EventLoop::current()->removeWatcher($this->writeWatcherId);
                    $this->writeWatcherId = null;
                }
                $this->flushWriteBuffer();
            });
        }
    }

    private function processReadBuffer(): void
    {
        if ($this->closed) {
            return;
        }

        if (!$this->prefaceReceived) {
            $bufLen = \strlen($this->readBuffer);
            $checkLen = \min($bufLen, H2Constants::CLIENT_PREFACE_LEN);
            if (\strncmp($this->readBuffer, H2Constants::CLIENT_PREFACE, $checkLen) !== 0) {
                $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Invalid HTTP/2 client connection preface');
                return;
            }
            if ($bufLen < H2Constants::CLIENT_PREFACE_LEN) {
                return;
            }
            $this->readBuffer = \substr($this->readBuffer, H2Constants::CLIENT_PREFACE_LEN);
            $this->prefaceReceived = true;
            $this->cancelPrefaceTimer();
            $this->resetIdleTimer();
        }

        while (!$this->closed && \strlen($this->readBuffer) >= 9) {
            $b0 = \ord($this->readBuffer[0]);
            $b1 = \ord($this->readBuffer[1]);
            $b2 = \ord($this->readBuffer[2]);
            $length = ($b0 << 16) | ($b1 << 8) | $b2;
            $type = \ord($this->readBuffer[3]);
            $flags = \ord($this->readBuffer[4]);
            /** @var array{1: int} $unpackedStream */
            $unpackedStream = \unpack('N', \substr($this->readBuffer, 5, 4));
            $streamId = $unpackedStream[1] & 0x7fffffff;

            if ($length > H2Constants::DEFAULT_MAX_FRAME_SIZE) {
                $this->protocolError(H2Constants::FRAME_SIZE_ERROR, "Frame size {$length} exceeds local SETTINGS_MAX_FRAME_SIZE");
                return;
            }

            if (\strlen($this->readBuffer) < 9 + $length) {
                break;
            }

            $payload = \substr($this->readBuffer, 9, $length);
            $this->readBuffer = \substr($this->readBuffer, 9 + $length);

            if ($this->continuationStreamId !== null) {
                if ($type !== H2Constants::FRAME_CONTINUATION || $streamId !== $this->continuationStreamId) {
                    $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Expected CONTINUATION frame for incomplete header block');
                    return;
                }
            }

            $this->handleFrame($type, $flags, $streamId, $payload);
        }
    }

    private function handleFrame(int $type, int $flags, int $streamId, string $payload): void
    {
        switch ($type) {
            case H2Constants::FRAME_SETTINGS:
                $this->handleSettingsFrame($flags, $streamId, $payload);
                break;

            case H2Constants::FRAME_HEADERS:
                $this->handleHeadersFrame($flags, $streamId, $payload);
                break;

            case H2Constants::FRAME_CONTINUATION:
                $this->handleContinuationFrame($flags, $streamId, $payload);
                break;

            case H2Constants::FRAME_DATA:
                $this->handleDataFrame($flags, $streamId, $payload);
                break;

            case H2Constants::FRAME_WINDOW_UPDATE:
                $this->handleWindowUpdateFrame($streamId, $payload);
                break;

            case H2Constants::FRAME_PING:
                $this->handlePingFrame($flags, $streamId, $payload);
                break;

            case H2Constants::FRAME_RST_STREAM:
                $this->handleRstStreamFrame($streamId, $payload);
                break;

            case H2Constants::FRAME_GOAWAY:
                $this->handleGoawayFrame($streamId, $payload);
                break;

            case H2Constants::FRAME_PRIORITY:
                if ($streamId === 0 || \strlen($payload) !== 5) {
                    $this->protocolError(
                        $streamId === 0 ? H2Constants::PROTOCOL_ERROR : H2Constants::FRAME_SIZE_ERROR,
                        'Malformed PRIORITY frame',
                    );
                }
                break;

            case H2Constants::FRAME_PUSH_PROMISE:
                if (!$this->isServer) {
                    $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Server push disabled');
                }
                break;

            default:
                // RFC 9113 §5.5: Unknown frame types MUST be ignored.
                break;
        }
    }

    private function handleSettingsFrame(int $flags, int $streamId, string $payload): void
    {
        if ($streamId !== 0) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'SETTINGS frame on non-zero stream');
            return;
        }
        $len = \strlen($payload);
        if (($flags & H2Constants::FLAG_ACK) !== 0) {
            if ($len !== 0) {
                $this->protocolError(H2Constants::FRAME_SIZE_ERROR, 'Non-empty SETTINGS ACK');
            }
            return;
        }
        if ($len % 6 !== 0) {
            $this->protocolError(H2Constants::FRAME_SIZE_ERROR, 'Invalid SETTINGS payload length');
            return;
        }

        for ($offset = 0; $offset < $len; $offset += 6) {
            /** @var array{id: int, val: int} $pair */
            $pair = \unpack('nid/Nval', \substr($payload, $offset, 6));
            $id = $pair['id'];
            $val = $pair['val'];
            switch ($id) {
                case H2Constants::SETTINGS_HEADER_TABLE_SIZE:
                    $this->encoder->setProtocolMaxTableSize($val, isEncoder: true);
                    break;

                case H2Constants::SETTINGS_ENABLE_PUSH:
                    if ($val !== 0 && $val !== 1) {
                        $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Invalid SETTINGS_ENABLE_PUSH value');
                        return;
                    }
                    break;

                case H2Constants::SETTINGS_MAX_CONCURRENT_STREAMS:
                    $this->peerMaxConcurrentStreams = \max(1, $val);
                    break;

                case H2Constants::SETTINGS_INITIAL_WINDOW_SIZE:
                    if ($val > H2Constants::MAX_FLOW_CONTROL_WINDOW) {
                        $this->protocolError(H2Constants::FLOW_CONTROL_ERROR, 'SETTINGS_INITIAL_WINDOW_SIZE overflow');
                        return;
                    }
                    $delta = $val - $this->peerInitialWindowSize;
                    $this->peerInitialWindowSize = $val;
                    if ($delta !== 0) {
                        foreach ($this->streams as $stream) {
                            if ($stream->sendWindow + $delta > H2Constants::MAX_FLOW_CONTROL_WINDOW) {
                                $this->protocolError(H2Constants::FLOW_CONTROL_ERROR, 'Stream send window overflow on SETTINGS update');
                                return;
                            }
                            $stream->adjustSendWindow($delta);
                        }
                    }
                    break;

                case H2Constants::SETTINGS_MAX_FRAME_SIZE:
                    if ($val < H2Constants::DEFAULT_MAX_FRAME_SIZE || $val > H2Constants::MAX_ALLOWED_FRAME_SIZE) {
                        $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Invalid SETTINGS_MAX_FRAME_SIZE');
                        return;
                    }
                    $this->peerMaxFrameSize = $val;
                    break;

                case H2Constants::SETTINGS_MAX_HEADER_LIST_SIZE:
                    // Advisory peer limit; ignored if larger than needed.
                    break;
            }
        }

        // Immediately acknowledge peer SETTINGS
        $this->enqueueFrame(H2Constants::FRAME_SETTINGS, H2Constants::FLAG_ACK, 0, '');

        if (!$this->peerSettingsReceived) {
            $this->peerSettingsReceived = true;
            $this->readyDeferred->resolve(null);
        }
        if ($this->onSettingsChanged !== null) {
            ($this->onSettingsChanged)();
        }
    }

    private function handleHeadersFrame(int $flags, int $streamId, string $payload): void
    {
        if ($streamId === 0) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'HEADERS frame on stream 0');
            return;
        }

        $offset = 0;
        $end = \strlen($payload);
        $padLen = 0;

        if (($flags & H2Constants::FLAG_PADDED) !== 0) {
            if ($end < 1) {
                $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Truncated padded HEADERS frame');
                return;
            }
            $padLen = \ord($payload[0]);
            $offset += 1;
        }

        if (($flags & H2Constants::FLAG_PRIORITY) !== 0) {
            if ($end - $offset < 5) {
                $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Truncated priority HEADERS frame');
                return;
            }
            $offset += 5;
        }

        if ($padLen > $end - $offset) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Invalid padding length in HEADERS frame');
            return;
        }

        $fragment = \substr($payload, $offset, ($end - $offset) - $padLen);
        $endStream = ($flags & H2Constants::FLAG_END_STREAM) !== 0;
        $endHeaders = ($flags & H2Constants::FLAG_END_HEADERS) !== 0;

        if (!$endHeaders) {
            $this->continuationStreamId = $streamId;
            $this->continuationEndStream = $endStream;
            $this->continuationBuffer = $fragment;
            return;
        }

        $this->completeHeaderBlock($streamId, $fragment, $endStream);
    }

    private function handleContinuationFrame(int $flags, int $streamId, string $payload): void
    {
        if ($this->continuationStreamId === null || $streamId !== $this->continuationStreamId) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Unexpected CONTINUATION frame');
            return;
        }
        $this->continuationBuffer .= $payload;
        if (($flags & H2Constants::FLAG_END_HEADERS) !== 0) {
            $fullBlock = $this->continuationBuffer;
            $endStream = $this->continuationEndStream;
            $this->continuationStreamId = null;
            $this->continuationBuffer = '';
            $this->continuationEndStream = false;
            $this->completeHeaderBlock($streamId, $fullBlock, $endStream);
        }
    }

    private function completeHeaderBlock(int $streamId, string $headerBlock, bool $endStream): void
    {
        try {
            $headers = $this->decoder->decode($headerBlock, $this->localMaxHeaderListSize);
        } catch (HpackException $e) {
            $this->protocolError(H2Constants::COMPRESSION_ERROR, $e->getMessage());
            return;
        }

        if ($this->isServer) {
            if (($streamId & 1) === 0) {
                $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Even-numbered client stream ID');
                return;
            }
            $existing = $this->streams[$streamId] ?? null;
            if ($existing === null) {
                if ($streamId <= $this->lastPeerStreamId) {
                    $this->protocolError(H2Constants::STREAM_CLOSED, 'Non-monotonic client stream ID');
                    return;
                }
                $this->lastPeerStreamId = $streamId;
                if ($this->goawaySent) {
                    $this->sendRstStream($streamId, H2Constants::REFUSED_STREAM);
                    return;
                }
                if (\count($this->streams) >= $this->localMaxConcurrentStreams) {
                    $this->sendRstStream($streamId, H2Constants::REFUSED_STREAM);
                    return;
                }
                $stream = new H2Stream($streamId, $this, $this->peerInitialWindowSize);
                $this->streams[$streamId] = $stream;
                $this->cancelIdleTimer();
                $stream->handleInboundHeaders($headers, $endStream);
                if ($this->onServerStream !== null) {
                    $cb = $this->onServerStream;
                    EventLoop::current()->spawn(static function () use ($cb, $stream): void {
                        $cb($stream);
                    });
                }
                $this->checkStreamCleanup($streamId);
                return;
            }
            $existing->handleInboundHeaders($headers, $endStream);
            $this->checkStreamCleanup($streamId);
            return;
        }

        // Client side
        $stream = $this->streams[$streamId] ?? null;
        if ($stream === null) {
            return;
        }
        $stream->handleInboundHeaders($headers, $endStream);
        $this->checkStreamCleanup($streamId);
    }

    private function handleDataFrame(int $flags, int $streamId, string $payload): void
    {
        if ($streamId === 0) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'DATA frame on stream 0');
            return;
        }

        $rawLen = \strlen($payload);
        if ($rawLen > 0) {
            $this->unackedConnectionInboundBytes += $rawLen;
            if ($this->unackedConnectionInboundBytes >= 1_048_576) {
                $inc = $this->unackedConnectionInboundBytes;
                $this->unackedConnectionInboundBytes = 0;
                $this->sendWindowUpdate(0, $inc);
            }
        }

        $offset = 0;
        $padLen = 0;
        if (($flags & H2Constants::FLAG_PADDED) !== 0) {
            if ($rawLen < 1) {
                $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Truncated padded DATA frame');
                return;
            }
            $padLen = \ord($payload[0]);
            $offset = 1;
            if ($padLen > $rawLen - $offset) {
                $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Invalid padding length in DATA frame');
                return;
            }
        }

        $data = \substr($payload, $offset, ($rawLen - $offset) - $padLen);
        $endStream = ($flags & H2Constants::FLAG_END_STREAM) !== 0;

        $stream = $this->streams[$streamId] ?? null;
        if ($stream === null) {
            return;
        }
        if ($stream->remoteEnded) {
            $stream->reset(H2Constants::STREAM_CLOSED);
            return;
        }

        if ($rawLen > 0 && !$endStream) {
            $stream->unackedInboundBytes += $rawLen;
            if (!$stream->inboundPaused && $stream->unackedInboundBytes >= 262_144) {
                $inc = $stream->unackedInboundBytes;
                $stream->unackedInboundBytes = 0;
                $this->sendWindowUpdate($streamId, $inc);
            }
        }

        $stream->handleInboundData($data, $endStream);
        $this->checkStreamCleanup($streamId);
    }

    private function handleWindowUpdateFrame(int $streamId, string $payload): void
    {
        if (\strlen($payload) !== 4) {
            $this->protocolError(H2Constants::FRAME_SIZE_ERROR, 'Invalid WINDOW_UPDATE length');
            return;
        }
        /** @var array{1: int} $unpacked */
        $unpacked = \unpack('N', $payload);
        $increment = $unpacked[1] & 0x7fffffff;
        if ($increment === 0) {
            if ($streamId === 0) {
                $this->protocolError(H2Constants::PROTOCOL_ERROR, 'Zero WINDOW_UPDATE increment on stream 0');
            } else {
                $stream = $this->streams[$streamId] ?? null;
                $stream?->reset(H2Constants::PROTOCOL_ERROR);
            }
            return;
        }

        if ($streamId === 0) {
            if ($this->connectionSendWindow + $increment > H2Constants::MAX_FLOW_CONTROL_WINDOW) {
                $this->protocolError(H2Constants::FLOW_CONTROL_ERROR, 'Connection send window overflow');
                return;
            }
            $this->connectionSendWindow += $increment;
            if ($this->connectionSendWindow > 0) {
                foreach ($this->streams as $stream) {
                    if ($stream->sendWindow > 0) {
                        $stream->wakeWindowWaiters();
                    }
                }
            }
            return;
        }

        $stream = $this->streams[$streamId] ?? null;
        if ($stream === null) {
            return;
        }
        if ($stream->sendWindow + $increment > H2Constants::MAX_FLOW_CONTROL_WINDOW) {
            $stream->reset(H2Constants::FLOW_CONTROL_ERROR);
            return;
        }
        $stream->adjustSendWindow($increment);
    }

    private function handlePingFrame(int $flags, int $streamId, string $payload): void
    {
        if ($streamId !== 0) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'PING frame on non-zero stream');
            return;
        }
        if (\strlen($payload) !== 8) {
            $this->protocolError(H2Constants::FRAME_SIZE_ERROR, 'PING payload must be 8 bytes');
            return;
        }
        if (($flags & H2Constants::FLAG_ACK) !== 0) {
            $waiter = $this->pingWaiters[$payload] ?? null;
            if ($waiter !== null) {
                unset($this->pingWaiters[$payload]);
                $waiter->resolve($payload);
            }
            return;
        }
        $this->enqueueFrame(H2Constants::FRAME_PING, H2Constants::FLAG_ACK, 0, $payload);
    }

    private function handleRstStreamFrame(int $streamId, string $payload): void
    {
        if ($streamId === 0) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'RST_STREAM on stream 0');
            return;
        }
        if (\strlen($payload) !== 4) {
            $this->protocolError(H2Constants::FRAME_SIZE_ERROR, 'Invalid RST_STREAM payload length');
            return;
        }
        if ($this->isServer) {
            $now = \microtime(true);
            if ($this->rstWindowStart === 0.0 || ($now - $this->rstWindowStart) >= self::RAPID_RESET_WINDOW_SECS) {
                $this->rstWindowStart = $now;
                $this->rstCountInWindow = 0;
            }
            $this->rstCountInWindow++;
            if ($this->rstCountInWindow > $this->maxRapidResets) {
                $this->sendGoaway(H2Constants::ENHANCE_YOUR_CALM, $this->lastPeerStreamId, 'Rapid reset limit exceeded');
                $this->flushWriteBuffer();
                $this->closeWithError(new RpcError(RpcErrorCode::ResourceExhausted, 'HTTP/2 rapid reset limit exceeded'));
                return;
            }
        }
        /** @var array{1: int} $unpacked */
        $unpacked = \unpack('N', $payload);
        $errorCode = $unpacked[1];
        $stream = $this->streams[$streamId] ?? null;
        if ($stream !== null) {
            unset($this->streams[$streamId]);
            $stream->handleInboundReset($errorCode);
            if ($this->isServer && $this->streams === [] && !$this->closed) {
                $this->resetIdleTimer();
            }
            if ($this->onSettingsChanged !== null) {
                ($this->onSettingsChanged)();
            }
        }
    }

    private function handleGoawayFrame(int $streamId, string $payload): void
    {
        if ($streamId !== 0) {
            $this->protocolError(H2Constants::PROTOCOL_ERROR, 'GOAWAY on non-zero stream');
            return;
        }
        if (\strlen($payload) < 8) {
            $this->protocolError(H2Constants::FRAME_SIZE_ERROR, 'Invalid GOAWAY payload length');
            return;
        }
        /** @var array{lastId: int, err: int} $unpacked */
        $unpacked = \unpack('NlastId/Nerr', \substr($payload, 0, 8));
        $lastStreamId = $unpacked['lastId'] & 0x7fffffff;
        $errorCode = $unpacked['err'];

        $this->goawayReceived = true;

        if (!$this->isServer) {
            foreach ($this->streams as $sid => $stream) {
                if ($sid > $lastStreamId) {
                    unset($this->streams[$sid]);
                    $stream->handleConnectionAbort(
                        new RpcError(RpcErrorCode::Unavailable, "HTTP/2 stream {$sid} refused by GOAWAY (lastStreamId={$lastStreamId}, code={$errorCode})"),
                    );
                }
            }
        }

        if ($this->onGoaway !== null) {
            ($this->onGoaway)($lastStreamId, $errorCode);
        }
    }

    private function protocolError(int $errorCode, string $message): void
    {
        $this->sendGoaway($errorCode, $this->lastPeerStreamId, $message);
        $this->flushWriteBuffer();
        $this->closeWithError(new RpcError(RpcErrorCode::Internal, "HTTP/2 protocol error (0x" . \dechex($errorCode) . "): {$message}"));
    }

    private function closeWithError(\Throwable $err): void
    {
        if ($this->closed) {
            return;
        }
        $this->closed = true;
        $this->cancelPrefaceTimer();
        $this->cancelIdleTimer();

        $loop = EventLoop::current();
        if ($this->readWatcherId !== null) {
            $loop->removeWatcher($this->readWatcherId);
            $this->readWatcherId = null;
        }
        if ($this->writeWatcherId !== null) {
            $loop->removeWatcher($this->writeWatcherId);
            $this->writeWatcherId = null;
        }
        if (\is_resource($this->socket)) {
            $loop->removeAllForStream($this->socket);
            @\fclose($this->socket);
        }

        if (!$this->readyDeferred->isSettled()) {
            $this->readyDeferred->reject($err);
        }

        $pingWaiters = $this->pingWaiters;
        $this->pingWaiters = [];
        foreach ($pingWaiters as $pw) {
            $pw->reject($err);
        }

        $writeWaiters = $this->writeDrainWaiters;
        $this->writeDrainWaiters = [];
        foreach ($writeWaiters as $ww) {
            $ww->reject($err);
        }

        $openStreams = $this->streams;
        $this->streams = [];
        foreach ($openStreams as $stream) {
            $stream->handleConnectionAbort($err);
        }

        if ($this->onClose !== null) {
            ($this->onClose)($this);
        }
    }

    private function cancelPrefaceTimer(): void
    {
        if ($this->prefaceTimerId !== null) {
            EventLoop::current()->cancelTimer($this->prefaceTimerId);
            $this->prefaceTimerId = null;
        }
    }

    private function cancelIdleTimer(): void
    {
        if ($this->idleTimerId !== null) {
            EventLoop::current()->cancelTimer($this->idleTimerId);
            $this->idleTimerId = null;
        }
    }

    private function resetIdleTimer(): void
    {
        if (!$this->isServer || $this->closed || $this->idleTimeoutMs <= 0) {
            return;
        }
        $this->cancelIdleTimer();
        if ($this->streams !== []) {
            return;
        }
        $this->idleTimerId = EventLoop::current()->addTimer($this->idleTimeoutMs / 1000.0, function (): void {
            $this->idleTimerId = null;
            if (!$this->closed && $this->streams === []) {
                $this->close(sendGoaway: true, errorCode: H2Constants::NO_ERROR);
            }
        });
    }
}
