<?php

declare(strict_types=1);

namespace SkirRpc;

/**
 * Bound listening address returned by {@see RpcServer::listen()}.
 */
final readonly class BoundServerAddress
{
    /**
     * @param 'http'|'https' $protocol
     * @param string $url Full base URL suitable for passing directly to `new StreamingRpcClient($address->url)` or `new SimpleRpcClient($address->url)`.
     */
    public function __construct(
        public string $host,
        public int $port,
        public string $basePath,
        public string $protocol,
        public string $url,
    ) {}
}
