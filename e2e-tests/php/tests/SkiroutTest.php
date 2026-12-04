<?php

declare(strict_types=1);

namespace SkirE2eTests;

use PHPUnit\Framework\TestCase;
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
        $this->assertSame(EmptyEnum::unknown(), EmptyEnum::serializer()->fromJsonCode('"UNKNOWN"'));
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
        $mondayItem = Item::partial(weekday: Weekday::monday(), bool_: true);
        $tuesdayItem = Item::partial(weekday: Weekday::tuesday(), bool_: true);
        $items = Items::partial(
            arrayWithEnumKey: [$mondayItem, $tuesdayItem],
        );
        $this->assertEquals(
            $tuesdayItem,
            $items->arrayWithEnumKey->find(Weekday_Kind::Tuesday),
        );
        $this->assertNull($items->arrayWithEnumKey->find(Weekday_Kind::Wednesday));
    }

    public function testConstant(): void
    {
        $expected = JsonValue::wrapArray([
            JsonValue::wrapBoolean(true),
            JsonValue::wrapNumber(2.5),
            JsonValue::wrapString("\n        foo\n        bar"),
            JsonValue::wrapObject([
                new JsonValue_Pair(name: 'foo', value: JsonValue::null_()),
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
            static fn(Point $req, array $meta): JsonValue => JsonValue::wrapString("x={$req->x},y={$req->y}")
        );
        $raw = $service->handleRequest('MyProcedure::: [3,4]', []);
        $this->assertSame(200, $raw->statusCode);
        $this->assertSame('[3,"x=3,y=4"]', $raw->data);
    }

    private function describeEnumWithStructField(EnumWithStructField $val): string
    {
        // Compile-time exhaustive match on native PHP enum `EnumWithStructField_Kind`
        return match ($val->kind) {
            EnumWithStructField_Kind::Unknown => 'unknown',
            EnumWithStructField_Kind::SWrapper => (function () use ($val): string {
                $s = $val->asS();
                return "s:{$s->x},{$s->y}";
            })(),
        };
    }

    public function testExhaustiveEnumMatch(): void
    {
        $this->assertSame('unknown', $this->describeEnumWithStructField(EnumWithStructField::unknown()));
        $this->assertFalse(EnumWithStructField::unknown()->isS());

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
        $this->assertTrue(QuestCollection::default()->quests->isEmpty());
        $this->assertSame(0, Quest::default()->questId);
    }
}
