<?php

declare(strict_types=1);

// Standalone HTTP/2 + HTTP/1.1 SkirRPC server (`RpcServer` from `gepheum/skir-rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
//
// Run with:
//   php standalone_server.php
//
// Then in another terminal try either:
//   php streaming_client.php  # `StreamingRpcClient` (HTTP/2, all 4 modes)
//   php simple_client.php     # `SimpleRpcClient` (HTTP/1.1 unary client)

require_once __DIR__ . '/vendor/autoload.php';

use SkirClient\Headers;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\Timestamp;
use Skirout\Service\AddUserRequest;
use Skirout\Service\AddUserResponse;
use Skirout\Service\BatchAddUsersSummary;
use Skirout\Service\ChatMessage;
use Skirout\Service\GetUserRequest;
use Skirout\Service\GetUserResponse;
use Skirout\Service\InvalidUserDetail;
use Skirout\Service\Methods;
use Skirout\Service\UserAddedEvent;
use Skirout\Service\WatchUsersRequest;
use Skirout\User\User;
use SkirRpc\Internal\EventLoop;
use SkirRpc\RpcServer;
use SkirRpc\ServerCallContext;
use SkirRpc\ServerInterceptCall;
use SkirRpc\ServerStreamWriter;
use SkirRpc\ServingStatus;

use function SkirRpc\usingStreamWriter;

final readonly class AuthContext
{
    public function __construct(
        public string $callerName,
    ) {}
}

/**
 * Builds a configured SkirRPC `RpcServer` with unary and streaming handlers.
 *
 * @return RpcServer<AuthContext>
 */
function createUserRpcServer(bool $quiet = false): RpcServer
{
    /** @var array<int, User> $users */
    $users = [];
    /** @var array<int, \Closure(UserAddedEvent): void> $watchers */
    $watchers = [];
    $nextWatcherId = 1;

    $storeUser = static function (User $user) use (&$users, &$watchers): void {
        if ($user->userId <= 0) {
            throw new RpcError(
                RpcErrorCode::InvalidArgument,
                "Invalid user_id: {$user->userId}",
                detail: InvalidUserDetail::serializer()->toJsonCode(
                    new InvalidUserDetail(
                        field: 'user_id',
                        reason: 'user_id must be a positive integer',
                    ),
                ),
            );
        }
        if (\trim($user->name) === '') {
            throw new RpcError(
                RpcErrorCode::InvalidArgument,
                'User name must not be empty',
                detail: InvalidUserDetail::serializer()->toJsonCode(
                    new InvalidUserDetail(
                        field: 'name',
                        reason: 'name must not be empty',
                    ),
                ),
            );
        }

        $users[$user->userId] = $user;
        $event = new UserAddedEvent(
            user: $user,
            addedAt: Timestamp::now(),
        );
        foreach ($watchers as $notify) {
            $notify($event);
        }
    };

    /** @var RpcServer<AuthContext> $server */
    $server = new RpcServer(
        basePath: '/myapi',
        responseCompression: 'gzip',
        authExtractor: static function (Headers $headers): AuthContext {
            return new AuthContext(
                callerName: $headers->get('x-client-name') ?? 'anonymous',
            );
        },
    );

    if (!$quiet) {
        $server->use(static function (ServerInterceptCall $call, \Closure $next): \Generator {
            $start = \hrtime(true);
            try {
                yield from $next($call->requests);
            } finally {
                $elapsedMs = (\hrtime(true) - $start) / 1_000_000.0;
                $caller = $call->context->auth->callerName;
                echo \sprintf(
                    "[%s] %s from '%s' finished in %.1fms\n",
                    $call->context->protocol,
                    $call->context->method->name,
                    $caller,
                    $elapsedMs,
                );
            }
        });
    }

    // Report service-specific health (`checkHealth('users')`, `/myapi/healthz?service=users`).
    $server->setHealthStatus('users', ServingStatus::Serving);

    // 1. Unary: AddUser
    $server->addMethod(
        Methods::addUser(),
        static function (AddUserRequest $req, ServerCallContext $ctx) use ($storeUser, &$users): AddUserResponse {
            $storeUser($req->user);
            $ctx->responseHeaders->set('x-handled-by', 'rpc-server');
            $ctx->responseTrailers->set('x-total-users', (string) \count($users));
            return AddUserResponse::default();
        },
    );

    // 2. Unary: GetUser
    $server->addMethod(
        Methods::getUser(),
        static function (GetUserRequest $req, ServerCallContext $ctx) use (&$users): GetUserResponse {
            $ctx->responseHeaders->set('x-handled-by', 'rpc-server');
            $found = $users[$req->userId] ?? null;
            return new GetUserResponse(user: $found);
        },
    );

    // 3. Response-streaming (push-writer style): WatchUsers
    $server->addMethod(
        Methods::watchUsers(),
        usingStreamWriter(
            static function (
                WatchUsersRequest $req,
                ServerStreamWriter $writer,
                ServerCallContext $ctx,
            ) use (&$users, &$watchers, &$nextWatcherId): void {
                $ctx->responseHeaders->set('x-stream-mode', 'live');
                $ctx->flushResponseHeaders();

                if ($req->includeExisting) {
                    foreach ($users as $existing) {
                        $writer->write(new UserAddedEvent(
                            user: $existing,
                            addedAt: Timestamp::now(),
                        ));
                    }
                }

                /** @var list<UserAddedEvent> $pending */
                $pending = [];
                $watcherId = $nextWatcherId++;
                $watchers[$watcherId] = static function (UserAddedEvent $event) use (&$pending): void {
                    $pending[] = $event;
                };

                try {
                    while (!$ctx->isCancelled()) {
                        while ($pending !== []) {
                            $event = \array_shift($pending);
                            $writer->write($event);
                        }
                        EventLoop::current()->sleep(0.01);
                    }
                } finally {
                    unset($watchers[$watcherId]);
                }
            },
        ),
    );

    // 4. Request-streaming: BatchAddUsers
    $server->addMethod(
        Methods::batchAddUsers(),
        static function (iterable $requests, ServerCallContext $ctx) use ($storeUser, &$users): BatchAddUsersSummary {
            /** @var list<int> $addedIds */
            $addedIds = [];
            foreach ($requests as $user) {
                $storeUser($user);
                $addedIds[] = $user->userId;
            }
            $ctx->responseTrailers->set('x-total-users', (string) \count($users));
            return new BatchAddUsersSummary(
                addedCount: \count($addedIds),
                userIds: $addedIds,
            );
        },
    );

    // 5. Full-duplex bidirectional streaming: SupportChat
    $server->addMethod(
        Methods::supportChat(),
        static function (iterable $messages, ServerCallContext $ctx) use (&$users): \Generator {
            $caller = $ctx->auth->callerName;
            yield new ChatMessage(
                sender: 'bot',
                text: "Welcome {$caller}! How can I help?",
            );
            foreach ($messages as $incoming) {
                $knownUsers = \count($users);
                yield new ChatMessage(
                    sender: 'bot',
                    text: "Echo to {$incoming->sender}: \"{$incoming->text}\" (currently {$knownUsers} users stored)",
                );
            }
        },
    );

    return $server;
}

$scriptPath = isset($_SERVER['SCRIPT_FILENAME']) && \is_string($_SERVER['SCRIPT_FILENAME'])
    ? \realpath($_SERVER['SCRIPT_FILENAME'])
    : false;

if (\PHP_SAPI === 'cli' && $scriptPath === __FILE__) {
    $port = 8787;
    $quiet = false;
    $readyLine = false;
    $argvList = $_SERVER['argv'] ?? [];
    if (\is_array($argvList)) {
        foreach (\array_slice($argvList, 1) as $arg) {
            if (!\is_string($arg)) {
                continue;
            }
            if (\str_starts_with($arg, '--port=')) {
                $port = (int) \substr($arg, 7);
            } elseif ($arg === '--quiet') {
                $quiet = true;
            } elseif ($arg === '--ready-line') {
                $readyLine = true;
            }
        }
    }

    $server = createUserRpcServer(quiet: $quiet);
    $address = $server->listen(port: $port, host: '127.0.0.1');

    if ($readyLine) {
        echo "READY {$address->url}\n";
        \fflush(\STDOUT);
    } else {
        echo "SkirRPC standalone server listening at {$address->url}\n";
        echo "  - Skir Studio:  {$address->url}?studio\n";
        echo "  - Method list:  {$address->url}?list\n";
        echo "  - Health probe: {$address->url}/healthz?service=users\n";
    }

    $server->serve();
}
