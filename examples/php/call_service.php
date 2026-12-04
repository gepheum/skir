<?php

declare(strict_types=1);

// Sends RPCs to a SkirRPC service.
// See start_service.php for how to start one.
//
// Run with:
//   php call_service.php

require_once __DIR__ . '/vendor/autoload.php';
require_once __DIR__ . '/skirout/service.php';
require_once __DIR__ . '/skirout/user.php';

use SkirClient\ServiceClient;
use Skirout\Service\AddUserRequest;
use Skirout\Service\GetUserRequest;
use Skirout\Service\Methods;
use Skirout\User\Consts;
use Skirout\User\User;

$serviceClient = new ServiceClient('http://localhost:8787/myapi');

echo "\nAbout to add 2 users: John Doe and Tarzan\n";

$serviceClient->invokeRemote(
    Methods::addUser(),
    new AddUserRequest(
        user: User::partial(userId: 42, name: 'John Doe'),
    ),
);

$serviceClient->invokeRemote(
    Methods::addUser(),
    new AddUserRequest(
        user: Consts::tarzan(),
    ),
    ['X-Foo' => 'hi'],
);

echo "Done\n";

$foundUser = $serviceClient->invokeRemote(
    Methods::getUser(),
    new GetUserRequest(userId: 123),
);

echo "Found user: {$foundUser}\n";
