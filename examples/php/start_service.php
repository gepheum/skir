<?php

declare(strict_types=1);

// Starts a SkirRPC service on http://localhost:8787/myapi
//
// Run with:
//   php -S localhost:8787 start_service.php
//
// Run call_service.php to call this service from another process.

require_once __DIR__ . '/vendor/autoload.php';
require_once __DIR__ . '/skirout/service.php';
require_once __DIR__ . '/skirout/user.php';

use SkirClient\Service;
use Skirout\Service\AddUserRequest;
use Skirout\Service\AddUserResponse;
use Skirout\Service\GetUserRequest;
use Skirout\Service\GetUserResponse;
use Skirout\Service\Methods;
use Skirout\User\User;

final class ServiceImpl
{
    /** @var string */
    private readonly string $storageFile;

    public function __construct()
    {
        $this->storageFile = \sys_get_temp_dir() . '/skir_php_example_users.json';
    }

    /**
     * @param array<string, mixed> $reqMeta
     */
    public function getUser(GetUserRequest $request, array $reqMeta): GetUserResponse
    {
        $users = $this->loadUsers();
        $user = $users[$request->userId] ?? null;
        return new GetUserResponse(user: $user);
    }

    /**
     * @param array<string, mixed> $reqMeta
     */
    public function addUser(AddUserRequest $request, array $reqMeta): AddUserResponse
    {
        $user = $request->user;
        if ($user->userId === 0) {
            throw new \InvalidArgumentException('invalid user id');
        }
        $users = $this->loadUsers();
        $users[$user->userId] = $user;
        $this->saveUsers($users);
        return new AddUserResponse();
    }

    /**
     * @return array<int, User>
     */
    private function loadUsers(): array
    {
        if (!\is_file($this->storageFile)) {
            return [];
        }
        $raw = \file_get_contents($this->storageFile);
        if (!\is_string($raw) || $raw === '') {
            return [];
        }
        $list = Serializers_userList()->fromJsonCode($raw);
        $map = [];
        foreach ($list as $u) {
            $map[$u->userId] = $u;
        }
        return $map;
    }

    /**
     * @param array<int, User> $users
     */
    private function saveUsers(array $users): void
    {
        $json = Serializers_userList()->toJsonCode(\array_values($users));
        \file_put_contents($this->storageFile, $json);
    }
}

/**
 * @return \SkirClient\Serializer<list<User>>
 */
function Serializers_userList(): \SkirClient\Serializer
{
    return \SkirClient\Serializers::array(User::serializer());
}

$serviceImpl = new ServiceImpl();

/** @var Service<array<string, mixed>> $skirService */
$skirService = new Service();
$skirService->addMethod(
    Methods::addUser(),
    static fn(AddUserRequest $req, array $meta): AddUserResponse => $serviceImpl->addUser($req, $meta),
);
$skirService->addMethod(
    Methods::getUser(),
    static fn(GetUserRequest $req, array $meta): GetUserResponse => $serviceImpl->getUser($req, $meta),
);

if (\PHP_SAPI === 'cli-server') {
    $uri = $_SERVER['REQUEST_URI'] ?? '/';
    $path = \is_string($uri) ? ((string) \parse_url($uri, \PHP_URL_PATH)) : '/';
    if ($path === '' || $path === '/') {
        \header('Content-Type: text/plain; charset=utf-8');
        echo 'Hello, World!';
        return;
    }
    if ($path === '/myapi') {
        $method = $_SERVER['REQUEST_METHOD'] ?? 'GET';
        if ($method === 'POST') {
            $rawBody = \file_get_contents('php://input');
            $reqBody = \is_string($rawBody) ? $rawBody : '';
        } else {
            $qs = $_SERVER['QUERY_STRING'] ?? '';
            $reqBody = \is_string($qs) ? \urldecode($qs) : '';
        }
        $rawResponse = $skirService->handleRequest($reqBody, $_SERVER);
        \http_response_code($rawResponse->statusCode);
        \header('Content-Type: ' . $rawResponse->contentType);
        echo $rawResponse->data;
        return;
    }
    \http_response_code(404);
    echo 'Not Found';
}
