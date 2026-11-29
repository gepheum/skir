/// The symbols_check companion generator rebuilds every enum variant with the
/// provider's constructor from the value its value accessor reads, so a rebuilt
/// value equals the original only if both symbols agree with the generated
/// code.
#[cfg(test)]
mod tests {
    use crate::skir_client::{JsonFlavor, KeyedVec, UnrecognizedValues};
    use crate::skirout::base::enums::{
        EnumWithNameConflict, EnumWithStructField, EnumWithStructField_S, JsonValue,
    };
    use crate::skirout::base::structs::{
        NestedKeyedItem, NestedKeyedItem_OnlyInOptionalKeyedEnum,
        NestedKeyedItem_OnlyInOptionalKeyedEnum_kind, OptionalAndNestedKeyedArrays,
    };
    use crate::symbols_check::skirout::Rebuild;

    #[test]
    fn symbol_provider_rebuilds_constant_and_wrapper_variants() {
        let values = vec![
            JsonValue::Null,
            JsonValue::Boolean(true),
            JsonValue::String("skir".to_owned()),
            JsonValue::Array(vec![JsonValue::Number(1.0)]),
        ];
        for value in values {
            assert_eq!(value.rebuild(), value);
        }
    }

    #[test]
    fn symbol_provider_rebuilds_boxed_variants() {
        let value = EnumWithStructField::S(Box::new(EnumWithStructField_S {
            x: 1.0,
            y: 2.0,
            ..Default::default()
        }));
        assert_eq!(value.rebuild(), value);
    }

    #[test]
    fn symbol_provider_rebuilds_variants_with_conflicting_names() {
        let value = EnumWithNameConflict::If(true);
        assert_eq!(value.rebuild(), value);
    }

    #[test]
    fn optional_and_nested_keyed_arrays_compile_and_round_trip() {
        let item1 = NestedKeyedItem {
            opt_id: 10,
            nested_id: 100,
            key_enum: NestedKeyedItem_OnlyInOptionalKeyedEnum::A,
            _unrecognized: None,
        };
        let item2 = NestedKeyedItem {
            opt_id: 20,
            nested_id: 200,
            key_enum: NestedKeyedItem_OnlyInOptionalKeyedEnum::B,
            _unrecognized: None,
        };

        let container = OptionalAndNestedKeyedArrays {
            optional_keyed: Some(KeyedVec::new(vec![item1.clone(), item2.clone()])),
            nested_keyed: vec![KeyedVec::new(vec![item2.clone()])],
            optional_nested_enum_keyed: Some(vec![
                None,
                Some(KeyedVec::new(vec![item1.clone(), item2.clone()])),
            ]),
            _unrecognized: None,
        };

        // Lookup by key works on optional keyed array
        assert_eq!(
            container
                .optional_keyed
                .as_ref()
                .unwrap()
                .find_by_key(20)
                .unwrap()
                .nested_id,
            200
        );
        // Lookup by key works on nested keyed array
        assert_eq!(
            container.nested_keyed[0].find_by_key(200).unwrap().opt_id,
            20
        );
        // Lookup by enum kind key works on optional nested enum-keyed array
        assert_eq!(
            container.optional_nested_enum_keyed.as_ref().unwrap()[1]
                .as_ref()
                .unwrap()
                .find_by_key(NestedKeyedItem_OnlyInOptionalKeyedEnum_kind::B)
                .unwrap()
                .opt_id,
            20
        );

        // JSON and binary round-trips preserve all nested/optional keyed arrays
        let ser = OptionalAndNestedKeyedArrays::serializer();
        let dense_json = ser.to_json(&container, JsonFlavor::Dense);
        let from_dense = ser
            .from_json(&dense_json, UnrecognizedValues::Drop)
            .unwrap();
        assert_eq!(from_dense, container);

        let bytes = ser.to_bytes(&container);
        let from_bytes = ser.from_bytes(&bytes, UnrecognizedValues::Drop).unwrap();
        assert_eq!(from_bytes, container);
    }

    #[test]
    fn unrecognized_nested_arrays_in_dense_json_are_not_flattened() {
        let ser = crate::skirout::base::structs::Point::serializer();
        let parsed = ser
            .from_json("[10,20,[20,30],[]]", UnrecognizedValues::Keep)
            .unwrap();
        assert_eq!(
            ser.to_json(&parsed, JsonFlavor::Dense),
            "[10,20,[20,30],[]]"
        );
    }

    #[test]
    fn cross_width_float_and_bool_binary_decode() {
        let f32_ser = crate::skir_client::Serializer::float32();
        let f64_ser = crate::skir_client::Serializer::float64();
        let bool_ser = crate::skir_client::Serializer::bool();

        let f64_bytes = f64_ser.to_bytes(&2.5_f64);
        assert_eq!(
            f32_ser
                .from_bytes(&f64_bytes, UnrecognizedValues::Drop)
                .unwrap(),
            2.5_f32
        );

        let f32_bytes = f32_ser.to_bytes(&2.5_f32);
        assert_eq!(
            f64_ser
                .from_bytes(&f32_bytes, UnrecognizedValues::Drop)
                .unwrap(),
            2.5_f64
        );

        let half_f32_bytes = f32_ser.to_bytes(&0.5_f32);
        assert!(
            bool_ser
                .from_bytes(&half_f32_bytes, UnrecognizedValues::Drop)
                .unwrap()
        );
    }

    #[test]
    fn negative_year_timestamp_iso8601_has_four_digit_year() {
        use std::time::{Duration, SystemTime};
        let ts_ser = crate::skir_client::Serializer::timestamp();
        // Year -0001 (before 0000-01-01T00:00:00Z = -62167219200000 ms)
        let neg_year_time = SystemTime::UNIX_EPOCH - Duration::from_millis(62_167_305_600_000);
        let readable = ts_ser.to_json(&neg_year_time, JsonFlavor::Readable);
        assert!(
            readable.contains("\"-0001-"),
            "expected 4-digit negative year in {readable}"
        );
    }

    #[test]
    fn enum_readable_json_schema_evolution_and_zero_number() {
        let ser = JsonValue::serializer();
        assert_eq!(
            ser.from_json("\"boolean\"", UnrecognizedValues::Drop)
                .unwrap(),
            JsonValue::Boolean(false)
        );
        assert_eq!(
            ser.from_json("\"BOOLEAN\"", UnrecognizedValues::Drop)
                .unwrap(),
            JsonValue::Boolean(false)
        );
        assert_eq!(
            ser.from_json("{\"kind\": \"boolean\"}", UnrecognizedValues::Drop)
                .unwrap(),
            JsonValue::Boolean(false)
        );
        assert_eq!(
            ser.from_json(
                "{\"kind\": \"null\", \"value\": 123}",
                UnrecognizedValues::Drop
            )
            .unwrap(),
            JsonValue::Null
        );
        assert_eq!(
            ser.from_json("0", UnrecognizedValues::Keep).unwrap(),
            JsonValue::Unknown(None)
        );
    }
}
