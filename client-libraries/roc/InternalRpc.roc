import InternalJson
import InternalSerializer
import InternalTypeDescriptor
import http.Header

InternalRpc :: [].{

	## Lowercases ASCII uppercase letters (`A`..`Z` -> `a`..`z`), preserving all other bytes.
	to_ascii_lower : Str -> Str
	to_ascii_lower = |s| {
		bytes = Str.to_utf8(s)
		var $out = List.with_capacity(List.len(bytes))
		for b in bytes {
			lower_b =
				if b >= 0x41 and b <= 0x5A {
					b + 32
				} else {
					b
				}
			$out = List.append($out, lower_b)
		}
		Str.from_utf8_lossy($out)
	}

	hex_upper_digit : U8 -> U8
	hex_upper_digit = |nibble| {
		v = U8.bitwise_and(nibble, 0x0F)
		if v < 10 {
			0x30 + v
		} else {
			0x41 + (v - 10)
		}
	}

	## Percent-encodes a UTF-8 string for safe transmission in HTTP header values
	## (such as `skir-message`, matching gRPC's `grpc-message` percent-encoding).
	## Unescaped: printable ASCII `0x20..0x7E` except `%` (`0x25`).
	encode_header_message : Str -> Str
	encode_header_message = |msg| {
		bytes = Str.to_utf8(msg)
		var $out = List.with_capacity(List.len(bytes))
		for b in bytes {
			if b >= 0x20 and b <= 0x7E and b != 0x25 {
				$out = List.append($out, b)
			} else {
				hi = hex_upper_digit(U8.shr_zf_wrap(b, 4))
				lo = hex_upper_digit(U8.bitwise_and(b, 0x0F))
				$out = $out.append(0x25).append(hi).append(lo)
			}
		}
		Str.from_utf8_lossy($out)
	}

	## Percent-encodes a URL path segment or query component (RFC 3986 unreserved
	## characters `A-Z a-z 0-9 - _ . ~` are preserved; all other UTF-8 bytes are `%XX`).
	percent_encode_uri_component : Str -> Str
	percent_encode_uri_component = |s| {
		bytes = Str.to_utf8(s)
		var $out = List.with_capacity(List.len(bytes))
		for b in bytes {
			is_unreserved =
				(b >= 0x41 and b <= 0x5A)
					or (b >= 0x61 and b <= 0x7A)
					or (b >= 0x30 and b <= 0x39)
					or b == 0x2D
					or b == 0x5F
					or b == 0x2E
					or b == 0x7E
			if is_unreserved {
				$out = List.append($out, b)
			} else {
				hi = hex_upper_digit(U8.shr_zf_wrap(b, 4))
				lo = hex_upper_digit(U8.bitwise_and(b, 0x0F))
				$out = $out.append(0x25).append(hi).append(lo)
			}
		}
		Str.from_utf8_lossy($out)
	}

	## Percent-decodes a string (`%XX` sequences -> bytes). Invalid `%` sequences
	## are preserved literally.
	percent_decode : Str -> Str
	percent_decode = |encoded| {
		bytes = Str.to_utf8(encoded)
		total = List.len(bytes)
		var $out = List.with_capacity(total)
		var $i = 0
		while $i < total {
			b = List.get(bytes, $i).ok_or(0)
			if b == 0x25 and $i + 2 < total {
				b1 = List.get(bytes, $i + 1).ok_or(0)
				b2 = List.get(bytes, $i + 2).ok_or(0)
				match (InternalJson.hex_nibble(b1), InternalJson.hex_nibble(b2)) {
					(Ok(hi), Ok(lo)) => {
						$out = List.append($out, U8.bitwise_or(U8.shl_wrap(hi, 4), lo))
						$i = $i + 3
					}
					_ => {
						$out = List.append($out, b)
						$i = $i + 1
					}
				}
			} else {
				$out = List.append($out, b)
				$i = $i + 1
			}
		}
		Str.from_utf8_lossy($out)
	}

	## Immutable, case-insensitive, multi-value HTTP/RPC header container.
	##
	## Header names are normalized to lowercase ASCII. Multiple values for the
	## same header name are preserved in insertion order.
	## Use `set` to replace existing values for a header name and `append` to add
	## another value without removing existing ones.
	Headers :: {
		pairs : List((Str, Str)),
	}.{

		## An empty `Headers` container.
		empty : Headers
		empty = Headers.{ pairs: [] }

		## Creates `Headers` from a list of `(name, value)` pairs, normalizing
		## header names to lowercase ASCII while preserving order and duplicates.
		from_list : List((Str, Str)) -> Headers
		from_list = |raw_pairs| {
			normalized = List.map(raw_pairs, |(k, v)| (to_ascii_lower(k), v))
			Headers.{ pairs: normalized }
		}

		## Creates `Headers` from a `List(http.Header)`.
		from_http_headers : List(Header) -> Headers
		from_http_headers = |http_headers| {
			normalized = List.map(http_headers, |h| (to_ascii_lower(h.name), h.value))
			Headers.{ pairs: normalized }
		}

		## Converts `Headers` to a `List(http.Header)`.
		to_http_headers : Headers -> List(Header)
		to_http_headers = |hdrs|
			List.map(hdrs.pairs, |(k, v)| { name: k, value: v })

		## Replaces all existing values for `name` (case-insensitive) with a
		## single `value`.
		set : Headers, Str, Str -> Headers
		set = |hdrs, name, value| {
			key = to_ascii_lower(name)
			filtered = List.keep_if(hdrs.pairs, |(k, _)| k != key)
			Headers.{ pairs: List.append(filtered, (key, value)) }
		}

		## Appends `(name, value)` without removing existing values for `name`.
		append : Headers, Str, Str -> Headers
		append = |hdrs, name, value| {
			key = to_ascii_lower(name)
			Headers.{ pairs: List.append(hdrs.pairs, (key, value)) }
		}

		## Removes all entries matching `name` (case-insensitive).
		delete : Headers, Str -> Headers
		delete = |hdrs, name| {
			key = to_ascii_lower(name)
			Headers.{ pairs: List.keep_if(hdrs.pairs, |(k, _)| k != key) }
		}

		## Returns the first value for `name` (case-insensitive), or `None`.
		get : Headers, Str -> InternalSerializer.Option(Str)
		get = |hdrs, name| {
			key = to_ascii_lower(name)
			for (k, v) in hdrs.pairs {
				if k == key {
					return Some(v)
				}
			}
			None
		}

		## Returns all values for `name` (case-insensitive) in insertion order.
		get_all : Headers, Str -> List(Str)
		get_all = |hdrs, name| {
			key = to_ascii_lower(name)
			var $out = []
			for (k, v) in hdrs.pairs {
				if k == key {
					$out = List.append($out, v)
				}
			}
			$out
		}

		## Returns `True` if at least one entry matches `name` (case-insensitive).
		## (Named `contains` because `has` is a reserved keyword in Roc 0.1.0.)
		contains : Headers, Str -> Bool
		contains = |hdrs, name| {
			key = to_ascii_lower(name)
			for (k, _) in hdrs.pairs {
				if k == key {
					return True
				}
			}
			False
		}

		## Returns `True` if there are no headers.
		is_empty : Headers -> Bool
		is_empty = |hdrs| List.is_empty(hdrs.pairs)

		## Returns all `(lowercase_name, value)` entries in insertion order.
		entries : Headers -> List((Str, Str))
		entries = |hdrs| hdrs.pairs

		## Returns a new `Headers` containing all entries from `base`, except
		## any header name present in `overrides` is replaced by the entries
		## from `overrides`.
		overridden_with : Headers, Headers -> Headers
		overridden_with = |base, overrides| {
			if List.is_empty(overrides.pairs) {
				return base
			}
			kept = List.keep_if(base.pairs, |(k, _)| !contains(overrides, k))
			Headers.{ pairs: List.concat(kept, overrides.pairs) }
		}

		## Returns a new `Headers` containing all entries from `base` followed
		## by all entries from `extra` (preserving duplicates across both).
		merged_with : Headers, Headers -> Headers
		merged_with = |base, extra| Headers.{
			pairs: List.concat(base.pairs, extra.pairs),
		}

		is_eq : Headers, Headers -> Bool
		is_eq = |a, b| a.pairs == b.pairs
	}

	## Canonical SkirRPC error codes (aligned 1:1 with gRPC status codes `1..16`).
	RpcErrorCode := [
		Cancelled,
		Unknown,
		InvalidArgument,
		DeadlineExceeded,
		NotFound,
		AlreadyExists,
		PermissionDenied,
		ResourceExhausted,
		FailedPrecondition,
		Aborted,
		OutOfRange,
		Unimplemented,
		Internal,
		Unavailable,
		DataLoss,
		Unauthenticated,
	].{

		## Maps an `RpcErrorCode` to its canonical wire integer (`1..16`).
		wire_number : RpcErrorCode -> U8
		wire_number = |code| match code {
			Cancelled => 1
			Unknown => 2
			InvalidArgument => 3
			DeadlineExceeded => 4
			NotFound => 5
			AlreadyExists => 6
			PermissionDenied => 7
			ResourceExhausted => 8
			FailedPrecondition => 9
			Aborted => 10
			OutOfRange => 11
			Unimplemented => 12
			Internal => 13
			Unavailable => 14
			DataLoss => 15
			Unauthenticated => 16
		}

		## Parses a wire integer (`1..16`) into an `RpcErrorCode`.
		from_wire_number : U8 -> Try(RpcErrorCode, Str)
		from_wire_number = |n| match n {
			1 => Ok(Cancelled)
			2 => Ok(Unknown)
			3 => Ok(InvalidArgument)
			4 => Ok(DeadlineExceeded)
			5 => Ok(NotFound)
			6 => Ok(AlreadyExists)
			7 => Ok(PermissionDenied)
			8 => Ok(ResourceExhausted)
			9 => Ok(FailedPrecondition)
			10 => Ok(Aborted)
			11 => Ok(OutOfRange)
			12 => Ok(Unimplemented)
			13 => Ok(Internal)
			14 => Ok(Unavailable)
			15 => Ok(DataLoss)
			16 => Ok(Unauthenticated)
			_ => Err("invalid RpcErrorCode wire number: ${U8.to_str(n)}")
		}

		## Returns the canonical snake_case string name (e.g. `"not_found"`).
		to_str : RpcErrorCode -> Str
		to_str = |code| match code {
			Cancelled => "cancelled"
			Unknown => "unknown"
			InvalidArgument => "invalid_argument"
			DeadlineExceeded => "deadline_exceeded"
			NotFound => "not_found"
			AlreadyExists => "already_exists"
			PermissionDenied => "permission_denied"
			ResourceExhausted => "resource_exhausted"
			FailedPrecondition => "failed_precondition"
			Aborted => "aborted"
			OutOfRange => "out_of_range"
			Unimplemented => "unimplemented"
			Internal => "internal"
			Unavailable => "unavailable"
			DataLoss => "data_loss"
			Unauthenticated => "unauthenticated"
		}

		## Parses a canonical string name (case-insensitive) or numeric wire
		## code (`"1".."16"`) into an `RpcErrorCode`.
		from_str : Str -> Try(RpcErrorCode, Str)
		from_str = |raw| {
			trimmed = to_ascii_lower(Str.trim(raw))
			match U8.from_str(trimmed) {
				Ok(num) => from_wire_number(num)
				Err(_) => match trimmed {
					"cancelled" => Ok(Cancelled)
					"unknown" => Ok(Unknown)
					"invalid_argument" => Ok(InvalidArgument)
					"deadline_exceeded" => Ok(DeadlineExceeded)
					"not_found" => Ok(NotFound)
					"already_exists" => Ok(AlreadyExists)
					"permission_denied" => Ok(PermissionDenied)
					"resource_exhausted" => Ok(ResourceExhausted)
					"failed_precondition" => Ok(FailedPrecondition)
					"aborted" => Ok(Aborted)
					"out_of_range" => Ok(OutOfRange)
					"unimplemented" => Ok(Unimplemented)
					"internal" => Ok(Internal)
					"unavailable" => Ok(Unavailable)
					"data_loss" => Ok(DataLoss)
					"unauthenticated" => Ok(Unauthenticated)
					_ => Err("unknown RpcErrorCode: ${raw}")
				}
			}
		}

		## Maps an `RpcErrorCode` to its canonical HTTP status code.
		to_http_status : RpcErrorCode -> U16
		to_http_status = |code| match code {
			Cancelled => 499
			Unknown => 500
			InvalidArgument => 400
			DeadlineExceeded => 504
			NotFound => 404
			AlreadyExists => 409
			PermissionDenied => 403
			ResourceExhausted => 429
			FailedPrecondition => 400
			Aborted => 409
			OutOfRange => 400
			Unimplemented => 501
			Internal => 500
			Unavailable => 503
			DataLoss => 500
			Unauthenticated => 401
		}

		## Maps a non-200 HTTP status code to the corresponding `RpcErrorCode`.
		from_http_status : U16 -> RpcErrorCode
		from_http_status = |status| match status {
			499 => Cancelled
			400 => InvalidArgument
			422 => InvalidArgument
			408 => DeadlineExceeded
			504 => DeadlineExceeded
			404 => NotFound
			409 => AlreadyExists
			403 => PermissionDenied
			429 => ResourceExhausted
			412 => FailedPrecondition
			416 => OutOfRange
			501 => Unimplemented
			500 => Internal
			502 => Unavailable
			503 => Unavailable
			401 => Unauthenticated
			_ =>
				if status >= 400 and status <= 499 {
					FailedPrecondition
				} else if status >= 500 and status <= 599 {
					Internal
				} else {
					Unknown
				}
		}

		is_eq : RpcErrorCode, RpcErrorCode -> Bool
		is_eq = |a, b| wire_number(a) == wire_number(b)
	}

	## A typed Skir error detail serialized onto an `RpcError`.
	PackedErrorDetail := {
		type_id : Str,
		payload : List(U8),
	}.{
		is_eq : PackedErrorDetail, PackedErrorDetail -> Bool
		is_eq = |a, b| a.type_id == b.type_id and a.payload == b.payload
	}

	## Computes the deterministic cross-language `type_id` string for any Skir
	## `Serializer(a)` (e.g. `"record:errors.skir:QuotaFailure"` or
	## `"primitive:string"`).
	type_id_for_serializer : InternalSerializer.Serializer(a) -> Str
	type_id_for_serializer = |serializer| {
		td_jv = InternalSerializer.type_descriptor_to_json_value(serializer.type_descriptor())
		match td_jv {
			JObject(entries) => match InternalJson.find_field(entries, "type") {
				Ok(JObject(type_entries)) => {
					kind = match InternalJson.find_field(type_entries, "kind") {
						Ok(JString(k)) => k
						_ => "unknown"
					}
					match InternalJson.find_field(type_entries, "value") {
						Ok(JString(v)) => "${kind}:${v}"
						Ok(other_jv) => "${kind}:${InternalJson.format_compact(other_jv)}"
						Err(_) => "${kind}:"
					}
				}
				_ => "unknown"
			}
			_ => "unknown"
		}
	}

	append_u16_be : List(U8), U16 -> List(U8)
	append_u16_be = |buf, v|
		buf
			.append(U16.to_u8_wrap(U16.shr_zf_wrap(v, 8)))
			.append(U16.to_u8_wrap(v))

	append_u32_be : List(U8), U32 -> List(U8)
	append_u32_be = |buf, v|
		buf
			.append(U32.to_u8_wrap(U32.shr_zf_wrap(v, 24)))
			.append(U32.to_u8_wrap(U32.shr_zf_wrap(v, 16)))
			.append(U32.to_u8_wrap(U32.shr_zf_wrap(v, 8)))
			.append(U32.to_u8_wrap(v))

	read_u16_be : List(U8), U64 -> Try(U16, Str)
	read_u16_be = |bytes, pos| {
		b0 = List.get(bytes, pos) ? |_| "unexpected EOF reading u16"
		b1 = List.get(bytes, pos + 1) ? |_| "unexpected EOF reading u16"
		Ok(U16.bitwise_or(U16.shl_wrap(U8.to_u16(b0), 8), U8.to_u16(b1)))
	}

	read_u32_be : List(U8), U64 -> Try(U32, Str)
	read_u32_be = |bytes, pos| {
		b0 = List.get(bytes, pos) ? |_| "unexpected EOF reading u32"
		b1 = List.get(bytes, pos + 1) ? |_| "unexpected EOF reading u32"
		b2 = List.get(bytes, pos + 2) ? |_| "unexpected EOF reading u32"
		b3 = List.get(bytes, pos + 3) ? |_| "unexpected EOF reading u32"
		v0 = U32.shl_wrap(U8.to_u32(b0), 24)
		v1 = U32.shl_wrap(U8.to_u32(b1), 16)
		v2 = U32.shl_wrap(U8.to_u32(b2), 8)
		v3 = U8.to_u32(b3)
		Ok(U32.bitwise_or(U32.bitwise_or(v0, v1), U32.bitwise_or(v2, v3)))
	}

	## Structured SkirRPC error carrying a canonical `RpcErrorCode`, human-readable
	## message, optional typed Skir error details, and optional response headers.
	RpcError := {
		code : RpcErrorCode,
		message : Str,
		details : List(PackedErrorDetail),
		headers : Headers,
	}.{

		## Constructs an `RpcError` with the given code and message.
		new : RpcErrorCode, Str -> RpcError
		new = |code, message| {
			code,
			message,
			details: [],
			headers: Headers.empty,
		}

		## Returns a copy of this `RpcError` with the given headers attached.
		with_headers : RpcError, Headers -> RpcError
		with_headers = |err, hdrs| { ..err, headers: hdrs }

		## Returns a copy of this `RpcError` with the given raw details list.
		with_details : RpcError, List(PackedErrorDetail) -> RpcError
		with_details = |err, new_details| { ..err, details: new_details }

		## Attaches a typed Skir error detail (any struct, enum, or primitive)
		## serialized as UTF-8 dense JSON with its deterministic cross-language
		## `type_id`.
		with_detail : RpcError, InternalSerializer.Serializer(a), a -> RpcError
		with_detail = |err, serializer, value| {
			tid = type_id_for_serializer(serializer)
			payload = Str.to_utf8(serializer.to_dense_json(value))
			detail : PackedErrorDetail
			detail = { type_id: tid, payload }
			{ ..err, details: List.append(err.details, detail) }
		}

		## Extracts the first typed error detail matching `serializer`, decoded
		## with `keep_unrecognized_values = True`.
		get_detail : RpcError, InternalSerializer.Serializer(a) -> InternalSerializer.Option(a)
		get_detail = |err, serializer| {
			target_id = type_id_for_serializer(serializer)
			for d in err.details {
				if d.type_id == target_id {
					match serializer.from_bytes_keep_unrecognized(d.payload) {
						Ok(val) => {
							return Some(val)
						}
						Err(_) => {}
					}
				}
			}
			None
		}

		## Extracts all typed error details matching `serializer`, decoded with
		## `keep_unrecognized_values = True`.
		get_details : RpcError, InternalSerializer.Serializer(a) -> List(a)
		get_details = |err, serializer| {
			target_id = type_id_for_serializer(serializer)
			var $out = []
			for d in err.details {
				if d.type_id == target_id {
					match serializer.from_bytes_keep_unrecognized(d.payload) {
						Ok(val) => {
							$out = List.append($out, val)
						}
						Err(_) => {}
					}
				}
			}
			$out
		}

		## Computes the deterministic cross-language `type_id` for a `Serializer`.
		type_id_for : InternalSerializer.Serializer(a) -> Str
		type_id_for = |serializer| type_id_for_serializer(serializer)

		## Encodes a list of `PackedErrorDetail` into the canonical SkirRPC
		## binary wire format:
		## `[count: u16 BE]` followed by `count` entries of
		## `[typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload]`.
		encode_details_binary : List(PackedErrorDetail) -> List(U8)
		encode_details_binary = |details| {
			count = U64.to_u16_wrap(List.len(details))
			var $buf = append_u16_be(List.with_capacity(16), count)
			for d in details {
				tid_bytes = Str.to_utf8(d.type_id)
				tid_len = U64.to_u16_wrap(List.len(tid_bytes))
				pay_len = U64.to_u32_wrap(List.len(d.payload))
				$buf = append_u16_be($buf, tid_len)
				$buf = List.concat($buf, tid_bytes)
				$buf = append_u32_be($buf, pay_len)
				$buf = List.concat($buf, d.payload)
			}
			$buf
		}

		## Decodes a binary-packed `PackedErrorDetail` list.
		decode_details_binary : List(U8) -> Try(List(PackedErrorDetail), Str)
		decode_details_binary = |bytes| {
			total = List.len(bytes)
			if total == 0 {
				return Ok([])
			}
			count_u16 = read_u16_be(bytes, 0)?
			count = U16.to_u64(count_u16)
			var $pos = 2.U64
			var $out = List.with_capacity(count)
			var $i = 0.U64
			while $i < count {
				tid_len_u16 = read_u16_be(bytes, $pos)?
				$pos = $pos + 2
				tid_len = U16.to_u64(tid_len_u16)
				if $pos + tid_len > total {
					return Err("truncated error detail type_id")
				}
				tid_bytes = List.sublist(bytes, { start: $pos, len: tid_len })
				$pos = $pos + tid_len
				pay_len_u32 = read_u32_be(bytes, $pos)?
				$pos = $pos + 4
				pay_len = U32.to_u64(pay_len_u32)
				if $pos + pay_len > total {
					return Err("truncated error detail payload")
				}
				payload = List.sublist(bytes, { start: $pos, len: pay_len })
				$pos = $pos + pay_len
				$out = List.append($out, { type_id: Str.from_utf8_lossy(tid_bytes), payload })
				$i = $i + 1
			}
			Ok($out)
		}

		## Encodes a list of `PackedErrorDetail` into a Base64 string for the
		## `skir-error-details-bin` header or the `0x02` End-Of-Stream envelope.
		encode_details_base64 : List(PackedErrorDetail) -> Str
		encode_details_base64 = |details|
			if List.is_empty(details) {
				""
			} else {
				InternalJson.encode_base64(encode_details_binary(details))
			}

		## Decodes a Base64-encoded `PackedErrorDetail` list.
		decode_details_base64 : Str -> Try(List(PackedErrorDetail), Str)
		decode_details_base64 = |b64| {
			if Str.is_empty(Str.trim(b64)) {
				return Ok([])
			}
			raw = InternalJson.decode_base64(b64)?
			decode_details_binary(raw)
		}

		## Percent-encodes a message string for the `skir-message` HTTP header.
		percent_encode_message : Str -> Str
		percent_encode_message = |msg| encode_header_message(msg)

		## Percent-decodes a `skir-message` HTTP header value.
		percent_decode_message : Str -> Str
		percent_decode_message = |msg| InternalRpc.percent_decode(msg)

		## Encodes this `RpcError` into canonical SkirRPC HTTP headers
		## (`skir-status`, `skir-message`, and `skir-error-details-bin` when
		## details are present).
		to_http_headers : RpcError -> Headers
		to_http_headers = |err| {
			h1 = Headers.empty.set("skir-status", U8.to_str(RpcErrorCode.wire_number(err.code)))
			h2 =
				if Str.is_empty(err.message) {
					h1
				} else {
					h1.set("skir-message", percent_encode_message(err.message))
				}
			if List.is_empty(err.details) {
				h2
			} else {
				h2.set("skir-error-details-bin", encode_details_base64(err.details))
			}
		}

		## Decodes an `RpcError` from an HTTP status code, response `Headers`,
		## and fallback body text (checking `skir-status`, `skir-message`, and
		## `skir-error-details-bin`).
		from_http_headers : U16, Headers, Str -> RpcError
		from_http_headers = |http_status, hdrs, fallback_body| {
			code = match Headers.get(hdrs, "skir-status") {
				Some(raw_status) => match RpcErrorCode.from_str(raw_status) {
					Ok(c) => c
					Err(_) => RpcErrorCode.from_http_status(http_status)
				}
				None => RpcErrorCode.from_http_status(http_status)
			}
			message = match Headers.get(hdrs, "skir-message") {
				Some(raw_msg) => percent_decode(raw_msg)
				None => fallback_body
			}
			details = match Headers.get(hdrs, "skir-error-details-bin") {
				Some(b64) => match decode_details_base64(b64) {
					Ok(ds) => ds
					Err(_) => []
				}
				None => []
			}
			{
				code,
				message,
				details,
				headers: hdrs,
			}
		}

		is_eq : RpcError, RpcError -> Bool
		is_eq = |a, b|
			a.code == b.code
				and a.message == b.message
				and a.details == b.details
				and a.headers == b.headers
	}
}

# =============================================================================
# Unit Tests for InternalRpc (Headers, RpcErrorCode, RpcError, Details, Encoding)
# =============================================================================

# 1. Headers: case-insensitive, multi-value, set vs append, overridden_with, merged_with
expect {
	h0 = InternalRpc.Headers.empty
	h1 =
		h0
			.set("Content-Type", "application/json")
			.append("X-Custom", "one")
			.append("x-custom", "two")
			.set("Authorization", "Bearer abc")

	h2 = h1.set("X-CUSTOM", "replaced")
	h3 = h1.delete("authorization")

	overrides =
		InternalRpc.Headers.empty
			.append("X-Custom", "override-a")
			.append("x-custom", "override-b")
			.set("X-New", "yes")
	overridden = h1.overridden_with(overrides)
	merged = h1.merged_with(InternalRpc.Headers.from_list([("X-Custom", "three")]))

	h0.is_empty()
		and !h1.is_empty()
		and h1.contains("CONTENT-TYPE")
		and h1.get("content-type") == Some("application/json")
		and h1.get("x-custom") == Some("one")
		and h1.get_all("X-Custom") == ["one", "two"]
		and h2.get_all("x-custom") == ["replaced"]
		and !h3.contains("Authorization")
		and overridden.get_all("x-custom") == ["override-a", "override-b"]
		and overridden.get("x-new") == Some("yes")
		and overridden.get("authorization") == Some("Bearer abc")
		and merged.get_all("x-custom") == ["one", "two", "three"]
		and InternalRpc.Headers.from_http_headers(h1.to_http_headers()) == h1
}

# 2. RpcErrorCode: all 16 canonical codes round-trip wire_number, to_str, and HTTP mappings
expect {
	all_codes : List(InternalRpc.RpcErrorCode)
	all_codes = [
		Cancelled,
		Unknown,
		InvalidArgument,
		DeadlineExceeded,
		NotFound,
		AlreadyExists,
		PermissionDenied,
		ResourceExhausted,
		FailedPrecondition,
		Aborted,
		OutOfRange,
		Unimplemented,
		Internal,
		Unavailable,
		DataLoss,
		Unauthenticated,
	]

	var $all_ok = List.len(all_codes) == 16
	var $expected_wire = 1.U8
	for c in all_codes {
		w = c.wire_number()
		s = c.to_str()
		if w != $expected_wire {
			$all_ok = False
		}
		if InternalRpc.RpcErrorCode.from_wire_number(w) != Ok(c) {
			$all_ok = False
		}
		if InternalRpc.RpcErrorCode.from_str(s) != Ok(c) {
			$all_ok = False
		}
		if InternalRpc.RpcErrorCode.from_str(U8.to_str(w)) != Ok(c) {
			$all_ok = False
		}
		$expected_wire = $expected_wire + 1
	}

	$all_ok
		and Try.is_err(InternalRpc.RpcErrorCode.from_wire_number(0))
		and Try.is_err(InternalRpc.RpcErrorCode.from_wire_number(17))
		and InternalRpc.RpcErrorCode.to_http_status(NotFound) == 404
		and InternalRpc.RpcErrorCode.to_http_status(Unauthenticated) == 401
		and InternalRpc.RpcErrorCode.to_http_status(PermissionDenied) == 403
		and InternalRpc.RpcErrorCode.to_http_status(ResourceExhausted) == 429
		and InternalRpc.RpcErrorCode.to_http_status(DeadlineExceeded) == 504
		and InternalRpc.RpcErrorCode.to_http_status(Unavailable) == 503
		and InternalRpc.RpcErrorCode.to_http_status(Cancelled) == 499
		and InternalRpc.RpcErrorCode.from_http_status(422) == InvalidArgument
		and InternalRpc.RpcErrorCode.from_http_status(408) == DeadlineExceeded
		and InternalRpc.RpcErrorCode.from_http_status(502) == Unavailable
		and InternalRpc.RpcErrorCode.from_http_status(418) == FailedPrecondition
		and InternalRpc.RpcErrorCode.from_http_status(599) == Internal
}

# 3. RpcError typed details, deterministic type_id, binary/Base64 packing, & HTTP headers
expect {
	str_ser = InternalSerializer.string_serializer()
	i32_ser = InternalSerializer.int32_serializer()
	opt_ser = InternalSerializer.optional_serializer(i32_ser)

	err =
		InternalRpc.RpcError.new(ResourceExhausted, "quota exceeded: 100% full 🚀")
			.with_detail(str_ser, "daily-api-limit")
			.with_detail(i32_ser, 42)
			.with_detail(str_ser, "second-reason")

	b64 = InternalRpc.RpcError.encode_details_base64(err.details)
	decoded_details = InternalRpc.RpcError.decode_details_base64(b64)

	hdrs = err.to_http_headers()
	rt_err = InternalRpc.RpcError.from_http_headers(429, hdrs, "fallback")

	InternalRpc.RpcError.type_id_for(str_ser) == "primitive:string"
		and InternalRpc.RpcError.type_id_for(opt_ser) == "optional:{\"kind\":\"primitive\",\"value\":\"int32\"}"
		and decoded_details == Ok(err.details)
		and rt_err.code == ResourceExhausted
		and rt_err.message == "quota exceeded: 100% full 🚀"
		and rt_err.get_detail(str_ser) == Some("daily-api-limit")
		and rt_err.get_details(str_ser) == ["daily-api-limit", "second-reason"]
		and rt_err.get_detail(i32_ser) == Some(42)
		and rt_err.get_detail(opt_ser) == None
}
