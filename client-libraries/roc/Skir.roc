import InternalJson
import InternalRpc
import InternalSerializer
import http.Header
import http.Method as HttpMethod
import http.Request
import http.Response

## Runtime library for Skir in Roc 0.1.0 (`skir-roc-client`) — a schema language
## and RPC protocol built as an alternative to Protocol Buffers and gRPC across
## 20 languages.
##
## Provides rename-safe dense JSON, readable JSON, and compact binary
## serialization, runtime `TypeDescriptor` reflection, immutable `Headers`,
## canonical 16-code `RpcError`, and embedded HTTP/1.1 unary RPC support
## (`Service`, `EffectfulService`, and `SimpleRpcClient`).
Skir :: [].{
	# =========================================================================
	# Core types (with associated functions & dot-methods)
	# =========================================================================

	Timestamp : InternalSerializer.Timestamp
	Option(a) : InternalSerializer.Option(a)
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
	# SkirRPC Core Types: Method Descriptors, Headers, RpcErrorCode, RpcError
	# =========================================================================

	## Immutable, case-insensitive, multi-value HTTP/RPC header container.
	## Use `set` to replace existing values and `append` to add another value.
	Headers : InternalRpc.Headers

	## Canonical SkirRPC error codes (16 non-OK codes aligned 1:1 with gRPC).
	RpcErrorCode : InternalRpc.RpcErrorCode

	## Structured SkirRPC error carrying a canonical `RpcErrorCode`, message,
	## optional plain UTF-8 string `detail`, and optional response headers.
	RpcError : InternalRpc.RpcError

	## Descriptor for a unary SkirRPC method (`req -> resp`).
	##
	## `number` is the explicit method number declared in the `.skir` schema.
	Method(req, resp) := {
		name : Str,
		number : I64,
		request_serializer : Serializer(req),
		response_serializer : Serializer(resp),
		doc : Str,
	}

	## Descriptor for a server-streaming (response-streaming) SkirRPC method
	## (`req -> stream resp`).
	##
	## `number` is the explicit method number declared in the `.skir` schema.
	ResponseStreamingMethod(req, resp) := {
		name : Str,
		number : I64,
		request_serializer : Serializer(req),
		response_serializer : Serializer(resp),
		doc : Str,
	}

	## Descriptor for a client-streaming (request-streaming) SkirRPC method
	## (`stream req -> resp`).
	##
	## `number` is the explicit method number declared in the `.skir` schema.
	RequestStreamingMethod(req, resp) := {
		name : Str,
		number : I64,
		request_serializer : Serializer(req),
		response_serializer : Serializer(resp),
		doc : Str,
	}

	## Descriptor for a bidirectional-streaming SkirRPC method
	## (`stream req -> stream resp`).
	##
	## `number` is the explicit method number declared in the `.skir` schema.
	BidiStreamingMethod(req, resp) := {
		name : Str,
		number : I64,
		request_serializer : Serializer(req),
		response_serializer : Serializer(resp),
		doc : Str,
	}

	## Discriminated union covering all 4 SkirRPC method descriptor kinds.
	AnyMethod(req, resp) := [
		Unary(Method(req, resp)),
		ResponseStreaming(ResponseStreamingMethod(req, resp)),
		RequestStreaming(RequestStreamingMethod(req, resp)),
		BidiStreaming(BidiStreamingMethod(req, resp)),
	].{
		name : AnyMethod(req, resp) -> Str
		name = |m| match m {
			Unary(d) => d.name
			ResponseStreaming(d) => d.name
			RequestStreaming(d) => d.name
			BidiStreaming(d) => d.name
		}

		number : AnyMethod(req, resp) -> I64
		number = |m| match m {
			Unary(d) => d.number
			ResponseStreaming(d) => d.number
			RequestStreaming(d) => d.number
			BidiStreaming(d) => d.number
		}

		doc : AnyMethod(req, resp) -> Str
		doc = |m| match m {
			Unary(d) => d.doc
			ResponseStreaming(d) => d.doc
			RequestStreaming(d) => d.doc
			BidiStreaming(d) => d.doc
		}

		request_stream : AnyMethod(req, resp) -> Bool
		request_stream = |m| match m {
			Unary(_) => False
			ResponseStreaming(_) => False
			RequestStreaming(_) => True
			BidiStreaming(_) => True
		}

		response_stream : AnyMethod(req, resp) -> Bool
		response_stream = |m| match m {
			Unary(_) => False
			ResponseStreaming(_) => True
			RequestStreaming(_) => False
			BidiStreaming(_) => True
		}
	}

	## DEPRECATED: Prefer `RpcError` with `add_rpc_method` / `add_stateless_rpc_method`.
	## Retained for 100% backward compatibility with existing `Service.add_method` handlers.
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

	## Raw HTTP response produced by `Service` / `EffectfulService`.
	RawResponse := {
		data : Str,
		status_code : U16,
		content_type : Str,
		headers : Headers ?? InternalRpc.Headers.empty,
	}.{
		is_eq : RawResponse, RawResponse -> Bool
		is_eq = |a, b|
			a.data == b.data
				and a.status_code == b.status_code
				and a.content_type == b.content_type
				and a.headers == b.headers

		## Converts this `RawResponse` to an `http.Response`, setting
		## `Content-Type` and any structured SkirRPC headers (`skir-status`,
		## `skir-message`, `skir-detail`).
		to_http_response : RawResponse -> Response
		to_http_response = |raw| {
			var $resp =
				Response.from_status(raw.status_code)
					.add_header("Content-Type", raw.content_type)
			for (k, v) in raw.headers.entries() {
				$resp = $resp.add_header(k, v)
			}
			$resp.with_body(Str.to_utf8(raw.data))
		}

		## Converts this `RawResponse` to an `http.Response` with additional
		## custom HTTP headers merged in.
		to_http_response_with_headers : RawResponse, Headers -> Response
		to_http_response_with_headers = |raw, extra_headers| {
			merged = extra_headers.overridden_with(raw.headers)
			var $resp =
				Response.from_status(raw.status_code)
					.add_header("Content-Type", raw.content_type)
			for (k, v) in merged.entries() {
				$resp = $resp.add_header(k, v)
			}
			$resp.with_body(Str.to_utf8(raw.data))
		}
	}

	## Configuration options for `Service` and `EffectfulService`.
	ServiceOptions := {
		## Whether to preserve unrecognized fields and enum variants when
		## deserializing incoming requests. Defaults to `False`.
		##
		## **WARNING:** Only enable this for data from trusted sources.
		## Malicious actors could inject fields with IDs not yet defined in
		## your schema. If you preserve this data and later define those IDs
		## in a future schema version, the injected data could be deserialized
		## as valid fields, leading to security vulnerabilities or data
		## corruption.
		keep_unrecognized_values : Bool ?? False,

		## Maximum allowed container nesting depth when deserializing incoming
		## request payloads.
		##
		## Setting a non-negative limit protects the server from denial-of-service
		## attacks (such as stack overflow) caused by maliciously crafted, deeply
		## nested JSON payloads. Requests exceeding this limit are rejected with
		## HTTP 400 before recursive parsing occurs.
		##
		## Negative values disable the check. Defaults to `128`.
		max_nesting_depth : I64 ?? 128,

		## Whether unknown error messages from deprecated `ServiceError.UnknownError`
		## may be returned to clients. Defaults to `False`.
		## Note: `RpcError` messages are always returned unmasked.
		can_send_unknown_error_message : Bool ?? False,

		## URL of the standalone Skir Studio bundle loaded when clients request
		## `""` or `"studio"`.
		##
		## Only used when `expose_schema` is `True` (the default).
		studio_app_js_url : Str ?? "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",

		## Whether to expose the service's method signatures and schema via the
		## `"list"` endpoint and the `"studio"` (or empty query) Skir Studio web
		## UI.
		##
		## Set to `False` in production if you do not want clients to inspect
		## your service's schema or access Skir Studio. When `False`, requests
		## to `"list"`, `"studio"`, or an empty query return HTTP 404
		## (`"not found"`), while normal RPC calls continue to work.
		##
		## Defaults to `True`.
		expose_schema : Bool ?? True,
	}

	## Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into
	## an existing HTTP/1.1 server, router, or serverless handler.
	##
	## For streaming RPCs (server-streaming, client-streaming, bidi-streaming),
	## `application/skir` framing, timeouts, interceptors, and built-in health
	## checks, see `RpcServer` in the companion `skir-roc-rpc` package.
	##
	## ### Handling Request Metadata
	## - **Approach 1:** Pass your HTTP platform's request or `Skir.Headers`
	##   directly as `meta`.
	## - **Approach 2:** Extract a simplified custom metadata record (e.g.
	##   `{ user_id : Str, is_admin : Bool }`) before calling `handle_request`
	##   so method handlers stay decoupled from HTTP and trivial to unit test.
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

		## Registers a unary RPC method handler returning `Try(resp, RpcError)`.
		add_rpc_method : Service(meta, state), Method(req, resp), (req, meta, state -> (Try(resp, RpcError), state)) -> Service(meta, state)
		add_rpc_method = |svc, method, handler| {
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
				invoke_fn: |req_input, keep, max_depth, readable, req_meta, st| {
					decoded = match req_input {
						JsonVal(req_jv) => InternalSerializer.serializer_from_jv(method.request_serializer, req_jv, keep)
						JsonCode(code) => method.request_serializer.from_json_with_max_nesting_depth(code, keep, max_depth)
					}
					match decoded {
						Err(parse_err) => (Err(RpcErr(InternalRpc.RpcError.new(InvalidArgument, "bad request: ${parse_err}"))), st)
						Ok(req_val) => {
							(res, next_st) = handler(req_val, req_meta, st)
							match res {
								Err(e) => (Err(RpcErr(e)), next_st)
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

		## Registers a stateless unary RPC method handler returning `Try(resp, RpcError)`.
		add_stateless_rpc_method : Service(meta, {}), Method(req, resp), (req, meta -> Try(resp, RpcError)) -> Service(meta, {})
		add_stateless_rpc_method = |svc, method, handler|
			add_rpc_method(svc, method, |req, req_meta, _| (handler(req, req_meta), {}))

		## DEPRECATED: Prefer `add_rpc_method` with `RpcError`.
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
				invoke_fn: |req_input, keep, max_depth, readable, req_meta, st| {
					decoded = match req_input {
						JsonVal(req_jv) => InternalSerializer.serializer_from_jv(method.request_serializer, req_jv, keep)
						JsonCode(code) => method.request_serializer.from_json_with_max_nesting_depth(code, keep, max_depth)
					}
					match decoded {
						Err(parse_err) => (Err(LegacyServiceErr(ServiceError.bad_request("bad request: ${parse_err}"))), st)
						Ok(req_val) => {
							(res, next_st) = handler(req_val, req_meta, st)
							match res {
								Err(e) => (Err(LegacyServiceErr(e)), next_st)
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

		## DEPRECATED: Prefer `add_stateless_rpc_method` with `RpcError`.
		add_stateless_method : Service(meta, {}), Method(req, resp), (req, meta -> Try(resp, ServiceError)) -> Service(meta, {})
		add_stateless_method = |svc, method, handler|
			add_method(svc, method, |req, req_meta, _| (handler(req, req_meta), {}))

		## Dispatches a raw SkirRPC unary request body (colon-separated format,
		## JSON object format, `"list"`, `"studio"`, or `""`).
		handle_request : Service(meta, state), Str, meta, state -> (RawResponse, state)
		handle_request = |svc, raw_body, req_meta, st| {
			if Str.is_empty(raw_body) or raw_body == "studio" {
				if !svc.options.expose_schema {
					return (
						{
							data: "not found",
							status_code: 404,
							content_type: "text/plain; charset=utf-8",
						},
						st,
					)
				}
				return (render_studio_html(svc.options.studio_app_js_url), st)
			}
			if raw_body == "list" {
				if !svc.options.expose_schema {
					return (
						{
							data: "not found",
							status_code: 404,
							content_type: "text/plain; charset=utf-8",
						},
						st,
					)
				}
				metas = List.map(svc.entries, |e| e.meta_info)
				return (render_list_json(metas), st)
			}
			match parse_rpc_request_body(raw_body, svc.options.max_nesting_depth) {
				Err(bad_msg) => (
					{
						data: bad_msg,
						status_code: 400,
						content_type: "text/plain; charset=utf-8",
					},
					st,
				)
				Ok(parsed) => {
					var $matches_list = []
					for entry in svc.entries {
						matches = match parsed.lookup {
							ByNumber(num) => entry.meta_info.number == num
							ByName(nm) => entry.meta_info.name == nm
						}
						if matches {
							$matches_list = List.append($matches_list, entry)
						}
					}
					match $matches_list {
						[] => (
							{
								data: "bad request: method not found",
								status_code: 400,
								content_type: "text/plain; charset=utf-8",
							},
							st,
						)
						[entry] => {
							(res, next_st) = (entry.invoke_fn)(
								parsed.request_input,
								svc.options.keep_unrecognized_values,
								svc.options.max_nesting_depth,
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
								Err(handler_err) => (
									handler_error_to_raw_response(handler_err, svc.options.can_send_unknown_error_message),
									next_st,
								)
							}
						}
						_ => (
							{
								data: "bad request: ambiguous method name",
								status_code: 400,
								content_type: "text/plain; charset=utf-8",
							},
							st,
						)
					}
				}
			}
		}

		## Dispatches a raw SkirRPC unary request body without state.
		handle_stateless_request : Service(meta, {}), Str, meta -> RawResponse
		handle_stateless_request = |svc, raw_body, req_meta| {
			(resp, _) = handle_request(svc, raw_body, req_meta, {})
			resp
		}

		## Handles a full `http.Request`, supporting both `POST` (UTF-8 body)
		## and `GET` (percent-encoded query string after `?`, e.g. `?list`,
		## `?studio`, or `?MyMethod%3A123%3A%3A...`).
		handle_http_request : Service(meta, state), Request, meta, state -> (Response, state)
		handle_http_request = |svc, http_req, req_meta, st| {
			raw_body = extract_http_request_body(http_req)
			(raw_resp, next_st) = handle_request(svc, raw_body, req_meta, st)
			(raw_resp.to_http_response(), next_st)
		}

		## Stateless variant of `handle_http_request`.
		handle_stateless_http_request : Service(meta, {}), Request, meta -> Response
		handle_stateless_http_request = |svc, http_req, req_meta| {
			(resp, _) = handle_http_request(svc, http_req, req_meta, {})
			resp
		}
	}

	## Effectful variant of `Service` whose method handlers may perform platform
	## I/O (`=>`).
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

		## Registers an effectful unary RPC method handler returning `Try(resp, RpcError)`.
		add_rpc_method : EffectfulService(meta), Method(req, resp), (req, meta => Try(resp, RpcError)) -> EffectfulService(meta)
		add_rpc_method = |svc, method, handler!| {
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
				invoke!: |req_input, keep, max_depth, readable, req_meta| {
					decoded = match req_input {
						JsonVal(req_jv) => InternalSerializer.serializer_from_jv(method.request_serializer, req_jv, keep)
						JsonCode(code) => method.request_serializer.from_json_with_max_nesting_depth(code, keep, max_depth)
					}
					match decoded {
						Err(parse_err) => Err(RpcErr(InternalRpc.RpcError.new(InvalidArgument, "bad request: ${parse_err}")))
						Ok(req_val) => {
							res = handler!(req_val, req_meta)
							match res {
								Err(e) => Err(RpcErr(e))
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

		## DEPRECATED: Prefer `add_rpc_method` with `RpcError`.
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
				invoke!: |req_input, keep, max_depth, readable, req_meta| {
					decoded = match req_input {
						JsonVal(req_jv) => InternalSerializer.serializer_from_jv(method.request_serializer, req_jv, keep)
						JsonCode(code) => method.request_serializer.from_json_with_max_nesting_depth(code, keep, max_depth)
					}
					match decoded {
						Err(parse_err) => Err(LegacyServiceErr(ServiceError.bad_request("bad request: ${parse_err}")))
						Ok(req_val) => {
							res = handler!(req_val, req_meta)
							match res {
								Err(e) => Err(LegacyServiceErr(e))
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

		## Dispatches a raw SkirRPC unary request body effectfully.
		handle_request! : EffectfulService(meta), Str, meta => RawResponse
		handle_request! = |svc, raw_body, req_meta| {
			if Str.is_empty(raw_body) or raw_body == "studio" {
				if !svc.options.expose_schema {
					return {
						data: "not found",
						status_code: 404,
						content_type: "text/plain; charset=utf-8",
					}
				}
				return render_studio_html(svc.options.studio_app_js_url)
			}
			if raw_body == "list" {
				if !svc.options.expose_schema {
					return {
						data: "not found",
						status_code: 404,
						content_type: "text/plain; charset=utf-8",
					}
				}
				metas = List.map(svc.entries, |e| e.meta_info)
				return render_list_json(metas)
			}
			match parse_rpc_request_body(raw_body, svc.options.max_nesting_depth) {
				Err(bad_msg) => {
					data: bad_msg,
					status_code: 400,
					content_type: "text/plain; charset=utf-8",
				}
				Ok(parsed) => {
					var $matches_list = []
					for entry in svc.entries {
						matches = match parsed.lookup {
							ByNumber(num) => entry.meta_info.number == num
							ByName(nm) => entry.meta_info.name == nm
						}
						if matches {
							$matches_list = List.append($matches_list, entry)
						}
					}
					match $matches_list {
						[] => {
							data: "bad request: method not found",
							status_code: 400,
							content_type: "text/plain; charset=utf-8",
						}
						[entry] => {
							invoke_fn! = entry.invoke!
							res = invoke_fn!(
								parsed.request_input,
								svc.options.keep_unrecognized_values,
								svc.options.max_nesting_depth,
								parsed.readable,
								req_meta,
							)
							match res {
								Ok(json_out) => {
									data: json_out,
									status_code: 200,
									content_type: "application/json",
								}
								Err(handler_err) =>
									handler_error_to_raw_response(handler_err, svc.options.can_send_unknown_error_message)
							}
						}
						_ => {
							data: "bad request: ambiguous method name",
							status_code: 400,
							content_type: "text/plain; charset=utf-8",
						}
					}
				}
			}
		}

		## Handles a full `http.Request` effectfully, supporting both `POST` and `GET`.
		handle_http_request! : EffectfulService(meta), Request, meta => Response
		handle_http_request! = |svc, http_req, req_meta| {
			raw_body = extract_http_request_body(http_req)
			raw_resp = handle_request!(svc, raw_body, req_meta)
			raw_resp.to_http_response()
		}
	}

	# =========================================================================
	# SimpleRpcClient (HTTP/1.1 POST-only unary client)
	# =========================================================================

	## Construction options for `SimpleRpcClient`.
	SimpleRpcClientOptions := {
		## Default headers sent with every RPC request (can be overridden per call).
		default_headers : Headers ?? InternalRpc.Headers.empty,

		## Whether to keep unrecognized values when deserializing responses.
		## Defaults to `True`.
		keep_unrecognized_values : Bool ?? True,
	}

	## Per-call options for `SimpleRpcClient`.
	SimpleCallOptions := {
		## Per-call headers overriding matching `default_headers`.
		headers : Headers ?? InternalRpc.Headers.empty,

		## Optional per-call override for `keep_unrecognized_values`.
		## When `None`, inherits the client's `keep_unrecognized_values` (default `True`).
		keep_unrecognized_values : Option(Bool) ?? None,

		## Optional HTTP request timeout.
		timeout_ms : [TimeoutMilliseconds(U64), NoTimeout] ?? NoTimeout,
	}

	## Zero-extra-dependency HTTP/1.1 unary SkirRPC client compatible with both
	## HTTP/1.1 `Service` and HTTP/2 `RpcServer` endpoints.
	##
	## Always sends `POST` requests. For streaming RPCs, framed `application/skir`
	## calls, interceptors, trailing headers, and retries, see `StreamingRpcClient`
	## in the companion `skir-roc-rpc` package.
	SimpleRpcClient :: {
		service_url : Str,
		default_headers : Headers,
		keep_unrecognized_values : Bool,
	}.{

		## Creates a `SimpleRpcClient` targeting `service_url` with default options.
		## `service_url` must start with `http://` or `https://` and must not
		## contain a query string (`?`) or fragment (`#`).
		new : Str -> Try(SimpleRpcClient, Str)
		new = |raw_url| with_options(raw_url, {})

		## Creates a `SimpleRpcClient` with explicit options.
		with_options : Str, SimpleRpcClientOptions -> Try(SimpleRpcClient, Str)
		with_options = |raw_url, opts| {
			validate_service_url(raw_url)?
			Ok(
				SimpleRpcClient.{
					service_url: raw_url,
					default_headers: opts.default_headers,
					keep_unrecognized_values: opts.keep_unrecognized_values,
				},
			)
		}

		url : SimpleRpcClient -> Str
		url = |client| client.service_url

		default_headers : SimpleRpcClient -> Headers
		default_headers = |client| client.default_headers

		## Builds a `POST` `http.Request` for a unary SkirRPC method.
		build_request : SimpleRpcClient, Method(req, resp), req, SimpleCallOptions -> Request
		build_request = |client, method, req_val, opts| {
			dense_req = method.request_serializer.to_dense_json(req_val)
			body_str = "${method.name}:${I64.to_str(method.number)}::${dense_req}"
			merged_headers =
				client.default_headers
					.overridden_with(opts.headers)
					.set("content-type", "text/plain; charset=utf-8")
			Request.from_method(HttpMethod.POST)
				.with_uri(client.service_url)
				.with_headers(merged_headers.to_http_headers())
				.with_body(Str.to_utf8(body_str))
				.with_timeout(opts.timeout_ms)
		}

		## Decodes an `http.Response` into a typed response or structured `RpcError`
		## (reading `skir-status`, `skir-message`, and `skir-detail`
		## headers with HTTP status code fallback).
		decode_response : Method(req, resp), Response, Bool -> Try(resp, RpcError)
		decode_response = |method, http_resp, keep| {
			status = Response.status(http_resp)
			hdrs = InternalRpc.Headers.from_http_headers(Response.headers(http_resp))
			body_str = Str.from_utf8_lossy(Response.body(http_resp))
			has_err_status = match hdrs.get("skir-status") {
				Some(s) => s != "0" and InternalRpc.to_ascii_lower(Str.trim(s)) != "ok"
				None => False
			}
			if status == 200 and !has_err_status {
				match method.response_serializer.from_json_with_options(body_str, keep) {
					Ok(val) => Ok(val)
					Err(err) => Err(InternalRpc.RpcError.new(Internal, "failed to decode response: ${err}").with_headers(hdrs))
				}
			} else {
				Err(InternalRpc.RpcError.from_http_headers(status, hdrs, body_str))
			}
		}

		## Invokes a unary SkirRPC method using a platform-supplied HTTP sender.
		invoke! : SimpleRpcClient, (Request => Try(Response, Str)), Method(req, resp), req, SimpleCallOptions => Try(resp, RpcError)
		invoke! = |client, send!, method, req_val, opts| {
			http_req = build_request(client, method, req_val, opts)
			keep = match opts.keep_unrecognized_values {
				Some(k) => k
				None => client.keep_unrecognized_values
			}
			match send!(http_req) {
				Err(t_err) => Err(InternalRpc.RpcError.new(Unavailable, t_err))
				Ok(http_resp) => decode_response(method, http_resp, keep)
			}
		}

		## Alias for `invoke!` matching cross-language `invoke_remote` naming.
		invoke_remote! : SimpleRpcClient, (Request => Try(Response, Str)), Method(req, resp), req, SimpleCallOptions => Try(resp, RpcError)
		invoke_remote! = |client, send!, method, req_val, opts|
			invoke!(client, send!, method, req_val, opts)
	}

	# =========================================================================
	# ServiceClient (DEPRECATED: Prefer SimpleRpcClient)
	# =========================================================================

	## DEPRECATED: Prefer `SimpleCallOptions` with `SimpleRpcClient`.
	CallOptions := {
		headers : List(Header) ?? [],
		keep_unrecognized_values : Bool ?? False,

		## Maximum allowed container nesting depth when deserializing incoming
		## request payloads.
		##
		## Setting a non-negative limit protects the server from denial-of-service
		## attacks (such as stack overflow) caused by maliciously crafted, deeply
		## nested JSON payloads. Requests exceeding this limit are rejected with
		## HTTP 400 before recursive parsing occurs.
		##
		## Negative values disable the check. Defaults to `128`.
		max_nesting_depth : I64 ?? 128,
		timeout_ms : [TimeoutMilliseconds(U64), NoTimeout] ?? NoTimeout,
	}

	## DEPRECATED: Prefer `RpcError` with `SimpleRpcClient`.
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

	## DEPRECATED: Prefer `SimpleRpcClient` for structured `RpcError` decoding,
	## case-insensitive `Headers`, and `keep_unrecognized_values = True` default.
	## Retained for 100% backward compatibility.
	ServiceClient :: { service_url : Str }.{
		new : Str -> Try(ServiceClient, Str)
		new = |raw_url| {
			validate_service_url(raw_url)?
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

HandlerError : [
	RpcErr(Skir.RpcError),
	LegacyServiceErr(Skir.ServiceError),
]

MethodMeta : {
	name : Str,
	number : I64,
	doc : Str,
	request_td : InternalJson.JsonValue,
	response_td : InternalJson.JsonValue,
}

RequestInput : [JsonVal(InternalJson.JsonValue), JsonCode(Str)]

PureEntry(meta, state) : {
	meta_info : MethodMeta,
	invoke_fn : RequestInput, Bool, I64, Bool, meta, state -> (Try(Str, HandlerError), state),
}

EffectfulEntry(meta) : {
	meta_info : MethodMeta,
	invoke! : RequestInput, Bool, I64, Bool, meta => Try(Str, HandlerError),
}

ParsedRpcCall : {
	lookup : [ByNumber(I64), ByName(Str)],
	readable : Bool,
	request_input : RequestInput,
}

validate_service_url : Str -> Try({}, Str)
validate_service_url = |raw_url| {
	if !(Str.starts_with(raw_url, "http://") or Str.starts_with(raw_url, "https://")) {
		return Err("service_url must start with http:// or https://")
	}
	if Str.contains(raw_url, "?") {
		return Err("service_url must not contain a query string ('?')")
	}
	if Str.contains(raw_url, "#") {
		return Err("service_url must not contain a fragment ('#')")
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
	Ok({})
}

extract_http_request_body : Request -> Str
extract_http_request_body = |http_req| {
	if Request.method_str(http_req) == "GET" {
		uri = Request.uri(http_req)
		match Str.split_first(uri, "?") {
			Ok(parts) => InternalRpc.percent_decode(parts.after)
			Err(_) => ""
		}
	} else {
		Str.from_utf8_lossy(Request.body(http_req))
	}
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

parse_rpc_request_body : Str, I64 -> Try(ParsedRpcCall, Str)
parse_rpc_request_body = |raw_body, max_nesting_depth| {
	trimmed = Str.trim_start(raw_body)
	if Str.starts_with(trimmed, "{") {
		if max_nesting_depth >= 0 {
			InternalJson.expect_depth_within_limit(raw_body, max_nesting_depth + 1) ? |e| "bad request: ${e}"
		}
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
				Ok({ lookup, readable: True, request_input: JsonVal(req_jv) })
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
		Ok({ lookup, readable, request_input: JsonCode(req_json_str) })
	}
}

handler_error_to_raw_response : HandlerError, Bool -> Skir.RawResponse
handler_error_to_raw_response = |err, can_send_unknown| match err {
	RpcErr(rpc_err) => {
		status = rpc_err.code.to_http_status()
		hdrs = rpc_err.to_http_headers()
		{
			data: rpc_err.message,
			status_code: status,
			content_type: "text/plain; charset=utf-8",
			headers: hdrs,
		}
	}
	LegacyServiceErr(svc_err) => match svc_err {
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

# 5. Legacy Service & ServiceClient backward compatibility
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

# 6. All 4 method descriptor types & AnyMethod union
expect {
	u : Skir.Method(Str, Str)
	u = { name: "Unary", number: 1, request_serializer: Skir.string_serializer(), response_serializer: Skir.string_serializer(), doc: "u" }
	rs : Skir.ResponseStreamingMethod(Str, Str)
	rs = { name: "ServerStream", number: 2, request_serializer: Skir.string_serializer(), response_serializer: Skir.string_serializer(), doc: "rs" }
	qs : Skir.RequestStreamingMethod(Str, Str)
	qs = { name: "ClientStream", number: 3, request_serializer: Skir.string_serializer(), response_serializer: Skir.string_serializer(), doc: "qs" }
	bs : Skir.BidiStreamingMethod(Str, Str)
	bs = { name: "BidiStream", number: 4, request_serializer: Skir.string_serializer(), response_serializer: Skir.string_serializer(), doc: "bs" }

	any_u : Skir.AnyMethod(Str, Str)
	any_u = Unary(u)
	any_rs : Skir.AnyMethod(Str, Str)
	any_rs = ResponseStreaming(rs)
	any_qs : Skir.AnyMethod(Str, Str)
	any_qs = RequestStreaming(qs)
	any_bs : Skir.AnyMethod(Str, Str)
	any_bs = BidiStreaming(bs)

	!any_u.request_stream()
		and !any_u.response_stream()
		and !any_rs.request_stream()
		and any_rs.response_stream()
		and any_qs.request_stream()
		and !any_qs.response_stream()
		and any_bs.request_stream()
		and any_bs.response_stream()
		and any_bs.name() == "BidiStream"
		and any_bs.number() == 4
}

# 7. Service.add_stateless_rpc_method + SimpleRpcClient round-trip with RpcError & string detail & GET query
expect {
	greet_method : Skir.Method(Str, Str)
	greet_method = {
		name: "Greet",
		number: 200,
		request_serializer: Skir.string_serializer(),
		response_serializer: Skir.string_serializer(),
		doc: "Greets a user",
	}

	svc =
		Skir.Service.empty()
			.add_stateless_rpc_method(
				greet_method,
				|name, _meta|
					if Str.is_empty(name) {
						Err(
							Skir.RpcError.new(InvalidArgument, "name must not be empty")
								.with_detail("field:name\n100% 🚀"),
						)
					} else {
						Ok("hello, ${name}")
					},
			)

	client = match Skir.SimpleRpcClient.with_options(
		"http://localhost:8787/rpc",
		{ default_headers: Skir.Headers.empty.set("X-App", "roc-test") },
	) {
		Ok(c) => c
		Err(e) => crash e
	}

	# Success POST round-trip
	ok_req = client.build_request(greet_method, "Alice", { headers: Skir.Headers.empty.set("X-Trace", "t1") })
	ok_http_resp = svc.handle_stateless_http_request(ok_req, {})
	ok_decoded = Skir.SimpleRpcClient.decode_response(greet_method, ok_http_resp, True)

	# Structured RpcError round-trip (headers + string detail)
	err_req = client.build_request(greet_method, "", {})
	err_http_resp = svc.handle_stateless_http_request(err_req, {})
	err_decoded = Skir.SimpleRpcClient.decode_response(greet_method, err_http_resp, True)

	# GET query-string unary request
	get_req =
		Request.from_method(HttpMethod.GET)
			.with_uri("http://localhost:8787/rpc?Greet%3A200%3A%3A%22Bob%22")
	get_resp = svc.handle_stateless_http_request(get_req, {})

	# URL validation rejects fragments
	bad_frag = Skir.SimpleRpcClient.new("http://localhost:8787/rpc#frag")

	err_ok = match err_decoded {
		Err(rpc_err) =>
			rpc_err.code == InvalidArgument
				and rpc_err.message == "name must not be empty"
				and rpc_err.detail == "field:name\n100% 🚀"
		Ok(_) => False
	}

	ok_req.method_str() == "POST"
		and Skir.Headers.from_http_headers(ok_req.headers()).get("x-app") == Some("roc-test")
		and Skir.Headers.from_http_headers(ok_req.headers()).get("x-trace") == Some("t1")
		and ok_decoded == Ok("hello, Alice")
		and err_http_resp.status() == 400
		and err_ok
		and get_resp.status() == 200
		and Str.from_utf8_lossy(get_resp.body()) == "\"hello, Bob\""
		and Try.is_err(bad_frag)
}

expect {
	# Serializer max_nesting_depth enforcement in JSON and binary formats
	int_ser = Skir.int32_serializer()
	list_ser = Skir.array_serializer(int_ser)
	nested_ser = Skir.array_serializer(list_ser)

	val = [[42]]
	json = nested_ser.to_dense_json(val)
	binary = nested_ser.to_bytes(val)
	json_bytes = Str.to_utf8(json)

	depth_checks_ok =
		nested_ser.from_json_with_max_nesting_depth(json, False, 2) == Ok(val)
			and Try.is_err(nested_ser.from_json_with_max_nesting_depth(json, False, 1))
			and nested_ser.from_json_with_max_nesting_depth(json, True, 2) == Ok(val)
			and Try.is_err(nested_ser.from_json_with_max_nesting_depth(json, True, 1))
			and nested_ser.from_bytes_with_max_nesting_depth(binary, False, 2) == Ok(val)
			and Try.is_err(nested_ser.from_bytes_with_max_nesting_depth(binary, False, 1))
			and nested_ser.from_bytes_with_max_nesting_depth(binary, True, 2) == Ok(val)
			and Try.is_err(nested_ser.from_bytes_with_max_nesting_depth(binary, True, 1))
			and nested_ser.from_bytes_with_max_nesting_depth(json_bytes, False, 2) == Ok(val)
			and Try.is_err(nested_ser.from_bytes_with_max_nesting_depth(json_bytes, False, 1))
			and nested_ser.from_bytes_with_max_nesting_depth(json_bytes, True, 2) == Ok(val)
			and Try.is_err(nested_ser.from_bytes_with_max_nesting_depth(json_bytes, True, 1))

	# Negative depth limits disable checks
	v1 = [42]
	j1 = list_ser.to_dense_json(v1)
	b1 = list_ser.to_bytes(v1)
	jb1 = Str.to_utf8(j1)
	neg_disables_ok =
		list_ser.from_json_with_max_nesting_depth(j1, False, -1) == Ok(v1)
			and list_ser.from_json_with_max_nesting_depth(j1, False, -2) == Ok(v1)
			and list_ser.from_bytes_with_max_nesting_depth(b1, False, -1) == Ok(v1)
			and list_ser.from_bytes_with_max_nesting_depth(b1, False, -2) == Ok(v1)
			and list_ser.from_bytes_with_max_nesting_depth(jb1, False, -1) == Ok(v1)
			and list_ser.from_bytes_with_max_nesting_depth(jb1, False, -2) == Ok(v1)

	# Zero depth allows scalars and rejects containers
	zero_ok =
		int_ser.from_json_with_max_nesting_depth("42", False, 0) == Ok(42)
			and int_ser.from_bytes_with_max_nesting_depth(int_ser.to_bytes(42), False, 0) == Ok(42)
			and int_ser.from_bytes_with_max_nesting_depth(Str.to_utf8("42"), False, 0) == Ok(42)
			and Try.is_err(list_ser.from_json_with_max_nesting_depth("[]", False, 0))
			and Try.is_err(list_ser.from_bytes_with_max_nesting_depth(list_ser.to_bytes([]), False, 0))
			and Try.is_err(list_ser.from_bytes_with_max_nesting_depth(Str.to_utf8("[]"), False, 0))

	# Binary scalar payloads with container-like bytes/chars are not misread as nesting
	str_ser = Skir.string_serializer()
	bytes_ser = Skir.bytes_serializer()
	i64_ser = Skir.int64_serializer()
	h64_ser = Skir.hash64_serializer()
	f32_ser = Skir.float32_serializer()
	f64_ser = Skir.float64_serializer()
	scalars_ok =
		int_ser.from_bytes_with_max_nesting_depth(int_ser.to_bytes(-1), False, 0) == Ok(-1)
			and int_ser.from_bytes_with_max_nesting_depth(int_ser.to_bytes(-1000), False, 0) == Ok(-1000)
			and int_ser.from_bytes_with_max_nesting_depth(int_ser.to_bytes(1000), False, 0) == Ok(1000)
			and i64_ser.from_bytes_with_max_nesting_depth(i64_ser.to_bytes(-9_223_372_036_854_775_808), False, 0) == Ok(-9_223_372_036_854_775_808)
			and h64_ser.from_bytes_with_max_nesting_depth(h64_ser.to_bytes(18_446_744_073_709_551_615), False, 0) == Ok(18_446_744_073_709_551_615)
			and Try.is_ok(f32_ser.from_bytes_with_max_nesting_depth(f32_ser.to_bytes(1.5), False, 0))
			and f64_ser.from_bytes_with_max_nesting_depth(f64_ser.to_bytes(1.5), False, 0) == Ok(1.5)
			and str_ser.from_bytes_with_max_nesting_depth(str_ser.to_bytes("[[[{"), False, 0) == Ok("[[[{")
			and bytes_ser.from_bytes_with_max_nesting_depth(bytes_ser.to_bytes([247, 250]), False, 0) == Ok([247, 250])

	depth_checks_ok and neg_disables_ok and zero_ok and scalars_ok
}

expect {
	# Service max_nesting_depth enforcement for colon-separated and JSON object bodies
	nested_ser = Skir.array_serializer(Skir.array_serializer(Skir.int32_serializer()))
	nested_method : Skir.Method(List(List(I32)), List(List(I32)))
	nested_method = {
		name: "Nested",
		number: 111,
		request_serializer: nested_ser,
		response_serializer: nested_ser,
		doc: "",
	}
	svc =
		Skir.Service.with_options({ max_nesting_depth: 2 })
			.add_stateless_rpc_method(nested_method, |req, _| Ok(req))

	r_ok_colon = svc.handle_stateless_request("Nested:111::[[1,2]]", {})
	r_err_colon = svc.handle_stateless_request("Nested:111::[[[1]]]", {})
	r_ok_json = svc.handle_stateless_request("{\"method\":\"Nested\",\"request\":[[1,2]]}", {})
	r_err_json = svc.handle_stateless_request("{\"method\":\"Nested\",\"request\":[[[1]]]}", {})

	r_ok_colon.status_code == 200
		and r_err_colon.status_code == 400
		and r_ok_json.status_code == 200
		and r_err_json.status_code == 400
}

expect {
	# Service expose_schema option (default True vs False)
	echo_method : Skir.Method(Str, Str)
	echo_method = {
		name: "Echo",
		number: 112,
		request_serializer: Skir.string_serializer(),
		response_serializer: Skir.string_serializer(),
		doc: "",
	}
	default_svc =
		Skir.Service.empty()
			.add_stateless_rpc_method(echo_method, |req, _| Ok("echo:${req}"))
	hidden_svc =
		Skir.Service.with_options({ expose_schema: False })
			.add_stateless_rpc_method(echo_method, |req, _| Ok("echo:${req}"))

	def_list = default_svc.handle_stateless_request("list", {})
	def_studio = default_svc.handle_stateless_request("studio", {})
	def_empty = default_svc.handle_stateless_request("", {})

	hid_list = hidden_svc.handle_stateless_request("list", {})
	hid_studio = hidden_svc.handle_stateless_request("studio", {})
	hid_empty = hidden_svc.handle_stateless_request("", {})
	hid_rpc = hidden_svc.handle_stateless_request("Echo:112::\"hello\"", {})

	def_list.status_code == 200
		and def_studio.status_code == 200
		and def_empty.status_code == 200
		and hid_list.status_code == 404
		and hid_list.content_type == "text/plain; charset=utf-8"
		and hid_list.data == "not found"
		and hid_studio.status_code == 404
		and hid_studio.content_type == "text/plain; charset=utf-8"
		and hid_studio.data == "not found"
		and hid_empty.status_code == 404
		and hid_empty.content_type == "text/plain; charset=utf-8"
		and hid_empty.data == "not found"
		and hid_rpc.status_code == 200
		and hid_rpc.data == "\"echo:hello\""
}
