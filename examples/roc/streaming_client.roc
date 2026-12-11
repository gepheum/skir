app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.6/BiMbsGRPyim8WhDfyiwhmDGxt4kqisY8x1ZwDC5eb7Po.tar.zst",
	skir_rpc: "https://github.com/gepheum/skir-roc-rpc/releases/download/v0.1.2/H3zPcuEuUGsWkupAC8TcgsGpYVrYeVePmVXrppoirBiG.tar.zst",
}

# Demonstrates `SkirRpc.StreamingRpcClient` against `standalone_server.roc`
# across unary RPCs, typed error details, all 3 streaming modes, and health checks.
#
# Start the server first in another terminal:
#   roc standalone_server.roc
#
# Then run this client:
#   roc streaming_client.roc

import ./skirout/ServiceSkir
import ./skirout/UserSkir
import pf.Http
import pf.Stderr
import pf.Stdout
import skir.Skir
import skir_rpc.SkirRpc

main! = |_args| {
	client = SkirRpc.StreamingRpcClient.with_options(
		"http://127.0.0.1:8787/myapi",
		{
			default_headers: Skir.Headers.empty.set("x-client", "roc-streaming"),
		},
	) ? InvalidServiceUrl

	send! = |req| match Http.send!(req, {}) {
		Ok(resp) => Ok(resp)
		Err(err) => Err(Str.inspect(err))
	}

	# 1. Built-in health check
	health = match client.check_health!(send!, "users", {}) {
		Ok(s) => s
		Err(err) => {
			_ = Stderr.line!("Health check failed: ${err.message}")
			return Err(Exit(1))
		}
	}
	Stdout.line!("Health status for 'users': ${Str.inspect(health)}")?

	# 2. Unary AddUser + GetUser
	match client.invoke_unary!(
		send!,
		ServiceSkir.add_user,
		ServiceSkir.AddUserRequest.new({ user: UserSkir.tarzan }),
		{ timeout_ms: Some(5_000) },
	) {
		Ok(res) =>
			Stdout.line!("AddUser trailer x-added-user-id: ${Str.inspect(res.trailers.get("x-added-user-id"))}")?
		Err(err) => {
			_ = Stderr.line!("AddUser failed: ${err.message}")
			return Err(Exit(1))
		}
	}

	got = match client.invoke_unary!(
		send!,
		ServiceSkir.get_user,
		ServiceSkir.GetUserRequest.new({ user_id: 123 }),
		{},
	) {
		Ok(res) => res
		Err(err) => {
			_ = Stderr.line!("GetUser failed: ${err.message}")
			return Err(Exit(1))
		}
	}
	Stdout.line!("Unary GetUser: ${Str.inspect(got.value)}")?

	# 3. Error detail (InvalidUserDetail JSON in RpcError.detail)
	invalid_user = UserSkir.User.partial({ user_id: 0, name: "Invalid" })
	match client.invoke_unary!(
		send!,
		ServiceSkir.add_user,
		ServiceSkir.AddUserRequest.new({ user: invalid_user }),
		{},
	) {
		Ok(_) => Stdout.line!("Unexpected success for invalid user")?
		Err(err) => {
			Stdout.line!("Caught expected RpcError: ${err.message}")?
			if !Str.is_empty(err.detail) {
				match ServiceSkir.InvalidUserDetail.serializer().from_json(err.detail) {
					Ok(detail) =>
						Stdout.line!("  Detail -> field=${detail.field}, reason=${detail.reason}")?
					Err(_) => Stdout.line!("  (invalid detail)")?
				}
			}
		}
	}

	# 4. Request-streaming: BatchAddUsers
	batch = [
		UserSkir.User.partial({ user_id: 201, name: "Alice" }),
		UserSkir.User.partial({ user_id: 202, name: "Bob" }),
	]
	batch_res = match client.invoke_request_streaming!(
		send!,
		ServiceSkir.batch_add_users,
		batch,
		{},
	) {
		Ok(res) => res
		Err(err) => {
			_ = Stderr.line!("BatchAddUsers failed: ${err.message}")
			return Err(Exit(1))
		}
	}
	Stdout.line!("BatchAddUsers summary: ${Str.inspect(batch_res.value)}")?

	# 5. Response-streaming: WatchUsers
	watch_res = match client.invoke_response_streaming!(
		send!,
		ServiceSkir.watch_users,
		ServiceSkir.WatchUsersRequest.new({ include_existing: True }),
		{},
	) {
		Ok(res) => res
		Err(err) => {
			_ = Stderr.line!("WatchUsers failed: ${err.message}")
			return Err(Exit(1))
		}
	}
	Stdout.line!("WatchUsers received ${U64.to_str(List.len(watch_res.value))} events")?

	# 6. Bidirectional-streaming: SupportChat
	chat_res = match client.invoke_bidi_streaming!(
		send!,
		ServiceSkir.support_chat,
		[
			ServiceSkir.ChatMessage.new({ sender: "alice", text: "Hello support!" }),
			ServiceSkir.ChatMessage.new({ sender: "alice", text: "Thanks!" }),
		],
		{},
	) {
		Ok(res) => res
		Err(err) => {
			_ = Stderr.line!("SupportChat failed: ${err.message}")
			return Err(Exit(1))
		}
	}
	Stdout.line!("SupportChat replies: ${Str.inspect(chat_res.value)}")?

	Ok({})
}
