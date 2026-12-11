app [Context, program] {
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	pf: platform "https://github.com/roc-lang/basic-webserver/releases/download/0.22.0/BM2BUXA8mwbcoKPUfRV8cLtsUdnsSBPwjNLPRUJQAQ7Q.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.6/BiMbsGRPyim8WhDfyiwhmDGxt4kqisY8x1ZwDC5eb7Po.tar.zst",
	skir_rpc: "https://github.com/gepheum/skir-roc-rpc/releases/download/v0.1.2/H3zPcuEuUGsWkupAC8TcgsGpYVrYeVePmVXrppoirBiG.tar.zst",
}

# Standalone SkirRPC `RpcServer` (`skir-roc-rpc`) served via `basic-webserver`
# on http://127.0.0.1:8787/myapi.
#
# Supports all 4 RPC modes (Unary, Response-Streaming, Request-Streaming,
# Bidi-Streaming), error details (`InvalidUserDetail`), built-in health
# checks (`/myapi/healthz?service=users`, `skir.health.Check`, `skir.health.Watch`),
# `?list`, `?studio`, and HTTP/1.1 `SimpleRpcClient` interop.
#
# Run with:
#   roc standalone_server.roc

import ./skirout/ServiceSkir
import ./skirout/UserSkir
import http.Request
import http.Response
import pf.Server
import pf.Stdout
import skir.Skir
import skir_rpc.SkirRpc

Context : {
	server : SkirRpc.RpcServer({}),
}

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
		# 1. Unary: GetUser
		.add_unary_method(
			ServiceSkir.get_user,
			|req, _ctx|
				Ok((
					ServiceSkir.GetUserResponse.new({ user: find_user(req.user_id) }),
					Skir.Headers.empty.set("x-served-by", "roc-rpc-server"),
				)),
		)
		# 2. Unary: AddUser (with InvalidUserDetail JSON in RpcError.detail)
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
				} else if Str.is_empty(req.user.name) {
					Err(
						Skir.RpcError.new(InvalidArgument, "name must not be empty")
							.with_detail(
								ServiceSkir.InvalidUserDetail.serializer().to_dense_json(
									ServiceSkir.InvalidUserDetail.new({
										field: "name",
										reason: "must not be empty",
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
		# 3. Response-streaming: WatchUsers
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
		# 4. Request-streaming: BatchAddUsers
		.add_request_streaming_method(
			ServiceSkir.batch_add_users,
			|users, _ctx| {
				for u in users {
					if u.user_id <= 0 {
						return Err(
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
					}
				}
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
		# 5. Bidi-streaming: SupportChat
		.add_bidi_streaming_method(
			ServiceSkir.support_chat,
			|msgs, _ctx| {
				replies = List.map(
					msgs,
					|m|
						ServiceSkir.ChatMessage.new({
							sender: "support-bot",
							text: "Echo to ${m.sender}: ${m.text}",
						}),
				)
				Ok((
					replies,
					Skir.Headers.empty.set("x-reply-count", U64.to_str(List.len(replies))),
				))
			},
		)

init! : () => Try({ config : Server.Config, context : Context }, [Exit(I64)])
init! = || {
	rpc_server = build_rpc_server()
	_ = Stdout.line!("Standalone SkirRPC RpcServer listening on http://127.0.0.1:8787/myapi")
	_ = Stdout.line!("  Skir Studio:  http://127.0.0.1:8787/myapi?studio")
	_ = Stdout.line!("  Health check: http://127.0.0.1:8787/myapi/healthz?service=users")

	Ok({
		config: Server.default_config.with_listen({ host: "127.0.0.1", port: 8787 }),
		context: { server: rpc_server },
	})
}

respond! : Server.Request, Context => Try(Server.Outcome, [ServerErr(Str)])
respond! = |request, context| {
	uri = match request.target() {
		Resource({ raw_path, raw_query }) => match raw_query {
			Present(q) => "http://127.0.0.1:8787${raw_path}?${q}"
			Absent => "http://127.0.0.1:8787${raw_path}"
		}
		_ => "http://127.0.0.1:8787/"
	}

	body_bytes = match request.body().read_all!() {
		Ok(bs) => bs
		Err(err) => return Err(ServerErr(Str.inspect(err)))
	}

	http_req =
		Request.from_method(request.method())
			.with_uri(uri)
			.with_headers(request.headers())
			.with_body(body_bytes)

	http_resp : Response.Response
	http_resp = context.server.handle_http_request(http_req, {})
	Ok(Server.respond(http_resp))
}

shutdown! : Server.ShutdownReason, Context => Try({}, [Exit(I64)])
shutdown! = |_, _| Ok({})

program = {
	init!,
	respond!,
	shutdown!,
}
