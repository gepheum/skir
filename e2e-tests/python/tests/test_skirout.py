import unittest

import skir
from skirout import methods_skir
from skirout.constants_skir import ONE_CONSTANT
from skirout.enums_skir import EmptyEnum, JsonValue, Weekday
from skirout.full_name_skir import FullName
from skirout.structs_skir import (
    Color,
    Foo,
    Item,
    Items,
    NameCollision,
    Point,
    Triangle,
    True_,
)


class SkiroutTestCase(unittest.TestCase):
    def test_full_name(self):
        full_name = FullName(first_name="Tyler", last_name="Fibonacci")
        self.assertEqual(full_name.first_name, "Tyler")
        self.assertEqual(full_name.last_name, "Fibonacci")
        self.assertEqual(
            FullName.serializer.to_json_code(full_name),
            '["Tyler","Fibonacci"]',
        )

    def test_partial_full_name(self):
        full_name = FullName.partial(first_name="Tyler")
        self.assertEqual(full_name.first_name, "Tyler")
        self.assertEqual(full_name.last_name, "")
        self.assertEqual(
            FullName.serializer.to_json_code(full_name),
            '["Tyler"]',
        )

    def test_full_name_replace(self):
        full_name = FullName(first_name="Tyler", last_name="Smith")
        full_name = full_name.replace(last_name="Fibonacci")
        self.assertEqual(full_name.first_name, "Tyler")
        self.assertEqual(full_name.last_name, "Fibonacci")

    def test_full_name_mutable(self):
        full_name = FullName.Mutable(first_name="Tyler")
        full_name.last_name = "Fibonacci"
        self.assertEqual(
            FullName.serializer.to_json_code(full_name.to_frozen()),
            '["Tyler","Fibonacci"]',
        )

    def test_nested_struct(self):
        bar = Foo.Bar.partial(bar="Bar")
        self.assertEqual(bar.foos, None)
        self.assertEqual(bar.bar, "Bar")

    def test_deserialize_unknown_on_empty_enum(self):
        self.assertEqual(
            EmptyEnum.serializer.from_json_code('"UNKNOWN"'), EmptyEnum.UNKNOWN
        )

    def test_triangle_default(self):
        self.assertEqual(Triangle.DEFAULT.color, Color.DEFAULT)
        self.assertEqual(Triangle.DEFAULT.points, ())

    def test_struct_with_name_conflicts(self):
        t = True_.partial(self=())
        self.assertEqual(t.self, ())
        mut_t = t.to_mutable()
        self.assertFalse(hasattr(mut_t, "mutable_self"))
        self.assertFalse(hasattr(mut_t, "mutable_to_frozen"))
        self.assertFalse(hasattr(mut_t, "mutable_to_mutable"))
        self.assertFalse(hasattr(mut_t, "mutable_and"))

    def test_keyed_arrays(self):
        items = Items.partial(
            array_with_enum_key=[
                Item.partial(
                    weekday=Weekday.MONDAY,
                    bool=True,
                ),
                Item.partial(
                    weekday=Weekday.TUESDAY,
                    bool=True,
                ),
            ]
        )
        self.assertEqual(
            items.array_with_enum_key.find("TUESDAY"),
            Item.partial(
                weekday=Weekday.TUESDAY,
                bool=True,
            ),
        )
        self.assertEqual(
            items.array_with_enum_key.find("WEDNESDAY"),
            None,
        )

    def test_constant(self):
        self.assertEqual(
            ONE_CONSTANT,
            JsonValue.wrap_array(
                [
                    JsonValue.wrap_boolean(True),
                    JsonValue.wrap_number(2.5),
                    JsonValue.wrap_string(
                        "\n".join(
                            [
                                "",
                                "        foo",
                                "        bar",
                            ]
                        )
                    ),
                    JsonValue.wrap_object(
                        [
                            JsonValue.Pair(
                                name="foo",
                                value=JsonValue.NULL,
                            ),
                        ]
                    ),
                ]
            ),
        )

    def test_name_collision(self):
        s = NameCollision.partial(serializer_=True)
        self.assertEqual(s.serializer_, True)

    def test_method(self):
        self.assertIsInstance(methods_skir.MyProcedure, skir.Method)
        self.assertEqual(methods_skir.MyProcedure.name, "MyProcedure")
        self.assertEqual(methods_skir.MyProcedure.doc, "My procedure")
        self.assertFalse(methods_skir.MyProcedure.request_stream)
        self.assertFalse(methods_skir.MyProcedure.response_stream)

    def test_streaming_methods(self):
        self.assertIsInstance(
            methods_skir.WatchPoints, skir.ResponseStreamingMethod
        )
        self.assertEqual(methods_skir.WatchPoints.name, "WatchPoints")
        self.assertEqual(methods_skir.WatchPoints.number, 78902)
        self.assertEqual(methods_skir.WatchPoints.doc, "Streams points")
        self.assertFalse(methods_skir.WatchPoints.request_stream)
        self.assertTrue(methods_skir.WatchPoints.response_stream)
        pt = Point(x=3, y=4)
        self.assertEqual(
            methods_skir.WatchPoints.response_serializer.from_bytes(
                methods_skir.WatchPoints.response_serializer.to_bytes(pt)
            ),
            pt,
        )

        self.assertIsInstance(
            methods_skir.UploadPoints, skir.RequestStreamingMethod
        )
        self.assertEqual(methods_skir.UploadPoints.name, "UploadPoints")
        self.assertEqual(methods_skir.UploadPoints.number, 78903)
        self.assertEqual(
            methods_skir.UploadPoints.doc, "Summarizes a stream of points"
        )
        self.assertTrue(methods_skir.UploadPoints.request_stream)
        self.assertFalse(methods_skir.UploadPoints.response_stream)

        self.assertIsInstance(
            methods_skir.TransformPoints, skir.BidiStreamingMethod
        )
        self.assertEqual(methods_skir.TransformPoints.name, "TransformPoints")
        self.assertEqual(methods_skir.TransformPoints.number, 78904)
        self.assertEqual(
            methods_skir.TransformPoints.doc, "Bidirectional stream"
        )
        self.assertTrue(methods_skir.TransformPoints.request_stream)
        self.assertTrue(methods_skir.TransformPoints.response_stream)

        self.assertIsInstance(methods_skir.SyncInline, skir.BidiStreamingMethod)
        self.assertEqual(methods_skir.SyncInline.name, "SyncInline")
        self.assertEqual(methods_skir.SyncInline.number, 78905)
        self.assertTrue(methods_skir.SyncInline.request_stream)
        self.assertTrue(methods_skir.SyncInline.response_stream)
        inline_req = methods_skir.SyncInlineRequest(seq=7)
        self.assertEqual(
            methods_skir.SyncInline.request_serializer.from_bytes(
                methods_skir.SyncInline.request_serializer.to_bytes(inline_req)
            ),
            inline_req,
        )

    def test_or_mutable_type_is_defined(self):
        _ = FullName.OrMutable
        del _

    def test_kind_type_is_defined(self):
        _ = JsonValue.Kind
        del _

    def test_external(self):
        from skirout import quest_collection_skir
        from skirout.external.gepheum.skir_fantasy_game_example import fantasy_game_skir

        quest_collection_skir.QuestCollection.DEFAULT
        fantasy_game_skir.Quest.DEFAULT
        quest_collection_skir.QuestCollection.DEFAULT
        fantasy_game_skir.Quest.DEFAULT
