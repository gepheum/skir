app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.4/FkSHBRfa7RTGSmmh2MYSk8NZZgoSVxiLMqx7GfWkR9Hx.tar.zst",
}

# Code snippets showing how to use Roc-generated Skir types.
#
# Run with:
#   roc snippets.roc

import ./skirout/UserSkir
import pf.Stdout
import skir.Skir

assert_true : Bool, Str -> {}
assert_true = |cond, msg| {
	if !cond {
		crash msg
	}
	{}
}

get_subscription_info_text : UserSkir.SubscriptionStatus -> Str
get_subscription_info_text = |status|
	# Exhaustive pattern matching on the nominal tag union `SubscriptionStatus`.
	# The Roc compiler rejects this `match` at compile time if any variant is omitted.
	match status {
		Unknown(_) => "Unknown subscription status"
		Free => "Free user"
		Premium => "Premium user"
		Trial(t) => "On trial since ${t.start_time.to_iso8601()}"
	}

main! = |_args| {
	# =========================================================================
	# STRUCTS
	# =========================================================================
	#
	# For every struct S in the .skir file, skir generates an immutable nominal
	# record `S` inside `<Module>Skir`.
	#
	# By default, `User.new({ ... })` requires ALL fields of the struct to be
	# specified at compile time.

	john = UserSkir.User.new({
		user_id: 42,
		name: "John Doe",
		quote: "Coffee is just a socially acceptable form of rage.",
		pets: [
			UserSkir.User_Pet.new({
				name: "Dumbo",
				height_in_meters: 1.0,
				picture: "🐘",
			}),
		],
		subscription_status: Free,
		# foo: "bar",
		# ^ Does not compile: 'foo' is not a field of User
	})

	assert_true(john.name == "John Doe", "john.name")

	# With `User.partial({ ... })`, you don't need to specify all the fields of
	# the struct. Omitted fields are initialized to their default values.
	jane = UserSkir.User.partial({
		user_id: 43,
		name: "Jane Doe",
	})

	assert_true(jane.quote == "", "jane.quote")
	assert_true(List.is_empty(jane.pets), "jane.pets")

	# `User.default` holds the default instance of User.
	assert_true(UserSkir.User.default == UserSkir.User.partial({}), "User.default")

	# Use Roc's record update syntax `{ ..jane, ... }` to create a modified copy
	# of an immutable struct while keeping unspecified fields unchanged.
	evil_jane : UserSkir.User
	evil_jane = {
		..jane,
		name: "Evil Jane",
		quote: "I am Evil Jane.",
	}
	assert_true(evil_jane.user_id == 43, "evil_jane.user_id")
	assert_true(evil_jane.name == "Evil Jane", "evil_jane.name")
	assert_true(evil_jane.quote == "I am Evil Jane.", "evil_jane.quote")

	# =========================================================================
	# ENUMS
	# =========================================================================

	john_status : UserSkir.SubscriptionStatus
	john_status = Free

	jane_status : UserSkir.SubscriptionStatus
	jane_status = Premium

	joly_status = UserSkir.SubscriptionStatus.unknown

	# Pass the wrapped payload directly to the variant tag `Trial(...)`.
	trial_start = Skir.Timestamp.from_unix_seconds(1744974198.0)
	roni_status = UserSkir.SubscriptionStatus.Trial(
		UserSkir.SubscriptionStatus_Trial.new({
			start_time: trial_start,
		}),
	)

	# Because `SubscriptionStatus_Trial` is a nominal record, you can also pass a
	# record literal directly to `Trial({ ... })`.
	assert_true(
		roni_status
			== UserSkir.SubscriptionStatus.Trial({
				start_time: trial_start,
			}),
		"Trial literal",
	)

	# =========================================================================
	# CONDITIONS ON ENUMS
	# =========================================================================

	assert_true(john_status.kind() == Free, "john_status.kind")
	assert_true(jane_status.kind() == Premium, "jane_status.kind")
	assert_true(joly_status.kind() == Unknown, "joly_status.kind")
	assert_true(roni_status.kind() == Trial, "roni_status.kind")

	assert_true(get_subscription_info_text(john_status) == "Free user", "info Free")
	assert_true(get_subscription_info_text(jane_status) == "Premium user", "info Premium")
	assert_true(get_subscription_info_text(joly_status) == "Unknown subscription status", "info Unknown")
	assert_true(Str.starts_with(get_subscription_info_text(roni_status), "On trial since "), "info Trial")

	# =========================================================================
	# SERIALIZATION & DESERIALIZATION
	# =========================================================================

	serializer = UserSkir.User.serializer()

	# Serialize `john` to dense JSON.
	# With dense JSON, structs are encoded as JSON arrays.
	john_dense_json = serializer.to_dense_json(john)
	assert_true(Str.starts_with(john_dense_json, "["), "dense JSON array")

	# Serialize `john` to readable JSON.
	john_readable_json = serializer.to_readable_json(john)
	Stdout.line!(john_readable_json)?

	# Use `from_json` and `from_bytes` to deserialize.
	assert_true(serializer.from_json(john_dense_json) == Ok(john), "from dense JSON")
	assert_true(serializer.from_json(john_readable_json) == Ok(john), "from readable JSON")

	# Binary format starts with "skir" and is compact and fast.
	john_bytes = serializer.to_bytes(john)
	assert_true(serializer.from_bytes(john_bytes) == Ok(john), "from bytes")

	# =========================================================================
	# PRIMITIVE & COMPOSITE SERIALIZERS
	# =========================================================================

	assert_true(Skir.bool_serializer().to_dense_json(True) == "1", "bool")
	assert_true(Skir.int32_serializer().to_dense_json(3) == "3", "int32")
	assert_true(
		Skir.int64_serializer().to_dense_json(9223372036854775807) == "\"9223372036854775807\"",
		"int64",
	)
	assert_true(
		Skir.hash64_serializer().to_dense_json(18446744073709551615) == "\"18446744073709551615\"",
		"hash64",
	)
	assert_true(
		Skir.timestamp_serializer().to_dense_json(
			Skir.Timestamp.from_unix_seconds(1743682787.0),
		)
			== "1743682787000",
		"timestamp",
	)
	assert_true(Skir.string_serializer().to_dense_json("Foo") == "\"Foo\"", "string")
	assert_true(Skir.bytes_serializer().to_dense_json([1, 2, 3]) == "\"AQID\"", "bytes")

	opt_str = Skir.optional_serializer(Skir.string_serializer())
	assert_true(opt_str.to_dense_json(Some("foo")) == "\"foo\"", "optional Some")
	assert_true(opt_str.to_dense_json(None) == "null", "optional None")
	assert_true(
		Skir.array_serializer(Skir.bool_serializer()).to_dense_json([True, False]) == "[1,0]",
		"array",
	)

	# =========================================================================
	# CONSTANTS & REFLECTION
	# =========================================================================

	tarzan = UserSkir.tarzan
	assert_true(tarzan.name == "Tarzan", "tarzan")
	Stdout.line!(Str.inspect(tarzan))?

	user_td = serializer.type_descriptor()
	td_json = user_td.as_json_code()
	Stdout.line!(td_json)?

	assert_true(
		Skir.TypeDescriptor.parse_from_json_code(td_json) == Ok(user_td),
		"TypeDescriptor roundtrip",
	)

	Ok({})
}
