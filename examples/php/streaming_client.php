<?php

declare(strict_types=1);

// PHP HTTP/2 SkirRPC client (`StreamingRpcClient` from `gepheum/skir-rpc`).
//
// Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
//   php standalone_server.php
//
// Then run:
//   php streaming_client.php

require_once __DIR__ . '/vendor/autoload.php';

use SkirClient\Headers;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use Skirout\Service\AddUserRequest;
use Skirout\Service\ChatMessage;
use Skirout\Service\GetUserRequest;
use Skirout\Service\InvalidUserDetail;
use Skirout\Service\Methods;
use Skirout\Service\WatchUsersRequest;
use Skirout\User\Consts;
use Skirout\User\User;
use SkirRpc\CallOptions;
use SkirRpc\Internal\EventLoop;
use SkirRpc\StreamingRpcClient;

$envUrl = \getenv('SKIR_URL');
$serviceUrl = \is_string($envUrl) && $envUrl !== '' ? $envUrl : 'http://127.0.0.1:8787/myapi';

$client = new StreamingRpcClient(
    target: $serviceUrl,
    headers: ['x-client-name' => 'php-h2-client'],
    requestCompression: 'gzip',
    defaultTimeoutSecs: 5.0,
);

try {
    // 1. Built-in health check
    $health = $client->checkHealth('users');
    echo "1. Health status of 'users': {$health->value}\n";

    // 2. Unary RPCs with response headers & trailers
    $totalUsersTrailer = '?';
    $client->invokeRemote(
        Methods::addUser(),
        new AddUserRequest(user: Consts::tarzan()),
        new CallOptions(
            onHeaders: static function (Headers $headers): void {
                $handledBy = $headers->get('x-handled-by') ?? '?';
                echo "2. AddUser handled by: {$handledBy}\n";
            },
            onTrailers: static function (Headers $trailers) use (&$totalUsersTrailer): void {
                $totalUsersTrailer = $trailers->get('x-total-users') ?? '?';
            },
        ),
    );

    $fetched = $client->invokeRemote(
        Methods::getUser(),
        new GetUserRequest(userId: Consts::tarzan()->userId),
    );
    $fetchedName = $fetched->user !== null ? $fetched->user->name : 'null';
    echo "   Retrieved user: {$fetchedName} (total users trailer: {$totalUsersTrailer})\n";

    // 3. Structured `RpcError` with JSON detail payload
    try {
        $client->invokeRemote(
            Methods::addUser(),
            new AddUserRequest(user: User::partial(userId: 0, name: 'Invalid')),
        );
    } catch (RpcError $err) {
        if ($err->errorCode === RpcErrorCode::InvalidArgument) {
            $detail = $err->detail !== ''
                ? InvalidUserDetail::serializer()->fromJsonCode($err->detail)
                : null;
            $field = $detail !== null ? $detail->field : 'null';
            $reason = $detail !== null ? $detail->reason : 'null';
            echo "3. Caught expected {$err->errorCode->value}: \"{$err->getMessage()}\" -> "
                . "detail: field='{$field}', reason='{$reason}'\n";
        } else {
            throw $err;
        }
    }

    // 4. Request-streaming RPC (`BatchAddUsers`)
    // Option A: pass an array or Generator directly to `invokeRemote`
    $summary1 = $client->invokeRemote(
        Methods::batchAddUsers(),
        [
            User::partial(userId: 10, name: 'Jane Porter'),
            User::partial(userId: 11, name: 'Professor Porter'),
        ],
    );
    echo '4a. BatchAddUsers (iterable): added ' . $summary1->addedCount
        . ' users (' . \implode(', ', $summary1->userIds) . ")\n";

    // Option B: push messages imperatively with `openStream`
    $upload = $client->openStream(Methods::batchAddUsers());
    $upload->write(User::partial(userId: 12, name: 'Kala'));
    $upload->write(User::partial(userId: 13, name: 'Terk'));
    $upload->end();
    $summary2 = $upload->response();
    echo '4b. BatchAddUsers (openStream): added ' . $summary2->addedCount
        . ' users (' . \implode(', ', $summary2->userIds) . ")\n";

    // 5. Response-streaming RPC (`WatchUsers`)
    $watchCall = $client->invokeRemote(
        Methods::watchUsers(),
        new WatchUsersRequest(includeExisting: false),
    );
    $watchCall->headers();

    EventLoop::current()->spawn(static function () use ($client): void {
        $client->invokeRemote(
            Methods::addUser(),
            new AddUserRequest(user: User::partial(userId: 99, name: 'Tantor')),
        );
    });

    foreach ($watchCall as $event) {
        echo "5. WatchUsers live event: user #{$event->user->userId} "
            . "({$event->user->name}) added at {$event->addedAt}\n";
        // Breaking out of foreach automatically sends HTTP/2 RST_STREAM(CANCEL)!
        break;
    }

    // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
    $chat = $client->openStream(Methods::supportChat());
    $welcome = $chat->receiveNext();
    if ($welcome !== null) {
        echo "6. SupportChat [{$welcome->sender}]: {$welcome->text}\n";
    }
    foreach (['Hi there!', 'Are my users saved?'] as $text) {
        $chat->write(new ChatMessage(sender: 'alice', text: $text));
        $reply = $chat->receiveNext();
        if ($reply !== null) {
            echo "6. SupportChat [{$reply->sender}]: {$reply->text}\n";
        }
    }
    $chat->end();
    $chat->receiveNext();
} finally {
    $client->close();
}
