app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.4/FkSHBRfa7RTGSmmh2MYSk8NZZgoSVxiLMqx7GfWkR9Hx.tar.zst",
}

# Lightweight HTTP/1.1 unary client (`Skir.SimpleRpcClient`).
# Works against BOTH the embedded `start_service.roc` (`EffectfulService`)
# and `standalone_server.roc` (`SkirRpc.RpcServer`).
#
# Run with:
#   roc call_service.roc

import ./skirout/ServiceSkir
import ./skirout/UserSkir
import pf.Http
import pf.Stderr
import pf.Stdout
import skir.Skir

main! = |_args| {
	client = Skir.SimpleRpcClient.new("http://127.0.0.1:8787/myapi") ? InvalidServiceUrl
	send! = |req| match Http.send!(req, {}) {
		Ok(resp) => Ok(resp)
		Err(err) => Err(Str.inspect(err))
	}

	Stdout.line!("\nAbout to add 2 users: John Doe and Tarzan")?

	match client.invoke_remote!(
		send!,
		ServiceSkir.add_user,
		ServiceSkir.AddUserRequest.new({
			user: UserSkir.User.partial({ user_id: 42, name: "John Doe" }),
		}),
		{},
	) {
		Ok(_) => {}
		Err(err) => {
			_ = Stderr.line!("RPC error: ${err.message}")
			return Err(Exit(1))
		}
	}

	match client.invoke_remote!(
		send!,
		ServiceSkir.add_user,
		ServiceSkir.AddUserRequest.new({
			user: UserSkir.tarzan,
		}),
		{ headers: Skir.Headers.empty.set("x-client", "roc-simple") },
	) {
		Ok(_) => {}
		Err(err) => {
			_ = Stderr.line!("RPC error: ${err.message}")
			return Err(Exit(1))
		}
	}

	Stdout.line!("Done")?

	found_user = match client.invoke_remote!(
		send!,
		ServiceSkir.get_user,
		ServiceSkir.GetUserRequest.new({ user_id: 123 }),
		{},
	) {
		Ok(resp) => resp
		Err(err) => {
			_ = Stderr.line!("RPC error: ${err.message}")
			return Err(Exit(1))
		}
	}

	Stdout.line!("Found user: ${Str.inspect(found_user)}")?
	Ok({})
}
