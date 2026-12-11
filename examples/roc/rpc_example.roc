app [main!] {
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.6/BiMbsGRPyim8WhDfyiwhmDGxt4kqisY8x1ZwDC5eb7Po.tar.zst",
	skir_rpc: "https://github.com/gepheum/skir-roc-rpc/releases/download/v0.1.2/H3zPcuEuUGsWkupAC8TcgsGpYVrYeVePmVXrppoirBiG.tar.zst",
}

# Self-contained end-to-end SkirRPC example and `expect` test suite for Roc 0.1.0.
#
# Demonstrates and verifies:
#   - Embedded `Skir.Service` + `Skir.SimpleRpcClient`
#   - `SkirRpc.RpcServer` + `Skir.SimpleRpcClient` (HTTP/1.1 backward compat)
#   - `SkirRpc.RpcServer` + `SkirRpc.StreamingRpcClient` across all 4 RPC modes
#   - Error details (`InvalidUserDetail` serialized as JSON in `RpcError.detail`)
#   - Built-in health checking (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`)
#   - Server reflection (`?list`) and interactive Skir Studio (`?studio`)
#
# Run tests:
#   roc test rpc_example.roc
#
# Run demo:
#   roc rpc_example.roc

import ./skirout/ServiceSkir
import ./skirout/UserSkir
import http.Method as HttpMethod
import http.Request
import http.Response
import pf.Stdout
import skir.Skir
import skir_rpc.SkirRpc

seed_users : List(UserSkir.User)
seed_users = [
	UserSkir.tarzan,
	UserSkir.User.partial({
		user_id: 42,
		name: "John Doe",
		quote: "Coffee is just a socially acceptable form of rage.",
	}),
]

find_user : I64 -> Skir.Option(UserSkir.User)
find_user = |user_id| {
	for u in seed_users {
		if u.user_id == user_id {
			return Some(u)
		}
	}
	None
}

build_rpc_server : () -> SkirRpc.RpcServer({})
build_rpc_server = ||
	SkirRpc.RpcServer.with_options({
		base_path: "/myapi",
		enable_cors: True,
	})
		.set_health_status("users", Serving)
		.add_unary_method(
			ServiceSkir.get_user,
			|req, _ctx|
				Ok((
					ServiceSkir.GetUserResponse.new({ user: find_user(req.user_id) }),
					Skir.Headers.empty.set("x-served-by", "roc-rpc-server"),
				)),
		)
		.add_unary_method(
			ServiceSkir.add_user,
			|req, _ctx|
				if req.user.user_id <= 0 {
					Err(
						Skir.RpcError.new(InvalidArgument, "user_id must be positive")
							.with_detail(
								ServiceSkir.InvalidUserDetail.serializer().to_dense_json(
									ServiceSkir.InvalidUserDetail.new({
										field: "user_id",
										reason: "must be greater than 0",
									}),
								),
							),
					)
				} else {
					Ok((
						ServiceSkir.AddUserResponse.default,
						Skir.Headers.empty.set("x-added-user-id", I64.to_str(req.user.user_id)),
					))
				},
		)
		.add_response_streaming_method(
			ServiceSkir.watch_users,
			|req, _ctx| {
				ts = Skir.Timestamp.from_unix_seconds(1744974198.0)
				events =
					if req.include_existing {
						List.map(
							seed_users,
							|u| ServiceSkir.UserAddedEvent.new({ user: u, added_at: ts }),
						)
					} else {
						[]
					}
				Ok((
					events,
					Skir.Headers.empty.set("x-event-count", U64.to_str(List.len(events))),
				))
			},
		)
		.add_request_streaming_method(
			ServiceSkir.batch_add_users,
			|users, _ctx| {
				ids = List.map(users, |u| u.user_id)
				count : I32
				count = U64.to_i32_wrap(List.len(ids))
				Ok((
					ServiceSkir.BatchAddUsersSummary.new({
						added_count: count,
						user_ids: ids,
					}),
					Skir.Headers.empty.set("x-batch-size", I32.to_str(count)),
				))
			},
		)
		.add_bidi_streaming_method(
			ServiceSkir.support_chat,
			|msgs, _ctx| {
				replies = List.map(
					msgs,
					|m|
						ServiceSkir.ChatMessage.new({
							sender: "support-bot",
							text: "Echo: ${m.text}",
						}),
				)
				Ok((
					replies,
					Skir.Headers.empty.set("x-reply-count", U64.to_str(List.len(replies))),
				))
			},
		)

# 1. Embedded Skir.Service + Skir.SimpleRpcClient round-trip
expect {
	svc =
		Skir.Service.empty()
			.add_stateless_rpc_method(
				ServiceSkir.get_user,
				|req, _meta| Ok(ServiceSkir.GetUserResponse.new({ user: find_user(req.user_id) })),
			)
	client = match Skir.SimpleRpcClient.new("http://127.0.0.1:8787/myapi") {
		Ok(c) => c
		Err(e) => crash e
	}
	http_req = client.build_request(
		ServiceSkir.get_user,
		ServiceSkir.GetUserRequest.new({ user_id: 123 }),
		{},
	)
	(raw_resp, _) = svc.handle_request(Str.from_utf8_lossy(Request.body(http_req)), {}, {})
	decoded = Skir.SimpleRpcClient.decode_response(
		ServiceSkir.get_user,
		raw_resp.to_http_response(),
		True,
	)
	decoded == Ok(ServiceSkir.GetUserResponse.new({ user: Some(UserSkir.tarzan) }))
}

# 2. Full RpcServer + SimpleRpcClient + StreamingRpcClient (all 4 modes, error details, health)
expect {
	server = build_rpc_server()
	dispatch = |req| server.handle_http_request(req, {})

	# 2a. Backward-compatible SimpleRpcClient against RpcServer
	simple_client = match Skir.SimpleRpcClient.new("http://127.0.0.1:8787/myapi") {
		Ok(c) => c
		Err(e) => crash e
	}
	simple_req = simple_client.build_request(
		ServiceSkir.get_user,
		ServiceSkir.GetUserRequest.new({ user_id: 123 }),
		{},
	)
	simple_ok =
		Skir.SimpleRpcClient.decode_response(ServiceSkir.get_user, dispatch(simple_req), True)
			== Ok(ServiceSkir.GetUserResponse.new({ user: Some(UserSkir.tarzan) }))

	# 2b. StreamingRpcClient across all 4 RPC modes
	client = match SkirRpc.StreamingRpcClient.new("http://127.0.0.1:8787/myapi") {
		Ok(c) => c
		Err(e) => crash e
	}

	# Unary GetUser + trailer check
	unary_ok = match client.build_unary_request(
		ServiceSkir.get_user,
		ServiceSkir.GetUserRequest.new({ user_id: 42 }),
		{ timeout_ms: Some(5_000) },
	) {
		Ok(req) => match client.decode_unary_response(ServiceSkir.get_user, dispatch(req), {}) {
			Ok(res) =>
				res.value.user != None
					and res.trailers.get("x-served-by") == Some("roc-rpc-server")
			Err(_) => False
		}
		Err(_) => False
	}

	# Structured error detail (InvalidUserDetail JSON in RpcError.detail)
	err_detail_ok = match client.build_unary_request(
		ServiceSkir.add_user,
		ServiceSkir.AddUserRequest.new({
			user: UserSkir.User.partial({ user_id: 0, name: "Invalid" }),
		}),
		{},
	) {
		Ok(req) => match client.decode_unary_response(ServiceSkir.add_user, dispatch(req), {}) {
			Err(e) =>
				e.code == InvalidArgument
					and ServiceSkir.InvalidUserDetail.serializer().from_json(e.detail)
						== Ok(
							ServiceSkir.InvalidUserDetail.new({
								field: "user_id",
								reason: "must be greater than 0",
							}),
						)
			Ok(_) => False
		}
		Err(_) => False
	}

	# Response-streaming: WatchUsers
	watch_ok = match client.build_response_streaming_request(
		ServiceSkir.watch_users,
		ServiceSkir.WatchUsersRequest.new({ include_existing: True }),
		{},
	) {
		Ok(req) => match client.decode_response_streaming_response(ServiceSkir.watch_users, dispatch(req), {}) {
			Ok(res) =>
				List.len(res.value) == 2
					and res.trailers.get("x-event-count") == Some("2")
			Err(_) => False
		}
		Err(_) => False
	}

	# Request-streaming: BatchAddUsers
	batch_ok = match client.build_request_streaming_request(
		ServiceSkir.batch_add_users,
		[
			UserSkir.User.partial({ user_id: 201, name: "Alice" }),
			UserSkir.User.partial({ user_id: 202, name: "Bob" }),
		],
		{},
	) {
		Ok(req) => match client.decode_request_streaming_response(ServiceSkir.batch_add_users, dispatch(req), {}) {
			Ok(res) =>
				res.value.added_count == 2
					and res.value.user_ids == [201, 202]
					and res.trailers.get("x-batch-size") == Some("2")
			Err(_) => False
		}
		Err(_) => False
	}

	# Bidi-streaming: SupportChat
	bidi_ok = match client.build_bidi_streaming_request(
		ServiceSkir.support_chat,
		[
			ServiceSkir.ChatMessage.new({ sender: "alice", text: "hi" }),
			ServiceSkir.ChatMessage.new({ sender: "alice", text: "bye" }),
		],
		{},
	) {
		Ok(req) => match client.decode_bidi_streaming_response(ServiceSkir.support_chat, dispatch(req), {}) {
			Ok(res) =>
				res.value
					== [
						ServiceSkir.ChatMessage.new({ sender: "support-bot", text: "Echo: hi" }),
						ServiceSkir.ChatMessage.new({ sender: "support-bot", text: "Echo: bye" }),
					]
			Err(_) => False
		}
		Err(_) => False
	}

	# Built-in Health Check (-1), Watch (-2), and GET /myapi/healthz?service=users
	health_check_ok = match client.build_unary_request(SkirRpc.health_check_method, "users", {}) {
		Ok(req) => match client.decode_unary_response(SkirRpc.health_check_method, dispatch(req), {}) {
			Ok(res) => res.value == "SERVING"
			Err(_) => False
		}
		Err(_) => False
	}
	healthz_resp = dispatch(
		Request.from_method(HttpMethod.GET).with_uri("http://127.0.0.1:8787/myapi/healthz?service=users"),
	)
	healthz_ok =
		Response.status(healthz_resp) == 200
			and Str.from_utf8_lossy(Response.body(healthz_resp)) == "SERVING"

	# ?list & ?studio
	list_resp = dispatch(
		Request.from_method(HttpMethod.GET).with_uri("http://127.0.0.1:8787/myapi?list"),
	)
	list_body = Str.from_utf8_lossy(Response.body(list_resp))
	studio_resp = dispatch(
		Request.from_method(HttpMethod.GET).with_uri("http://127.0.0.1:8787/myapi?studio"),
	)
	reflection_ok =
		Str.contains(list_body, "WatchUsers")
			and Str.contains(list_body, "BatchAddUsers")
			and Str.contains(list_body, "SupportChat")
			and Str.contains(Str.from_utf8_lossy(Response.body(studio_resp)), "<skir-studio-app>")

	simple_ok
		and unary_ok
		and err_detail_ok
		and watch_ok
		and batch_ok
		and bidi_ok
		and health_check_ok
		and healthz_ok
		and reflection_ok
}

main! = |_args| {
	server = build_rpc_server()
	client = SkirRpc.StreamingRpcClient.new("http://127.0.0.1:8787/myapi") ? InvalidServiceUrl
	in_process_send! = |req| Ok(server.handle_http_request(req, {}))

	health = match client.check_health!(in_process_send!, "users", {}) {
		Ok(s) => s
		Err(e) => crash e.message
	}
	Stdout.line!("In-process health('users'): ${Str.inspect(health)}")?

	got = match client.invoke_unary!(
		in_process_send!,
		ServiceSkir.get_user,
		ServiceSkir.GetUserRequest.new({ user_id: 123 }),
		{},
	) {
		Ok(r) => r
		Err(e) => crash e.message
	}
	Stdout.line!("In-process GetUser(123): ${Str.inspect(got.value)}")?

	chat = match client.invoke_bidi_streaming!(
		in_process_send!,
		ServiceSkir.support_chat,
		[ServiceSkir.ChatMessage.new({ sender: "alice", text: "Hello from Roc!" })],
		{},
	) {
		Ok(r) => r
		Err(e) => crash e.message
	}
	Stdout.line!("In-process SupportChat: ${Str.inspect(chat.value)}")?
	Ok({})
}
