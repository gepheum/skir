app [Context, program] {
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	pf: platform "https://github.com/roc-lang/basic-webserver/releases/download/0.22.0/BM2BUXA8mwbcoKPUfRV8cLtsUdnsSBPwjNLPRUJQAQ7Q.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.0/8Msy4vFNFs37xzgyWhJPTe7eQsx6jcTYAnmA1FQXHmTb.tar.zst",
}

# Starts a SkirRPC service on http://localhost:8787/myapi
#
# Run with:
#   roc start_service.roc
#
# Run call_service.roc to call this service from another process.

import ./skirout/ServiceSkir
import ./skirout/UserSkir
import http.Header
import http.Method
import http.Response
import pf.Env
import pf.Path
import pf.Server
import pf.Sqlite
import pf.Stdout
import skir.Skir

Context : {
	service : Skir.EffectfulService(List(Header.Header)),
}

UserRow : {
	json : Str,
}

hex_nibble : U8 -> Try(U8, [InvalidHex])
hex_nibble = |b|
	if b >= '0' and b <= '9' {
		Ok(b - '0')
	} else if b >= 'a' and b <= 'f' {
		Ok(b - 'a' + 10)
	} else if b >= 'A' and b <= 'F' {
		Ok(b - 'A' + 10)
	} else {
		Err(InvalidHex)
	}

percent_decode : Str -> Str
percent_decode = |raw| {
	in_bytes = Str.to_utf8(raw)
	len = List.len(in_bytes)
	var $out = List.with_capacity(len)
	var $i = 0
	while $i < len {
		b = match List.get(in_bytes, $i) {
			Ok(v) => v
			Err(_) => 0
		}
		if b == '+' {
			$out = List.append($out, ' ')
			$i = $i + 1
		} else if b == '%' and ($i + 2) < len {
			b1 = match List.get(in_bytes, $i + 1) {
				Ok(v) => v
				Err(_) => 0
			}
			b2 = match List.get(in_bytes, $i + 2) {
				Ok(v) => v
				Err(_) => 0
			}
			match (hex_nibble(b1), hex_nibble(b2)) {
				(Ok(hi), Ok(lo)) => {
					$out = List.append($out, (hi * 16) + lo)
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

init! : () => Try({ config : Server.Config, context : Context }, [Exit(I64)])
init! = || {
	db_path = Path.join(Env.temp_dir!(), "skir_roc_example_users.db")
	db = match Sqlite.open!(Sqlite.default_config(db_path)) {
		Ok(d) => d
		Err(_) => return Err(Exit(1))
	}
	match Sqlite.execute!({
		db,
		query: "CREATE TABLE IF NOT EXISTS users (user_id INTEGER PRIMARY KEY, json TEXT NOT NULL)",
		params: {},
	}) {
		Ok({}) => {}
		Err(_) => return Err(Exit(1))
	}

	user_ser = UserSkir.User.serializer()

	skir_service =
		Skir.EffectfulService.empty()
			.add_method(
				ServiceSkir.add_user,
				|req, _headers| {
					if req.user.user_id == 0 {
						return Err(Skir.ServiceError.bad_request("invalid user id"))
					}
					json = user_ser.to_dense_json(req.user)
					match Sqlite.execute!({
						db,
						query: "INSERT OR REPLACE INTO users (user_id, json) VALUES (:user_id, :json)",
						params: { user_id: req.user.user_id, json },
					}) {
						Ok({}) => Ok(ServiceSkir.AddUserResponse.default)
						Err(err) => Err(Skir.ServiceError.internal(Str.inspect(err)))
					}
				},
			)
			.add_method(
				ServiceSkir.get_user,
				|req, _headers| {
					rows : List(UserRow)
					rows = match Sqlite.query_many!({
						db,
						query: "SELECT json FROM users WHERE user_id = :user_id",
						params: { user_id: req.user_id },
						limits: Sqlite.default_query_limits,
					}) {
						Ok(r) => r
						Err(err) => return Err(Skir.ServiceError.internal(Str.inspect(err)))
					}
					match List.first(rows) {
						Err(_) => Ok(ServiceSkir.GetUserResponse.new({ user: None }))
						Ok(row) =>
							match user_ser.from_json(row.json) {
								Ok(u) => Ok(ServiceSkir.GetUserResponse.new({ user: Some(u) }))
								Err(e) => Err(Skir.ServiceError.internal(e))
							}
					}
				},
			)

	_ = Stdout.line!("SkirRPC service listening on http://127.0.0.1:8787/myapi")

	Ok({
		config: Server.default_config.with_listen({ host: "127.0.0.1", port: 8787 }),
		context: { service: skir_service },
	})
}

respond! : Server.Request, Context => Try(Server.Outcome, [ServerErr(Str)])
respond! = |request, context| {
	match request.target() {
		Resource({ raw_path: "/", .. }) => {
			resp =
				Response.from_status(200)
					.add_header("Content-Type", "text/plain; charset=utf-8")
					.with_body(Str.to_utf8("Hello, World!"))
			Ok(Server.respond(resp))
		}
		Resource({ raw_path: "/myapi", raw_query }) => {
			req_body =
				if request.method() == Method.POST {
					bytes = match request.body().read_all!() {
						Ok(bs) => bs
						Err(err) => return Err(ServerErr(Str.inspect(err)))
					}
					Str.from_utf8_lossy(bytes)
				} else {
					match raw_query {
						Present(q) => percent_decode(q)
						Absent => ""
					}
				}
			raw_resp = context.service.handle_request!(req_body, request.headers())
			Ok(Server.respond(raw_resp.to_http_response()))
		}
		_ => {
			resp =
				Response.from_status(404)
					.add_header("Content-Type", "text/plain; charset=utf-8")
					.with_body(Str.to_utf8("Not Found"))
			Ok(Server.respond(resp))
		}
	}
}

shutdown! : Server.ShutdownReason, Context => Try({}, [Exit(I64)])
shutdown! = |_, _| Ok({})

program = {
	init!,
	respond!,
	shutdown!,
}
