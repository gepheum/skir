import unittest

from skir import array_serializer, primitive_serializer
from skir._impl.depth_utils import (
    expect_binary_depth_within_limit,
    expect_json_depth_within_limit,
)


class DepthUtilsTestCase(unittest.TestCase):
    def test_json_depth_counts_containers_rather_than_scalars(self):
        for json_code in ("0", "true", "null", '"text"'):
            expect_json_depth_within_limit(json_code, 0)
        for json_code in ("[]", "{}", "[0]", '{"key":0}', "[0,1,2]"):
            expect_json_depth_within_limit(json_code, 1)
            with self.assertRaises(ValueError):
                expect_json_depth_within_limit(json_code, 0)
        for json_code in ("[[0]]", '{"key":[]}', "[{},[]]"):
            expect_json_depth_within_limit(json_code, 2)
            with self.assertRaises(ValueError):
                expect_json_depth_within_limit(json_code, 1)

    def test_json_strings_ignore_delimiters_and_handle_escapes(self):
        value = '[{]}"\\"\\\\'
        str_serializer = primitive_serializer("string")
        list_str_serializer = array_serializer(str_serializer)
        expect_json_depth_within_limit(str_serializer.to_json_code(value), 0)
        expect_json_depth_within_limit(list_str_serializer.to_json_code((value,)), 1)
        expect_json_depth_within_limit('{"[\\"{" : 0}', 1)
        with self.assertRaises(ValueError):
            expect_json_depth_within_limit(
                f"[{str_serializer.to_json_code(value)},[]]", 1
            )

    def test_json_rejects_unmatched_and_unterminated(self):
        for bad in ("]", "}", "[", '"'):
            with self.assertRaises(ValueError):
                expect_json_depth_within_limit(bad, 1)

    def test_binary_buffer_starts_at_value_and_remains_unchanged(self):
        data = bytes([247, 0])
        expect_binary_depth_within_limit(data, 0, 1)
        with self.assertRaises(ValueError):
            expect_binary_depth_within_limit(data, 0, 0)
        self.assertEqual(data, bytes([247, 0]))

    def test_binary_depth_counts_arrays_including_empty(self):
        int32 = primitive_serializer("int32")
        list_int32 = array_serializer(int32)
        scalar = int32.to_bytes(42)
        expect_binary_depth_within_limit(scalar, 4, 0)
        for values in ((), (0,), (0, 1), (0, 1, 2), (0, 1, 2, 3)):
            data = list_int32.to_bytes(values)
            expect_binary_depth_within_limit(data, 4, 1)
            with self.assertRaises(ValueError):
                expect_binary_depth_within_limit(data, 4, 0)
        nested = array_serializer(list_int32)
        for values in (((),), ((0,),)):
            data = nested.to_bytes(values)
            expect_binary_depth_within_limit(data, 4, 2)
            with self.assertRaises(ValueError):
                expect_binary_depth_within_limit(data, 4, 1)

    def test_binary_skips_scalar_payloads(self):
        payloads = [
            primitive_serializer("int32").to_bytes(-1),
            primitive_serializer("int32").to_bytes(-1000),
            primitive_serializer("int32").to_bytes(-2147483648),
            primitive_serializer("int32").to_bytes(1000),
            primitive_serializer("int32").to_bytes(2147483647),
            primitive_serializer("int64").to_bytes(-9223372036854775808),
            primitive_serializer("hash64").to_bytes(18446744073709551615),
            primitive_serializer("float32").to_bytes(1.5),
            primitive_serializer("float64").to_bytes(1.5),
            primitive_serializer("string").to_bytes("[[[{"),
            primitive_serializer("bytes").to_bytes(bytes([247, 250])),
        ]
        for payload in payloads:
            expect_binary_depth_within_limit(payload, 4, 0)

    def test_binary_enum_wrappers_add_nesting_levels(self):
        for wire in range(251, 255):
            data = bytes([wire, 247, 0])
            expect_binary_depth_within_limit(data, 0, 2)
            with self.assertRaises(ValueError):
                expect_binary_depth_within_limit(data, 0, 1)

    def test_depth_checks_are_iterative_for_deeply_nested_inputs(self):
        depth = 10000
        json_code = "[" * depth + "0" + "]" * depth
        expect_json_depth_within_limit(json_code, depth)
        with self.assertRaises(ValueError):
            expect_json_depth_within_limit(json_code, depth - 1)
        binary = bytes([247]) * depth + bytes([0])
        expect_binary_depth_within_limit(binary, 0, depth)
        with self.assertRaises(ValueError):
            expect_binary_depth_within_limit(binary, 0, depth - 1)

    def test_negative_depth_limits_are_rejected(self):
        with self.assertRaises(ValueError):
            expect_json_depth_within_limit("0", -1)
        with self.assertRaises(ValueError):
            expect_binary_depth_within_limit(bytes([0]), 0, -1)

    def test_trailing_binary_bytes_rejected(self):
        with self.assertRaises(ValueError):
            expect_binary_depth_within_limit(bytes([0, 0]), 0, 0)


class SerializerMaxNestingDepthTestCase(unittest.TestCase):
    def test_deserialization_enforces_depth_limits(self):
        serializer = array_serializer(array_serializer(primitive_serializer("int32")))
        value = ((42,),)
        json_code = serializer.to_json_code(value)
        binary = serializer.to_bytes(value)
        for keep in (False, True):
            self.assertEqual(serializer.from_json_code(json_code, keep, 2), value)
            with self.assertRaises(ValueError):
                serializer.from_json_code(json_code, keep, 1)
            for data in (binary, json_code.encode("utf-8")):
                self.assertEqual(serializer.from_bytes(data, keep, 2), value)
                with self.assertRaises(ValueError):
                    serializer.from_bytes(data, keep, 1)
        self.assertEqual(
            serializer.from_json_code(json_code, max_nesting_depth=2), value
        )
        self.assertEqual(serializer.from_bytes(binary, max_nesting_depth=2), value)

    def test_negative_depth_limits_disable_checks(self):
        serializer = array_serializer(primitive_serializer("int32"))
        value = (42,)
        json_code = serializer.to_json_code(value)
        binary = serializer.to_bytes(value)
        for limit in (-1, -2):
            self.assertEqual(
                serializer.from_json_code(json_code, max_nesting_depth=limit), value
            )
            for data in (binary, json_code.encode("utf-8")):
                self.assertEqual(
                    serializer.from_bytes(data, max_nesting_depth=limit), value
                )

    def test_zero_depth_allows_scalars_and_rejects_containers(self):
        int32 = primitive_serializer("int32")
        self.assertEqual(int32.from_json_code("42", max_nesting_depth=0), 42)
        for data in (int32.to_bytes(42), b"42"):
            self.assertEqual(int32.from_bytes(data, max_nesting_depth=0), 42)
        list_int32 = array_serializer(int32)
        with self.assertRaises(ValueError):
            list_int32.from_json_code("[]", max_nesting_depth=0)
        for data in (list_int32.to_bytes(()), b"[]"):
            with self.assertRaises(ValueError):
                list_int32.from_bytes(data, max_nesting_depth=0)


if __name__ == "__main__":
    unittest.main()
