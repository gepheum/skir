<?php

declare(strict_types=1);

namespace SkirE2eTests;

use PHPUnit\Framework\TestCase;
use SkirClient\ByteString;
use SkirClient\Service;
use SkirClient\Timestamp;
use Skirout\Constants\Consts as ConstantsConsts;
use Skirout\Enums\EmptyEnum;
use Skirout\Enums\EnumWithStructField;
use Skirout\Enums\EnumWithStructField_Kind;
use Skirout\Enums\JsonValue;
use Skirout\Enums\JsonValue_Pair;
use Skirout\Enums\Weekday;
use Skirout\Enums\Weekday_Kind;
use Skirout\External\Gepheum\SkirFantasyGameExample\FantasyGame\Quest;
use Skirout\FullName\FullName;
use Skirout\Methods\Methods;
use Skirout\QuestCollection\QuestCollection;
use Skirout\Structs\Color;
use Skirout\Structs\Foo_Bar;
use Skirout\Structs\Item;
use Skirout\Structs\Item_User;
use Skirout\Structs\Items;
use Skirout\Structs\NameCollision;
use Skirout\Structs\Point;
use Skirout\Structs\RecA;
use Skirout\Structs\RecB;
use Skirout\Structs\Triangle;
use Skirout\Structs\True_;

final class SkiroutTest extends TestCase
{
    public function testFullName(): void
    {
        $fullName = new FullName(firstName: 'Tyler', lastName: 'Fibonacci');
        $this->assertSame('Tyler', $fullName->firstName);
        $this->assertSame('Fibonacci', $fullName->lastName);
        $this->assertSame('["Tyler","Fibonacci"]', FullName::serializer()->toJsonCode($fullName));
    }

    public function testPartialFullName(): void
    {
        $fullName = FullName::partial(firstName: 'Tyler');
        $this->assertSame('Tyler', $fullName->firstName);
        $this->assertSame('', $fullName->lastName);
        $this->assertSame('["Tyler"]', FullName::serializer()->toJsonCode($fullName));
    }

    public function testFullNameReplace(): void
    {
        $fullName = new FullName(firstName: 'Tyler', lastName: 'Smith');
        $updated = $fullName->replace(lastName: 'Fibonacci');
        $this->assertSame('Tyler', $updated->firstName);
        $this->assertSame('Fibonacci', $updated->lastName);
    }

    public function testRecursiveStructs(): void
    {
        $recA = RecA::partial(b: RecB::partial(a: RecA::default()));
        $this->assertSame(RecA::default(), $recA->a);
        $this->assertEquals(RecA::default(), $recA->b->a);
        $roundTrip = RecA::serializer()->fromBytes(RecA::serializer()->toBytes($recA));
        $this->assertEquals($recA, $roundTrip);
    }

    public function testNestedStruct(): void
    {
        $bar = Foo_Bar::partial(bar: 'Bar');
        $this->assertNull($bar->foos);
        $this->assertSame('Bar', $bar->bar);
    }

    public function testDeserializeUnknownOnEmptyEnum(): void
    {
        $this->assertSame(EmptyEnum::caseUnknown(), EmptyEnum::serializer()->fromJsonCode('"UNKNOWN"'));
    }

    public function testTriangleDefault(): void
    {
        $this->assertSame(Color::default(), Triangle::default()->color);
        $this->assertSame([], Triangle::default()->points);
    }

    public function testStructWithNameConflicts(): void
    {
        $t = True_::partial(self_: []);
        $this->assertSame([], $t->self_);
    }

    public function testKeyedArrays(): void
    {
        $item1 = new Item(
            bool_: false,
            string_: 'one',
            int32: 10,
            int64: 100,
            user: new Item_User(id: 'u1'),
            weekday: Weekday::caseMonday(),
            bytes: ByteString::fromHex('0102'),
            timestamp: Timestamp::fromUnixMillis(1000),
        );
        $item2 = new Item(
            bool_: true,
            string_: 'two',
            int32: 20,
            int64: 200,
            user: new Item_User(id: 'u2'),
            weekday: Weekday::caseTuesday(),
            bytes: ByteString::fromHex('0304'),
            timestamp: Timestamp::fromUnixMillis(2000),
        );
        $item2Dup = $item2->replace(string_: 'two-dup');
        $arr = [$item1, $item2, $item2Dup];

        $items = new Items(
            arrayWithBoolKey: $arr,
            arrayWithStringKey: $arr,
            arrayWithInt32Key: $arr,
            arrayWithInt64Key: $arr,
            arrayWithWrapperKey: $arr,
            arrayWithEnumKey: $arr,
            arrayWithBytesKey: $arr,
            arrayWithTimestampKey: $arr,
        );
        $itemsCopy = Items::serializer()->fromBytes(Items::serializer()->toBytes($items));

        $this->assertSame($arr, $items->arrayWithEnumKey);
        $this->assertSame($item1, $items->searchArrayWithBoolKey(false));
        $this->assertSame($item2Dup, $items->searchArrayWithBoolKey(true));
        $this->assertSame($item1, $items->searchArrayWithStringKey('one'));
        $this->assertNull($items->searchArrayWithStringKey('missing'));
        $this->assertSame($item2Dup, $items->searchArrayWithInt32Key(20));
        $this->assertNull($items->searchArrayWithInt32Key(99));
        $this->assertSame($item2Dup, $items->searchArrayWithInt64Key(200));
        $this->assertSame($item2Dup, $items->searchArrayWithWrapperKey('u2'));
        $this->assertNull($items->searchArrayWithWrapperKey('u9'));
        $this->assertSame($item2Dup, $items->searchArrayWithEnumKey(Weekday_Kind::Tuesday));
        $this->assertNull($items->searchArrayWithEnumKey(Weekday_Kind::Wednesday));
        $this->assertSame($item1, $items->searchArrayWithBytesKey(ByteString::fromHex('0102')));
        $this->assertNull($items->searchArrayWithBytesKey(ByteString::fromHex('ffff')));
        $this->assertSame($item2Dup, $items->searchArrayWithTimestampKey(Timestamp::fromUnixMillis(2000)));
        $this->assertNull($items->searchArrayWithTimestampKey(Timestamp::fromUnixMillis(9999)));

        // Calling search*() must not affect struct value equality (`==`)
        $this->assertEquals($itemsCopy, $items);
        $this->assertNull(Items::default()->searchArrayWithStringKey('one'));
    }

    public function testConstant(): void
    {
        $expected = JsonValue::caseArray([
            JsonValue::caseBoolean(true),
            JsonValue::caseNumber(2.5),
            JsonValue::caseString("\n        foo\n        bar"),
            JsonValue::caseObject([
                new JsonValue_Pair(name: 'foo', value: JsonValue::caseNull()),
            ]),
        ]);
        $this->assertEquals($expected, ConstantsConsts::oneConstant());
    }

    public function testNameCollision(): void
    {
        $s = NameCollision::partial(serializer: true);
        $this->assertTrue($s->serializer);
    }

    public function testMethodAndService(): void
    {
        $method = Methods::myProcedure();
        $this->assertSame('MyProcedure', $method->name);
        $this->assertSame('My procedure', $method->doc);

        /** @var Service<array<string, mixed>> $service */
        $service = new Service();
        $service->addMethod(
            $method,
            static fn(Point $req, array $meta): JsonValue => JsonValue::caseString("x={$req->x},y={$req->y}")
        );
        $raw = $service->handleRequest('MyProcedure::: [3,4]', []);
        $this->assertSame(200, $raw->statusCode);
        $this->assertSame('[3,"x=3,y=4"]', $raw->data);

        $watch = Methods::watchPoints();
        $this->assertInstanceOf(\SkirClient\ResponseStreamingMethod::class, $watch);
        $this->assertSame(78902, $watch->number);
        $this->assertFalse($watch->requestStream);
        $this->assertTrue($watch->responseStream);

        $upload = Methods::uploadPoints();
        $this->assertInstanceOf(\SkirClient\RequestStreamingMethod::class, $upload);
        $this->assertSame(78903, $upload->number);
        $this->assertTrue($upload->requestStream);
        $this->assertFalse($upload->responseStream);

        $transform = Methods::transformPoints();
        $this->assertInstanceOf(\SkirClient\BidiStreamingMethod::class, $transform);
        $this->assertSame(78904, $transform->number);
        $this->assertTrue($transform->requestStream);
        $this->assertTrue($transform->responseStream);
    }

    private function describeEnumWithStructField(EnumWithStructField $val): string
    {
        // Compile-time exhaustive match on native PHP enum `EnumWithStructField_Kind`
        return match ($val->kind) {
            EnumWithStructField_Kind::Unknown => 'unknown',
            EnumWithStructField_Kind::S => (function () use ($val): string {
                $s = $val->asS();
                return "s:{$s->x},{$s->y}";
            })(),
        };
    }

    public function testExhaustiveEnumMatch(): void
    {
        $this->assertSame('unknown', $this->describeEnumWithStructField(EnumWithStructField::caseUnknown()));
        $this->assertFalse(EnumWithStructField::caseUnknown()->isS());

        $sInst = EnumWithStructField::createS(x: 1.5, y: 2.5);
        $this->assertTrue($sInst->isS());
        $this->assertSame('s:1.5,2.5', $this->describeEnumWithStructField($sInst));
    }

    public function testTimestampInStruct(): void
    {
        $ts = Timestamp::fromUnixMillis(1700000000123);
        $item = Item::partial(timestamp: $ts);
        $this->assertTrue($item->timestamp->equals($ts));
        $this->assertEquals($item, Item::serializer()->fromBytes(Item::serializer()->toBytes($item)));
        $this->assertEquals($item, Item::serializer()->fromJson(Item::serializer()->toJson($item)));
    }

    public function testExternal(): void
    {
        $this->assertSame([], QuestCollection::default()->quests);
        $this->assertSame(0, Quest::default()->questId);
    }
}
