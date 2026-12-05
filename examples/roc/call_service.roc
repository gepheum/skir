app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.0/8Msy4vFNFs37xzgyWhJPTe7eQsx6jcTYAnmA1FQXHmTb.tar.zst",
}

# Sends RPCs to a SkirRPC service.
# See start_service.roc for how to start one.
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
	client = Skir.ServiceClient.new("http://localhost:8787/myapi") ? InvalidServiceUrl
	send! = |req| Http.send!(req, {})

	Stdout.line!("\nAbout to add 2 users: John Doe and Tarzan")?

	match client.invoke!(
		send!,
		ServiceSkir.add_user,
		ServiceSkir.AddUserRequest.new({
			user: UserSkir.User.partial({ user_id: 42, name: "John Doe" }),
		}),
		{},
	) {
		Ok(_) => {}
		Err(err) => {
			_ = Stderr.line!("RPC error: ${Str.inspect(err)}")
			return Err(Exit(1))
		}
	}

	match client.invoke!(
		send!,
		ServiceSkir.add_user,
		ServiceSkir.AddUserRequest.new({
			user: UserSkir.tarzan,
		}),
		{ headers: [{ name: "X-Foo", value: "hi" }] },
	) {
		Ok(_) => {}
		Err(err) => {
			_ = Stderr.line!("RPC error: ${Str.inspect(err)}")
			return Err(Exit(1))
		}
	}

	Stdout.line!("Done")?

	found_user = match client.invoke!(
		send!,
		ServiceSkir.get_user,
		ServiceSkir.GetUserRequest.new({ user_id: 123 }),
		{},
	) {
		Ok(resp) => resp
		Err(err) => {
			_ = Stderr.line!("RPC error: ${Str.inspect(err)}")
			return Err(Exit(1))
		}
	}

	Stdout.line!("Found user: ${Str.inspect(found_user)}")?
	Ok({})
}
