<?php

declare(strict_types=1);

use PHPUnit\Framework\TestCase;
use SkirClient\Headers;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\SimpleRpcClient;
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
use SkirRpc\ServingStatus;
use SkirRpc\StreamingRpcClient;

final class RpcTest extends TestCase
{
    /** @var resource|null */
    private $serverProc = null;

    /** @var array<int, resource> */
    private array $pipes = [];

    private string $serviceUrl = '';

    protected function setUp(): void
    {
        $serverScript = \dirname(__DIR__) . '/standalone_server.php';
        $pipes = [];
        $proc = \proc_open(
            [\PHP_BINARY, $serverScript, '--port=0', '--quiet', '--ready-line'],
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
        );
        self::assertIsResource($proc, 'Failed to start standalone_server.php');
        $this->serverProc = $proc;
        $this->pipes = $pipes;

        $ready = \fgets($pipes[1]);
        self::assertIsString($ready, 'Server exited before printing READY line');
        self::assertStringStartsWith('READY ', $ready);
        $this->serviceUrl = \trim(\substr($ready, 6));
    }

    protected function tearDown(): void
    {
        foreach ($this->pipes as $pipe) {
            if (\is_resource($pipe)) {
                \fclose($pipe);
            }
        }
        $this->pipes = [];
        if (\is_resource($this->serverProc)) {
            \proc_terminate($this->serverProc);
            \proc_close($this->serverProc);
            $this->serverProc = null;
        }
    }

    public function testHealthCheckUnaryStreamingErrorsAndSimpleClient(): void
    {
        $client = new StreamingRpcClient(
            target: $this->serviceUrl,
            headers: ['x-client-name' => 'php-test-client'],
            requestCompression: 'gzip',
            defaultTimeoutSecs: 5.0,
        );

        try {
            // 1. Built-in health check (RPC + HTTP /healthz)
            self::assertSame(ServingStatus::Serving, $client->checkHealth('users'));
            self::assertSame(ServingStatus::Serving, $client->checkHealth(''));
            $httpHealth = \file_get_contents($this->serviceUrl . '/healthz?service=users');
            self::assertSame('SERVING', $httpHealth);

            // 2. Unary AddUser & GetUser with headers and trailers
            $handledBy = null;
            $totalUsers = null;
            $client->invokeRemote(
                Methods::addUser(),
                new AddUserRequest(user: Consts::tarzan()),
                new CallOptions(
                    onHeaders: static function (Headers $h) use (&$handledBy): void {
                        $handledBy = $h->get('x-handled-by');
                    },
                    onTrailers: static function (Headers $t) use (&$totalUsers): void {
                        $totalUsers = $t->get('x-total-users');
                    },
                ),
            );
            self::assertSame('rpc-server', $handledBy);
            self::assertSame('1', $totalUsers);

            $fetched = $client->invokeRemote(
                Methods::getUser(),
                new GetUserRequest(userId: 123),
            );
            self::assertNotNull($fetched->user);
            self::assertSame('Tarzan', $fetched->user->name);

            $missing = $client->invokeRemote(
                Methods::getUser(),
                new GetUserRequest(userId: 999),
            );
            self::assertNull($missing->user);

            // 3. Structured RpcError with InvalidUserDetail JSON (bad user_id and empty name)
            try {
                $client->invokeRemote(
                    Methods::addUser(),
                    new AddUserRequest(user: User::partial(userId: 0, name: 'Bad')),
                );
                self::fail('Expected InvalidArgument RpcError');
            } catch (RpcError $err) {
                self::assertSame(RpcErrorCode::InvalidArgument, $err->errorCode);
                self::assertNotSame('', $err->detail);
                $detail = InvalidUserDetail::serializer()->fromJsonCode($err->detail);
                self::assertSame('user_id', $detail->field);
            }

            try {
                $client->invokeRemote(
                    Methods::addUser(),
                    new AddUserRequest(user: User::partial(userId: 5, name: '   ')),
                );
                self::fail('Expected InvalidArgument RpcError for blank name');
            } catch (RpcError $err) {
                self::assertSame(RpcErrorCode::InvalidArgument, $err->errorCode);
                self::assertNotSame('', $err->detail);
                $detail = InvalidUserDetail::serializer()->fromJsonCode($err->detail);
                self::assertSame('name', $detail->field);
            }

            // 4. Request-streaming BatchAddUsers (iterable + openStream)
            $summary1 = $client->invokeRemote(
                Methods::batchAddUsers(),
                [
                    User::partial(userId: 10, name: 'Jane'),
                    User::partial(userId: 11, name: 'Porter'),
                ],
            );
            self::assertSame(2, $summary1->addedCount);
            self::assertSame([10, 11], $summary1->userIds);

            $upload = $client->openStream(Methods::batchAddUsers());
            $upload->write(User::partial(userId: 12, name: 'Kala'));
            $upload->write(User::partial(userId: 13, name: 'Terk'));
            $upload->end();
            $summary2 = $upload->response();
            self::assertSame(2, $summary2->addedCount);
            self::assertSame([12, 13], $summary2->userIds);

            // 5. Response-streaming WatchUsers (live event + break cancellation)
            $watchCall = $client->invokeRemote(
                Methods::watchUsers(),
                new WatchUsersRequest(includeExisting: false),
            );
            self::assertSame('live', $watchCall->headers()->get('x-stream-mode'));

            EventLoop::current()->spawn(static function () use ($client): void {
                $client->invokeRemote(
                    Methods::addUser(),
                    new AddUserRequest(user: User::partial(userId: 99, name: 'Tantor')),
                );
            });

            $received = null;
            foreach ($watchCall as $event) {
                $received = $event;
                break;
            }
            self::assertNotNull($received);
            self::assertSame(99, $received->user->userId);
            self::assertSame('Tantor', $received->user->name);

            // 6. Full-duplex bidirectional streaming SupportChat
            $chat = $client->openStream(Methods::supportChat());
            $welcome = $chat->receiveNext();
            self::assertNotNull($welcome);
            self::assertSame('bot', $welcome->sender);
            self::assertStringContainsString('php-test-client', $welcome->text);

            $chat->write(new ChatMessage(sender: 'alice', text: 'Hello PHP'));
            $reply = $chat->receiveNext();
            self::assertNotNull($reply);
            self::assertSame('bot', $reply->sender);
            self::assertStringContainsString('Echo to alice: "Hello PHP"', $reply->text);

            $chat->end();
            self::assertNull($chat->receiveNext());
        } finally {
            $client->close();
        }

        // 7. HTTP/1.1 SimpleRpcClient against the same standalone RpcServer
        $simple = new SimpleRpcClient(
            serviceUrl: $this->serviceUrl,
            headers: ['x-client-name' => 'simple-test'],
        );
        $simple->invokeRemote(
            Methods::addUser(),
            new AddUserRequest(user: User::partial(userId: 42, name: 'John Doe')),
        );
        $got = $simple->invokeRemote(
            Methods::getUser(),
            new GetUserRequest(userId: 42),
        );
        self::assertNotNull($got->user);
        self::assertSame('John Doe', $got->user->name);
    }
}
