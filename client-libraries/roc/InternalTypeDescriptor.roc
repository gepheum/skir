import InternalJson

InternalTypeDescriptor :: [].{
	TypeSignature := [
		Primitive(Str),
		Optional(Box(TypeSignature)),
		Array({ item : Box(TypeSignature), key_extractor : Str }),
		Record(Str),
	].{
		is_eq : TypeSignature, TypeSignature -> Bool
		is_eq = |left, right| match (left, right) {
			(Primitive(a), Primitive(b)) => a == b
			(Optional(a), Optional(b)) => Box.unbox(a) == Box.unbox(b)
			(Array(a), Array(b)) => Box.unbox(a.item) == Box.unbox(b.item) and a.key_extractor == b.key_extractor
			(Record(a), Record(b)) => a == b
			_ => False
		}

		to_json_value : TypeSignature -> InternalJson.JsonValue
		to_json_value = |sig| match sig {
			Primitive(name) => JObject([
				("kind", JString("primitive")),
				("value", JString(name)),
			])
			Optional(inner) => JObject([
				("kind", JString("optional")),
				("value", to_json_value(Box.unbox(inner))),
			])
			Array(arr) => {
				val_fields =
					if Str.is_empty(arr.key_extractor) {
						[("item", to_json_value(Box.unbox(arr.item)))]
					} else {
						[
							("item", to_json_value(Box.unbox(arr.item))),
							("key_extractor", JString(arr.key_extractor)),
						]
					}
				JObject([
					("kind", JString("array")),
					("value", JObject(val_fields)),
				])
			}
			Record(rec_id) => JObject([
				("kind", JString("record")),
				("value", JString(rec_id)),
			])
		}

		from_json_value : InternalJson.JsonValue -> Try(TypeSignature, Str)
		from_json_value = |jv| match jv {
			JObject(entries) => {
				kind_jv = InternalJson.find_field(entries, "kind") ? |_| "TypeSignature missing kind"
				val_jv = InternalJson.find_field(entries, "value") ? |_| "TypeSignature missing value"
				match kind_jv {
					JString("primitive") => match val_jv {
						JString(p) => Ok(Primitive(p))
						_ => Err("primitive value must be string")
					}
					JString("optional") => {
						inner = from_json_value(val_jv)?
						Ok(Optional(Box.box(inner)))
					}
					JString("array") => match val_jv {
						JObject(arr_entries) => {
							item_jv = InternalJson.find_field(arr_entries, "item") ? |_| "array TypeSignature missing item"
							item_sig = from_json_value(item_jv)?
							key_ext = match InternalJson.find_field(arr_entries, "key_extractor") {
								Ok(JString(s)) => s
								Ok(_) => {
									return Err("key_extractor must be string")
								}
								Err(_) => ""
							}
							Ok(Array({ item: Box.box(item_sig), key_extractor: key_ext }))
						}
						_ => Err("array value must be object")
					}
					JString("record") => match val_jv {
						JString(rid) => Ok(Record(rid))
						_ => Err("record value must be string")
					}
					_ => Err("unknown TypeSignature kind")
				}
			}
			_ => Err("TypeSignature must be JSON object")
		}
	}

	FieldOrVariant := [
		StructField({ name : Str, number : I32, field_type : TypeSignature, doc : Str }),
		ConstantVariant({ name : Str, number : I32, doc : Str }),
		WrapperVariant({ name : Str, number : I32, payload_type : TypeSignature, doc : Str }),
	].{
		is_eq : FieldOrVariant, FieldOrVariant -> Bool
		is_eq = |left, right| match (left, right) {
			(StructField(a), StructField(b)) =>
				a.name == b.name and a.number == b.number and a.field_type == b.field_type and a.doc == b.doc
			(ConstantVariant(a), ConstantVariant(b)) =>
				a.name == b.name and a.number == b.number and a.doc == b.doc
			(WrapperVariant(a), WrapperVariant(b)) =>
				a.name == b.name and a.number == b.number and a.payload_type == b.payload_type and a.doc == b.doc
			_ => False
		}

		to_json_value : FieldOrVariant -> InternalJson.JsonValue
		to_json_value = |entry| match entry {
			StructField(f) => {
				base = [
					("name", JString(f.name)),
					("number", JNumber(I32.to_str(f.number))),
					("type", TypeSignature.to_json_value(f.field_type)),
				]
				JObject(if (Str.is_empty(f.doc)) base else List.append(base, ("doc", JString(f.doc))))
			}
			ConstantVariant(v) => {
				base = [
					("name", JString(v.name)),
					("number", JNumber(I32.to_str(v.number))),
				]
				JObject(if (Str.is_empty(v.doc)) base else List.append(base, ("doc", JString(v.doc))))
			}
			WrapperVariant(v) => {
				base = [
					("name", JString(v.name)),
					("number", JNumber(I32.to_str(v.number))),
					("type", TypeSignature.to_json_value(v.payload_type)),
				]
				JObject(if (Str.is_empty(v.doc)) base else List.append(base, ("doc", JString(v.doc))))
			}
		}

		from_json_value : InternalJson.JsonValue, Bool -> Try(FieldOrVariant, Str)
		from_json_value = |jv, is_struct_field| match jv {
			JObject(entries) => {
				name_str = match InternalJson.find_field(entries, "name") {
					Ok(JString(s)) => s
					_ => {
						return Err("missing field/variant name")
					}
				}
				num_val = match InternalJson.find_field(entries, "number") {
					Ok(JNumber(ns)) => I32.from_str(ns) ? |_| "invalid field/variant number"
					_ => {
						return Err("missing field/variant number")
					}
				}
				doc_str = match InternalJson.find_field(entries, "doc") {
					Ok(JString(d)) => d
					Ok(_) => {
						return Err("doc must be string")
					}
					Err(_) => ""
				}
				if is_struct_field {
					type_jv = InternalJson.find_field(entries, "type") ? |_| "struct field missing type"
					sig = TypeSignature.from_json_value(type_jv)?
					Ok(StructField({ name: name_str, number: num_val, field_type: sig, doc: doc_str }))
				} else {
					match InternalJson.find_field(entries, "type") {
						Ok(type_jv) => {
							sig = TypeSignature.from_json_value(type_jv)?
							Ok(WrapperVariant({ name: name_str, number: num_val, payload_type: sig, doc: doc_str }))
						}
						Err(_) => Ok(ConstantVariant({ name: name_str, number: num_val, doc: doc_str }))
					}
				}
			}
			_ => Err("field/variant must be JSON object")
		}
	}

	RecordDescriptor := {
		is_enum : Bool,
		id : Str,
		doc : Str,
		entries : List(FieldOrVariant),
		removed_numbers : List(I32),
	}.{
		is_eq : RecordDescriptor, RecordDescriptor -> Bool
		is_eq = |a, b|
			a.is_enum == b.is_enum and a.id == b.id and a.doc == b.doc and a.entries == b.entries and a.removed_numbers == b.removed_numbers

		to_json_value : RecordDescriptor -> InternalJson.JsonValue
		to_json_value = |rec| {
			var $fields = [
				("kind", JString(if (rec.is_enum) "enum" else "struct")),
				("id", JString(rec.id)),
			]
			if !Str.is_empty(rec.doc) {
				$fields = List.append($fields, ("doc", JString(rec.doc)))
			}
			entries_json = List.map(rec.entries, FieldOrVariant.to_json_value)
			$fields = List.append($fields, (if (rec.is_enum) "variants" else "fields", JArray(entries_json)))
			if !List.is_empty(rec.removed_numbers) {
				rem_json = List.map(rec.removed_numbers, |n| JNumber(I32.to_str(n)))
				$fields = List.append($fields, ("removed_numbers", JArray(rem_json)))
			}
			JObject($fields)
		}

		from_json_value : InternalJson.JsonValue -> Try(RecordDescriptor, Str)
		from_json_value = |jv| match jv {
			JObject(entries) => {
				kind_str = match InternalJson.find_field(entries, "kind") {
					Ok(JString(s)) => s
					_ => {
						return Err("RecordDescriptor missing kind")
					}
				}
				id_str = match InternalJson.find_field(entries, "id") {
					Ok(JString(s)) => s
					_ => {
						return Err("RecordDescriptor missing id")
					}
				}
				doc_str = match InternalJson.find_field(entries, "doc") {
					Ok(JString(s)) => s
					Ok(_) => {
						return Err("RecordDescriptor doc must be string")
					}
					Err(_) => ""
				}
				var $removed = []
				match InternalJson.find_field(entries, "removed_numbers") {
					Ok(JArray(rem_arr)) => {
						for item in rem_arr {
							match item {
								JNumber(ns) => {
									n = I32.from_str(ns) ? |_| "invalid removed_number"
									$removed = List.append($removed, n)
								}
								_ => {
									return Err("removed_number must be integer")
								}
							}
						}
					}
					Ok(_) => {
						return Err("removed_numbers must be array")
					}
					Err(_) => {}
				}
				is_enum =
					if kind_str == "enum" {
						True
					} else if kind_str == "struct" {
						False
					} else {
						return Err("unknown record kind: ${kind_str}")
					}
				entries_key = if (is_enum) "variants" else "fields"
				raw_list = match InternalJson.find_field(entries, entries_key) {
					Ok(JArray(arr)) => arr
					_ => {
						return Err("RecordDescriptor missing ${entries_key}")
					}
				}
				var $parsed_entries = List.with_capacity(List.len(raw_list))
				for raw_item in raw_list {
					parsed_item = FieldOrVariant.from_json_value(raw_item, !is_enum)?
					$parsed_entries = List.append($parsed_entries, parsed_item)
				}
				Ok({
					is_enum,
					id: id_str,
					doc: doc_str,
					entries: $parsed_entries,
					removed_numbers: $removed,
				})
			}
			_ => Err("RecordDescriptor must be JSON object")
		}
	}

	TypeDescriptorData := {
		type_sig : TypeSignature,
		records : List(RecordDescriptor),
	}.{
		is_eq : TypeDescriptorData, TypeDescriptorData -> Bool
		is_eq = |a, b| a.type_sig == b.type_sig and a.records == b.records

		to_json_value : TypeDescriptorData -> InternalJson.JsonValue
		to_json_value = |td| JObject([
			("type", TypeSignature.to_json_value(td.type_sig)),
			("records", JArray(List.map(td.records, RecordDescriptor.to_json_value))),
		])

		to_json_code : TypeDescriptorData -> Str
		to_json_code = |td| InternalJson.format_pretty(to_json_value(td))

		from_json_value : InternalJson.JsonValue -> Try(TypeDescriptorData, Str)
		from_json_value = |jv| match jv {
			JObject(entries) => {
				type_jv = InternalJson.find_field(entries, "type") ? |_| "TypeDescriptor missing type"
				sig = TypeSignature.from_json_value(type_jv)?
				var $recs = []
				match InternalJson.find_field(entries, "records") {
					Ok(JArray(arr)) => {
						for rec_jv in arr {
							rec = RecordDescriptor.from_json_value(rec_jv)?
							$recs = List.append($recs, rec)
						}
					}
					Ok(_) => {
						return Err("TypeDescriptor records must be array")
					}
					Err(_) => {}
				}
				Ok({ type_sig: sig, records: $recs })
			}
			_ => Err("TypeDescriptor must be JSON object")
		}

		from_json_code : Str -> Try(TypeDescriptorData, Str)
		from_json_code = |code| {
			jv = InternalJson.parse(code)?
			from_json_value(jv)
		}
	}
}
