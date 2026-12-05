import InternalJson
import InternalSerializer
import http.Header
import http.Method as HttpMethod
import http.Request
import http.Response

## Runtime client library for Skir in Roc 0.1.0.
Skir :: [].{
	# =========================================================================
	# Core types (with associated functions & dot-methods)
	# =========================================================================

	Timestamp : InternalSerializer.Timestamp
	Option(a) : InternalSerializer.Option(a)
	Recursive(a) : InternalSerializer.Recursive(a)
	TypeDescriptor : InternalSerializer.TypeDescriptor
	Serializer(a) : InternalSerializer.Serializer(a)

	# =========================================================================
	# Bytes helpers
	# =========================================================================

	bytes_to_hex : List(U8) -> Str
	bytes_to_hex = |bs| InternalJson.encode_hex(bs)

	bytes_from_hex : Str -> Try(List(U8), Str)
	bytes_from_hex = |hex_str| InternalJson.decode_hex(hex_str)

	bytes_to_base64 : List(U8) -> Str
	bytes_to_base64 = |bs| InternalJson.encode_base64(bs)

	bytes_from_base64 : Str -> Try(List(U8), Str)
	bytes_from_base64 = |b64_str| InternalJson.decode_base64(b64_str)

	# =========================================================================
	# Primitive & composite serializers
	# =========================================================================

	bool_serializer : () -> Serializer(Bool)
	bool_serializer = InternalSerializer.bool_serializer

	int32_serializer : () -> Serializer(I32)
	int32_serializer = InternalSerializer.int32_serializer

	int64_serializer : () -> Serializer(I64)
	int64_serializer = InternalSerializer.int64_serializer

	hash64_serializer : () -> Serializer(U64)
	hash64_serializer = InternalSerializer.hash64_serializer

	float32_serializer : () -> Serializer(F32)
	float32_serializer = InternalSerializer.float32_serializer

	float64_serializer : () -> Serializer(F64)
	float64_serializer = InternalSerializer.float64_serializer

	timestamp_serializer : () -> Serializer(Timestamp)
	timestamp_serializer = InternalSerializer.timestamp_serializer

	string_serializer : () -> Serializer(Str)
	string_serializer = InternalSerializer.string_serializer

	bytes_serializer : () -> Serializer(List(U8))
	bytes_serializer = InternalSerializer.bytes_serializer

	optional_serializer : Serializer(a) -> Serializer(Option(a))
	optional_serializer = InternalSerializer.optional_serializer

	array_serializer : Serializer(a) -> Serializer(List(a))
	array_serializer = |inner| InternalSerializer.keyed_array_serializer(inner, "")

	# =========================================================================
	# SkirRPC: Method, ServiceError, RawResponse, Service, EffectfulService, ServiceClient
	# =========================================================================

	Method(req, resp) := {
		name : Str,
		number : I64,
		request_serializer : Serializer(req),
		response_serializer : Serializer(resp),
		doc : Str,
	}

	ServiceError := [
		HttpError({ status_code : U16, message : Str }),
		UnknownError(Str),
	].{
		bad_request : Str -> ServiceError
		bad_request = |msg| HttpError({ status_code: 400, message: msg })

		unauthorized : Str -> ServiceError
		unauthorized = |msg| HttpError({ status_code: 401, message: msg })

		forbidden : Str -> ServiceError
		forbidden = |msg| HttpError({ status_code: 403, message: msg })

		not_found : Str -> ServiceError
		not_found = |msg| HttpError({ status_code: 404, message: msg })

		internal : Str -> ServiceError
		internal = |msg| HttpError({ status_code: 500, message: msg })

		custom : U16, Str -> ServiceError
		custom = |code, msg| HttpError({ status_code: code, message: msg })

		is_eq : ServiceError, ServiceError -> Bool
		is_eq = |a, b| match (a, b) {
			(HttpError(la), HttpError(lb)) => la.status_code == lb.status_code and la.message == lb.message
			(UnknownError(la), UnknownError(lb)) => la == lb
			_ => False
		}
	}

	RawResponse := {
		data : Str,
		status_code : U16,
		content_type : Str,
	}.{
		is_eq : RawResponse, RawResponse -> Bool
		is_eq = |a, b| a.data == b.data and a.status_code == b.status_code and a.content_type == b.content_type

		to_http_response : RawResponse -> Response
		to_http_response = |raw|
			Response.from_status(raw.status_code)
				.add_header("Content-Type", raw.content_type)
				.with_body(Str.to_utf8(raw.data))
	}

	ServiceOptions := {
		keep_unrecognized_values : Bool ?? False,
		can_send_unknown_error_message : Bool ?? False,
		studio_app_js_url : Str ?? "https://cdn.jsdelivr.net/npm/skir-studio-app@latest/dist/skir-studio-app.js",
	}

	Service(meta, state) :: {
		options : ServiceOptions,
		entries : List(PureEntry(meta, state)),
	}.{
		empty : () -> Service(meta, state)
		empty = || Service.{
			options: {},
			entries: [],
		}

		with_options : ServiceOptions -> Service(meta, state)
		with_options = |opts| Service.{
			options: opts,
			entries: [],
		}

		add_method : Service(meta, state), Method(req, resp), (req, meta, state -> (Try(resp, ServiceError), state)) -> Service(meta, state)
		add_method = |svc, method, handler| {
			req_td = InternalSerializer.type_descriptor_to_json_value(method.request_serializer.type_descriptor())
			resp_td = InternalSerializer.type_descriptor_to_json_value(method.response_serializer.type_descriptor())
			entry : PureEntry(meta, state)
			entry = {
				meta_info: {
					name: method.name,
					number: method.number,
					doc: method.doc,
					request_td: req_td,
					response_td: resp_td,
				},
				invoke_fn: |req_jv, keep, readable, req_meta, st| {
					match InternalSerializer.serializer_from_jv(method.request_serializer, req_jv, keep) {
						Err(parse_err) => (Err(ServiceError.bad_request("bad request: ${parse_err}")), st)
						Ok(req_val) => {
							(res, next_st) = handler(req_val, req_meta, st)
							match res {
								Err(e) => (Err(e), next_st)
								Ok(resp_val) => {
									resp_str =
										if readable {
											method.response_serializer.to_readable_json(resp_val)
										} else {
											method.response_serializer.to_dense_json(resp_val)
										}
									(Ok(resp_str), next_st)
								}
							}
						}
					}
				},
			}
			filtered = List.keep_if(svc.entries, |existing| existing.meta_info.number != method.number)
			Service.{
				options: svc.options,
				entries: List.append(filtered, entry),
			}
		}

		add_stateless_method : Service(meta, {}), Method(req, resp), (req, meta -> Try(resp, ServiceError)) -> Service(meta, {})
		add_stateless_method = |svc, method, handler|
			add_method(svc, method, |req, req_meta, _| (handler(req, req_meta), {}))

		handle_request : Service(meta, state), Str, meta, state -> (RawResponse, state)
		handle_request = |svc, raw_body, req_meta, st| {
			if Str.is_empty(raw_body) or raw_body == "studio" {
				return (render_studio_html(svc.options.studio_app_js_url), st)
			}
			if raw_body == "list" {
				metas = List.map(svc.entries, |e| e.meta_info)
				return (render_list_json(metas), st)
			}
			match parse_rpc_request_body(raw_body) {
				Err(bad_msg) => (
					{
						data: bad_msg,
						status_code: 400,
						content_type: "text/plain; charset=utf-8",
					},
					st,
				)
				Ok(parsed) => {
					var $found = None
					for entry in svc.entries {
						matches = match parsed.lookup {
							ByNumber(num) => entry.meta_info.number == num
							ByName(nm) => entry.meta_info.name == nm
						}
						if matches {
							$found = Some(entry)
						}
					}
					match $found {
						None => (
							{
								data: "bad request: method not found",
								status_code: 400,
								content_type: "text/plain; charset=utf-8",
							},
							st,
						)
						Some(entry) => {
							(res, next_st) = (entry.invoke_fn)(
								parsed.request_jv,
								svc.options.keep_unrecognized_values,
								parsed.readable,
								req_meta,
								st,
							)
							match res {
								Ok(json_out) => (
									{
										data: json_out,
										status_code: 200,
										content_type: "application/json",
									},
									next_st,
								)
								Err(svc_err) => (
									error_to_raw_response(svc_err, svc.options.can_send_unknown_error_message),
									next_st,
								)
							}
						}
					}
				}
			}
		}

		handle_stateless_request : Service(meta, {}), Str, meta -> RawResponse
		handle_stateless_request = |svc, raw_body, req_meta| {
			(resp, _) = handle_request(svc, raw_body, req_meta, {})
			resp
		}
	}

	EffectfulService(meta) :: {
		options : ServiceOptions,
		entries : List(EffectfulEntry(meta)),
	}.{
		empty : () -> EffectfulService(meta)
		empty = || EffectfulService.{
			options: {},
			entries: [],
		}

		with_options : ServiceOptions -> EffectfulService(meta)
		with_options = |opts| EffectfulService.{
			options: opts,
			entries: [],
		}

		add_method : EffectfulService(meta), Method(req, resp), (req, meta => Try(resp, ServiceError)) -> EffectfulService(meta)
		add_method = |svc, method, handler!| {
			req_td = InternalSerializer.type_descriptor_to_json_value(method.request_serializer.type_descriptor())
			resp_td = InternalSerializer.type_descriptor_to_json_value(method.response_serializer.type_descriptor())
			entry : EffectfulEntry(meta)
			entry = {
				meta_info: {
					name: method.name,
					number: method.number,
					doc: method.doc,
					request_td: req_td,
					response_td: resp_td,
				},
				invoke!: |req_jv, keep, readable, req_meta| {
					match InternalSerializer.serializer_from_jv(method.request_serializer, req_jv, keep) {
						Err(parse_err) => Err(ServiceError.bad_request("bad request: ${parse_err}"))
						Ok(req_val) => {
							res = handler!(req_val, req_meta)
							match res {
								Err(e) => Err(e)
								Ok(resp_val) => {
									resp_str =
										if readable {
											method.response_serializer.to_readable_json(resp_val)
										} else {
											method.response_serializer.to_dense_json(resp_val)
										}
									Ok(resp_str)
								}
							}
						}
					}
				},
			}
			filtered = List.keep_if(svc.entries, |existing| existing.meta_info.number != method.number)
			EffectfulService.{
				options: svc.options,
				entries: List.append(filtered, entry),
			}
		}

		handle_request! : EffectfulService(meta), Str, meta => RawResponse
		handle_request! = |svc, raw_body, req_meta| {
			if Str.is_empty(raw_body) or raw_body == "studio" {
				return render_studio_html(svc.options.studio_app_js_url)
			}
			if raw_body == "list" {
				metas = List.map(svc.entries, |e| e.meta_info)
				return render_list_json(metas)
			}
			match parse_rpc_request_body(raw_body) {
				Err(bad_msg) => {
					data: bad_msg,
					status_code: 400,
					content_type: "text/plain; charset=utf-8",
				}
				Ok(parsed) => {
					var $found = None
					for entry in svc.entries {
						matches = match parsed.lookup {
							ByNumber(num) => entry.meta_info.number == num
							ByName(nm) => entry.meta_info.name == nm
						}
						if matches {
							$found = Some(entry)
						}
					}
					match $found {
						None => {
							data: "bad request: method not found",
							status_code: 400,
							content_type: "text/plain; charset=utf-8",
						}
						Some(entry) => {
							invoke_fn! = entry.invoke!
							res = invoke_fn!(
								parsed.request_jv,
								svc.options.keep_unrecognized_values,
								parsed.readable,
								req_meta,
							)
							match res {
								Ok(json_out) => {
									data: json_out,
									status_code: 200,
									content_type: "application/json",
								}
								Err(svc_err) =>
									error_to_raw_response(svc_err, svc.options.can_send_unknown_error_message)
							}
						}
					}
				}
			}
		}
	}

	# =========================================================================
	# ServiceClient
	# =========================================================================

	CallOptions := {
		headers : List(Header) ?? [],
		keep_unrecognized_values : Bool ?? False,
		timeout_ms : [TimeoutMilliseconds(U64), NoTimeout] ?? NoTimeout,
	}

	RpcClientError(transport_err) := [
		TransportError(transport_err),
		ServerError({ status_code : U16, message : Str }),
		InvalidResponse(Str),
	].{
		is_eq : RpcClientError(e), RpcClientError(e) -> Bool
			where [e.is_eq : e, e -> Bool]
		is_eq = |left, right| match (left, right) {
			(TransportError(la), TransportError(lb)) => la.is_eq(lb)
			(ServerError(la), ServerError(lb)) => la.status_code == lb.status_code and la.message == lb.message
			(InvalidResponse(la), InvalidResponse(lb)) => la == lb
			_ => False
		}
	}

	ServiceClient :: { service_url : Str }.{
		new : Str -> Try(ServiceClient, Str)
		new = |raw_url| {
			if !(Str.starts_with(raw_url, "http://") or Str.starts_with(raw_url, "https://")) {
				return Err("service_url must start with http:// or https://")
			}
			if Str.contains(raw_url, "?") {
				return Err("service_url must not contain a query string ('?')")
			}
			rest =
				if Str.starts_with(raw_url, "https://") {
					Str.drop_prefix(raw_url, "https://")
				} else {
					Str.drop_prefix(raw_url, "http://")
				}
			if Str.is_empty(rest) or Str.starts_with(rest, "/") {
				return Err("service_url missing host")
			}
			Ok(ServiceClient.{ service_url: raw_url })
		}

		url : ServiceClient -> Str
		url = |client| client.service_url

		build_request : ServiceClient, Method(req, resp), req, CallOptions -> Request
		build_request = |client, method, req_val, opts| {
			dense_req = method.request_serializer.to_dense_json(req_val)
			body_str = "${method.name}:${I64.to_str(method.number)}::${dense_req}"
			Request.from_method(HttpMethod.POST)
				.with_uri(client.service_url)
				.with_headers(opts.headers)
				.add_header("Content-Type", "text/plain; charset=utf-8")
				.with_body(Str.to_utf8(body_str))
				.with_timeout(opts.timeout_ms)
		}

		decode_response : Method(req, resp), Response, Bool -> Try(resp, RpcClientError(_transport_err))
		decode_response = |method, http_resp, keep| {
			status = Response.status(http_resp)
			body_bytes = Response.body(http_resp)
			body_str = Str.from_utf8_lossy(body_bytes)
			if status == 200 {
				match method.response_serializer.from_json_with_options(body_str, keep) {
					Ok(val) => Ok(val)
					Err(err) => Err(InvalidResponse("failed to decode response: ${err}"))
				}
			} else {
				Err(ServerError({ status_code: status, message: body_str }))
			}
		}

		invoke! : ServiceClient, (Request => Try(Response, transport_err)), Method(req, resp), req, CallOptions => Try(resp, RpcClientError(transport_err))
		invoke! = |client, send!, method, req_val, opts| {
			http_req = build_request(client, method, req_val, opts)
			match send!(http_req) {
				Err(t_err) => Err(TransportError(t_err))
				Ok(http_resp) => decode_response(method, http_resp, opts.keep_unrecognized_values)
			}
		}
	}
}

# =============================================================================
# Private SkirRPC helpers (not exposed on `Skir`)
# =============================================================================

MethodMeta : {
	name : Str,
	number : I64,
	doc : Str,
	request_td : InternalJson.JsonValue,
	response_td : InternalJson.JsonValue,
}

PureEntry(meta, state) : {
	meta_info : MethodMeta,
	invoke_fn : InternalJson.JsonValue, Bool, Bool, meta, state -> (Try(Str, Skir.ServiceError), state),
}

EffectfulEntry(meta) : {
	meta_info : MethodMeta,
	invoke! : InternalJson.JsonValue, Bool, Bool, meta => Try(Str, Skir.ServiceError),
}

ParsedRpcCall : {
	lookup : [ByNumber(I64), ByName(Str)],
	readable : Bool,
	request_jv : InternalJson.JsonValue,
}

render_studio_html : Str -> Skir.RawResponse
render_studio_html = |studio_js_url| {
	html =
		"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Skir Studio</title><link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>\"><script src=\"${studio_js_url}\"></script></head><body><skir-studio-app></skir-studio-app></body></html>"
	{
		data: html,
		status_code: 200,
		content_type: "text/html; charset=utf-8",
	}
}

render_list_json : List(MethodMeta) -> Skir.RawResponse
render_list_json = |methods| {
	method_objs = List.map(
		methods,
		|m| {
			base = [
				("method", InternalJson.JsonValue.JString(m.name)),
				("number", InternalJson.JsonValue.JNumber(I64.to_str(m.number))),
				("request", m.request_td),
				("response", m.response_td),
			]
			with_doc =
				if Str.is_empty(m.doc) {
					base
				} else {
					List.append(base, ("doc", InternalJson.JsonValue.JString(m.doc)))
				}
			InternalJson.JsonValue.JObject(with_doc)
		},
	)
	payload = InternalJson.format_pretty(InternalJson.JsonValue.JObject([("methods", InternalJson.JsonValue.JArray(method_objs))]))
	{
		data: payload,
		status_code: 200,
		content_type: "application/json",
	}
}

parse_rpc_request_body : Str -> Try(ParsedRpcCall, Str)
parse_rpc_request_body = |raw_body| {
	trimmed = Str.trim_start(raw_body)
	if Str.starts_with(trimmed, "{") {
		root_jv = InternalJson.parse(raw_body) ? |e| "bad request: invalid JSON (${e})"
		match root_jv {
			JObject(entries) => {
				method_jv = InternalJson.find_field(entries, "method") ? |_| "bad request: missing 'method' field"
				req_jv = InternalJson.find_field(entries, "request") ? |_| "bad request: missing 'request' field"
				lookup = match method_jv {
					JNumber(ns) => {
						num = I64.from_str(ns) ? |_| "bad request: invalid method number"
						ByNumber(num)
					}
					JString(ms) => {
						match I64.from_str(ms) {
							Ok(num) => ByNumber(num)
							Err(_) => ByName(ms)
						}
					}
					_ => {
						return Err("bad request: 'method' must be string or integer")
					}
				}
				Ok({ lookup, readable: True, request_jv: req_jv })
			}
			_ => Err("bad request: expected JSON object")
		}
	} else {
		p1 = Str.split_first(raw_body, ":") ? |_| "bad request: unrecognized request format"
		p2 = Str.split_first(p1.after, ":") ? |_| "bad request: expected 4 colon-separated parts"
		p3 = Str.split_first(p2.after, ":") ? |_| "bad request: expected 4 colon-separated parts"
		method_name = p1.before
		method_num_str = p2.before
		format_str = p3.before
		req_json_str = p3.after

		lookup =
			if Str.is_empty(method_num_str) {
				if Str.is_empty(method_name) {
					return Err("bad request: missing method identifier")
				}
				ByName(method_name)
			} else {
				num = I64.from_str(method_num_str) ? |_| "bad request: invalid method number"
				ByNumber(num)
			}
		readable =
			if format_str == "readable" {
				True
			} else if Str.is_empty(format_str) or format_str == "dense" {
				False
			} else {
				return Err("bad request: unknown format '${format_str}'")
			}
		req_jv = InternalJson.parse(req_json_str) ? |e| "bad request: invalid request JSON (${e})"
		Ok({ lookup, readable, request_jv: req_jv })
	}
}

error_to_raw_response : Skir.ServiceError, Bool -> Skir.RawResponse
error_to_raw_response = |err, can_send_unknown| match err {
	HttpError(info) => {
		status = if (info.status_code >= 400 and info.status_code <= 599) info.status_code else 500
		{
			data: info.message,
			status_code: status,
			content_type: "text/plain; charset=utf-8",
		}
	}
	UnknownError(msg) => {
		data: if (can_send_unknown) msg else "internal server error",
		status_code: 500,
		content_type: "text/plain; charset=utf-8",
	}
}

# =============================================================================
# Unit Tests for Skir End-User API
# =============================================================================

# 1. Primitives: bool & optional(bool) — including Some(False) vs None!
expect {
	b_ser = Skir.bool_serializer()
	opt_b = Skir.optional_serializer(b_ser)
	none_val : Skir.Option(Bool)
	none_val = None
	some_false : Skir.Option(Bool)
	some_false = Some(False)
	some_true : Skir.Option(Bool)
	some_true = Some(True)

	opt_b.to_dense_json(none_val) == "null"
		and opt_b.to_dense_json(some_false) == "0"
		and opt_b.to_dense_json(some_true) == "1"
		and opt_b.from_json("null") == Ok(none_val)
		and opt_b.from_json("0") == Ok(some_false)
		and opt_b.from_bytes(opt_b.to_bytes(none_val)) == Ok(none_val)
		and opt_b.from_bytes(opt_b.to_bytes(some_false)) == Ok(some_false)
		and opt_b.to_bytes(none_val) == [0x73, 0x6B, 0x69, 0x72, 0xFF]
		and opt_b.to_bytes(some_false) == [0x73, 0x6B, 0x69, 0x72, 0x00]
}

# 2. Primitives: int32, int64, hash64 safe JS integer boundaries
expect {
	i64_ser = Skir.int64_serializer()
	h64_ser = Skir.hash64_serializer()
	big_i64 = 9_007_199_254_740_992.I64
	big_u64 = 18_446_744_073_709_551_615.U64

	i64_ser.to_dense_json(big_i64) == "\"9007199254740992\""
		and i64_ser.from_json("\"9007199254740992\"") == Ok(big_i64)
		and i64_ser.from_bytes(i64_ser.to_bytes(big_i64)) == Ok(big_i64)
		and h64_ser.to_dense_json(big_u64) == "\"18446744073709551615\""
		and h64_ser.from_json("\"18446744073709551615\"") == Ok(big_u64)
		and h64_ser.from_bytes(h64_ser.to_bytes(big_u64)) == Ok(big_u64)
}

# 3. Primitives: float32, float64 NaN/Infinity & Timestamp clamping + ISO-8601
expect {
	f64_ser = Skir.float64_serializer()
	ts_ser = Skir.timestamp_serializer()
	ts = Skir.Timestamp.from_unix_millis(1_692_999_034_586)

	f64_ser.to_dense_json(F64.nan) == "\"NaN\""
		and f64_ser.to_dense_json(F64.infinity) == "\"Infinity\""
		and f64_ser.to_dense_json(F64.negate(F64.infinity)) == "\"-Infinity\""
		and ts_ser.to_dense_json(ts) == "1692999034586"
		and ts_ser.from_json(ts_ser.to_readable_json(ts)) == Ok(ts)
		and ts_ser.from_bytes(ts_ser.to_bytes(ts)) == Ok(ts)
		and ts.to_iso8601() == "2023-08-25T21:30:34.586Z"
}

# 4. Primitives: string UTF-8 replacement & trailing bytes rejection
expect {
	s_ser = Skir.string_serializer()
	invalid_utf8_bin = [0x73, 0x6B, 0x69, 0x72, 0xF3, 0x02, 0xFF, 0x7A]
	expected_str = Str.from_utf8_lossy([0xEF, 0xBF, 0xBD, 0x7A])
	trailing_bin = [0x73, 0x6B, 0x69, 0x72, 0xF2, 0x00]

	s_ser.from_bytes(invalid_utf8_bin) == Ok(expected_str)
		and Try.is_err(s_ser.from_bytes(trailing_bin))
		and s_ser.from_bytes(Str.to_utf8("\"json_fallback\"")) == Ok("json_fallback")
}

# 5. Service & ServiceClient end-to-end (Studio, list, colon RPC, JSON RPC with null request)
expect {
	echo_method : Skir.Method(Skir.Option(I32), Str)
	echo_method = {
		name: "Echo",
		number: 101,
		request_serializer: Skir.optional_serializer(Skir.int32_serializer()),
		response_serializer: Skir.string_serializer(),
		doc: "Echo optional int",
	}

	svc =
		Skir.Service.empty()
			.add_stateless_method(
				echo_method,
				|req, _meta| match req {
					None => Ok("got_none")
					Some(n) => Ok("got_${I32.to_str(n)}")
				},
			)

	studio_resp = svc.handle_stateless_request("studio", {})
	list_resp = svc.handle_stateless_request("list", {})
	colon_resp = svc.handle_stateless_request("Echo:101::42", {})
	json_null_resp = svc.handle_stateless_request("{\"method\": \"Echo\", \"request\": null}", {})

	client_ok = Skir.ServiceClient.new("http://localhost:8787/myapi")
	client_bad_query = Skir.ServiceClient.new("http://localhost:8787/myapi?foo=1")
	client_bad_scheme = Skir.ServiceClient.new("ftp://localhost:8787")

	studio_resp.status_code == 200
		and Str.contains(studio_resp.data, "<skir-studio-app>")
		and list_resp.status_code == 200
		and Str.contains(list_resp.data, "\"Echo\"")
		and colon_resp.status_code == 200
		and colon_resp.data == "\"got_42\""
		and json_null_resp.status_code == 200
		and json_null_resp.data == "\"got_none\""
		and Try.is_ok(client_ok)
		and Try.is_err(client_bad_query)
		and Try.is_err(client_bad_scheme)
}
