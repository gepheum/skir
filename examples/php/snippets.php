<?php

declare(strict_types=1);

// Code snippets showing how to use PHP-generated data classes.
//
// Run with:
//   php snippets.php

require_once __DIR__ . '/vendor/autoload.php';

use SkirClient\ByteString;
use SkirClient\Serializers;
use SkirClient\Timestamp;
use SkirClient\TypeDescriptor;
use Skirout\User\Consts;
use Skirout\User\SubscriptionStatus;
use Skirout\User\SubscriptionStatus_Kind;
use Skirout\User\SubscriptionStatus_Trial;
use Skirout\User\User;
use Skirout\User\User_Pet;
use Skirout\User\UserRegistry;

function assertTrue(bool $condition, string $message = 'Assertion failed'): void
{
    if (!$condition) {
        throw new \RuntimeException($message);
    }
}

function runSnippets(): void
{
    // =========================================================================
    // STRUCT CLASSES
    // =========================================================================
    //
    // For every struct S in the .skir file, skir generates a deeply immutable
    // class 'S' with readonly properties.
    //
    // By default, calling `new User(...)` requires ALL fields of the struct to be
    // specified (enforced at both static analysis time by PHPStan and runtime).

    $john = new User(
        userId: 42,
        name: 'John Doe',
        quote: 'Coffee is just a socially acceptable form of rage.',
        pets: [
            new User_Pet(
                name: 'Dumbo',
                heightInMeters: 1.0,
                picture: '🐘',
            ),
        ],
        subscriptionStatus: SubscriptionStatus::caseFree(),
        // foo: 'bar',
        // ^ Does not typecheck: 'foo' is not a field of User
    );

    assertTrue($john->name === 'John Doe');

    // With 'User::partial(...)', you don't need to specify all the fields of
    // the struct. Missing fields are initialized to their default values.
    $jane = User::partial(
        userId: 43,
        name: 'Jane Doe',
    );

    assertTrue($jane->quote === '');
    assertTrue($jane->pets === []);

    // 'User::default()' returns a singleton holding the default instance of User.
    assertTrue(User::default() == User::partial());

    // Use '$user->replace(...)' to create a modified copy of an immutable struct
    // while keeping unspecified fields unchanged.
    $evilJane = $jane->replace(
        name: 'Evil Jane',
        quote: 'I am Evil Jane.',
    );
    assertTrue($evilJane->userId === 43);
    assertTrue($evilJane->name === 'Evil Jane');
    assertTrue($evilJane->quote === 'I am Evil Jane.');

    // =========================================================================
    // ENUM CLASSES
    // =========================================================================

    $johnStatus = SubscriptionStatus::caseFree();
    $janeStatus = SubscriptionStatus::casePremium();
    $jolyStatus = SubscriptionStatus::caseUnknown();

    // Pass the wrapped payload to case*(...) for wrapper variants.
    $trialStart = Timestamp::fromUnixSeconds(1_744_974_198);
    $roniStatus = SubscriptionStatus::caseTrial(
        new SubscriptionStatus_Trial(
            startTime: $trialStart,
        ),
    );

    // If the wrapped value is a struct, you can use create*(...) instead of
    // case*(new Struct(...)).
    assertTrue(
        $roniStatus == SubscriptionStatus::createTrial(
            startTime: $trialStart,
        ),
    );

    // =========================================================================
    // CONDITIONS ON ENUMS
    // =========================================================================

    // Check which variant the enum holds via '$status->kind' or 'is*()':
    assertTrue($johnStatus->kind === SubscriptionStatus_Kind::Free);
    assertTrue($johnStatus->isFree());
    assertTrue($janeStatus->isPremium());
    assertTrue($jolyStatus->isUnknown());
    assertTrue($roniStatus->kind === SubscriptionStatus_Kind::Trial);
    assertTrue($roniStatus->asTrial()->startTime->equals($trialStart));

    // Exhaustive pattern matching on the generated native PHP enum `SubscriptionStatus_Kind`.
    // PHPStan reports a static analysis error if any variant case is omitted.
    $getSubscriptionInfoText = static fn(SubscriptionStatus $status): string => match ($status->kind) {
        SubscriptionStatus_Kind::Unknown => 'Unknown subscription status',
        SubscriptionStatus_Kind::Free => 'Free user',
        SubscriptionStatus_Kind::Premium => 'Premium user',
        SubscriptionStatus_Kind::Trial => 'On trial since ' . $status->asTrial()->startTime,
    };

    assertTrue($getSubscriptionInfoText($johnStatus) === 'Free user');
    assertTrue($getSubscriptionInfoText($janeStatus) === 'Premium user');
    assertTrue($getSubscriptionInfoText($jolyStatus) === 'Unknown subscription status');
    assertTrue(\str_starts_with($getSubscriptionInfoText($roniStatus), 'On trial since '));

    // =========================================================================
    // SERIALIZATION & DESERIALIZATION
    // =========================================================================

    $serializer = User::serializer();

    // Serialize '$john' to dense JSON.
    $johnDenseJson = $serializer->toJson($john);

    // With dense JSON, structs are encoded as JSON arrays.
    assertTrue(\is_array($johnDenseJson));

    // toJsonCode returns a string containing the JSON code.
    $johnDenseJsonCode = $serializer->toJsonCode($john);
    assertTrue(\str_starts_with($johnDenseJsonCode, '['));

    // Serialize '$john' to readable JSON.
    echo $serializer->toJsonCode($john, readable: true) . "\n";

    // Use fromJson, fromJsonCode, and fromBytes to deserialize.
    assertTrue($john == $serializer->fromJson($johnDenseJson));
    assertTrue($john == $serializer->fromJsonCode($johnDenseJsonCode));

    // Also works with readable JSON.
    assertTrue(
        $john == $serializer->fromJsonCode(
            $serializer->toJsonCode($john, readable: true),
        ),
    );

    // Also works with binary format.
    $johnBytes = $serializer->toBytes($john);
    assertTrue($john == $serializer->fromBytes($johnBytes));

    // =========================================================================
    // PRIMITIVE & COMPOSITE SERIALIZERS
    // =========================================================================

    assertTrue(Serializers::bool()->toJson(true) === 1);
    assertTrue(Serializers::int32()->toJson(3) === 3);
    assertTrue(Serializers::int64()->toJson(9_223_372_036_854_775_807) === '9223372036854775807');
    assertTrue(Serializers::hash64()->toJson('18446744073709551615') === '18446744073709551615');
    assertTrue(Serializers::timestamp()->toJson(Timestamp::fromUnixSeconds(1_743_682_787)) === 1_743_682_787_000);
    assertTrue(\abs(Serializers::float32()->toJson(3.14) - 3.14) < 1e-5);
    assertTrue(Serializers::float64()->toJson(3.14) === 3.14);
    assertTrue(Serializers::string()->toJson('Foo') === 'Foo');
    assertTrue(Serializers::bytes()->toJson(ByteString::fromBytes("\x01\x02\x03")) === 'AQID');

    assertTrue(Serializers::optional(Serializers::string())->toJson('foo') === 'foo');
    assertTrue(Serializers::optional(Serializers::string())->toJson(null) === null);
    assertTrue(Serializers::array(Serializers::bool())->toJson([true, false]) === [1, 0]);

    // =========================================================================
    // KEYED ARRAYS
    // =========================================================================

    $userRegistry = new UserRegistry(users: [$john, $jane, $evilJane]);

    // searchUsers() returns the user with the given key (specified in the .skir
    // file). In this example, the key is the user id.
    // The first lookup runs in O(N) time, and the following lookups run in O(1)
    // time.
    assertTrue($userRegistry->searchUsers(42) === $john);
    assertTrue($userRegistry->searchUsers(100) === null);

    // If multiple elements have the same key, the search method returns the last
    // one. Duplicates are allowed but generally discouraged.
    assertTrue($userRegistry->searchUsers(43) === $evilJane);

    // =========================================================================
    // CONSTANTS & REFLECTION
    // =========================================================================

    $tarzan = Consts::tarzan();
    assertTrue($tarzan->name === 'Tarzan');
    echo $tarzan . "\n";

    $userTypeDescriptor = User::serializer()->typeDescriptor();
    echo $userTypeDescriptor->asJsonCode() . "\n";

    // A TypeDescriptor can be serialized and deserialized.
    assertTrue(
        $userTypeDescriptor == TypeDescriptor::fromJsonCode(
            $userTypeDescriptor->asJsonCode(),
        ),
    );
}

runSnippets();
