<?php

declare(strict_types=1);

// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`gepheum/skir-client`),
// which has zero third-party dependencies and is compatible with BOTH:
//   - Embedded HTTP/1.1 `Service` (`php -S localhost:8787 start_service.php`)
//   - Standalone HTTP/2 `RpcServer` (`php standalone_server.php`)
//
// Run with:
//   php simple_client.php

require_once __DIR__ . '/vendor/autoload.php';

use SkirClient\SimpleRpcClient;
use Skirout\Service\AddUserRequest;
use Skirout\Service\GetUserRequest;
use Skirout\Service\Methods;
use Skirout\User\Consts;
use Skirout\User\User;

$envUrl = \getenv('SKIR_URL');
$serviceUrl = \is_string($envUrl) && $envUrl !== '' ? $envUrl : 'http://127.0.0.1:8787/myapi';

$client = new SimpleRpcClient(
    serviceUrl: $serviceUrl,
    headers: ['x-client-name' => 'simple-client'],
);

echo "Adding 2 users: John Doe and Tarzan\n";

$client->invokeRemote(
    Methods::addUser(),
    new AddUserRequest(
        user: User::partial(userId: 42, name: 'John Doe'),
    ),
);

$client->invokeRemote(
    Methods::addUser(),
    new AddUserRequest(
        user: Consts::tarzan(),
    ),
);

echo "Done\n";

$foundUser = $client->invokeRemote(
    Methods::getUser(),
    new GetUserRequest(userId: 123),
);

echo "Found user: {$foundUser->user}\n";
