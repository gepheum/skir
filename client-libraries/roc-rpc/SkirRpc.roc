import http.Method as HttpMethod
import http.Request
import http.Response
import skir.Skir
import skir.SkirInternal

## SkirRPC streaming protocol package for Roc 0.1.0 (`skir-roc-rpc`) — built for
## Skir, an open-source schema language and RPC protocol alternative to Protocol
## Buffers and gRPC across 20 languages.
##
## Implements the SkirRPC `application/skir` 5-byte length-prefixed framing
## protocol, `skir-timeout` header encoding/parsing, built-in health checking
## (`skir.health.Check` / `skir.health.Watch` / `GET /healthz`), platform-agnostic
## `RpcServer` (supporting all 4 RPC modes plus HTTP/1.1 `?list`, `?studio`, and
## `GET`/`POST` unary), and `StreamingRpcClient`.
##
## Because Roc 0.1.0 packages are pure (the host platform owns sockets and HTTP
## transport), both `RpcServer` and `StreamingRpcClient` operate over `http.Request`
## / `http.Response` and platform-supplied `send!` callbacks.
SkirRpc :: [].{
	# =========================================================================
	# Protocol Constants
	# =========================================================================

	content_type_skir : Str
	content_type_skir = "application/skir"

	header_skir_status : Str
	header_skir_status = "skir-status"

	header_skir_message : Str
	header_skir_message = "skir-message"

	header_skir_detail : Str
	header_skir_detail = "skir-detail"

	header_skir_timeout : Str
	header_skir_timeout = "skir-timeout"

	header_skir_encoding : Str
	header_skir_encoding = "skir-encoding"

	header_skir_accept_encoding : Str
	header_skir_accept_encoding = "skir-accept-encoding"

	flag_uncompressed : U8
	flag_uncompressed = 0x00

	flag_compressed : U8
	flag_compressed = 0x01

	flag_end_stream : U8
	flag_end_stream = 0x02

	default_max_message_bytes : U64
	default_max_message_bytes = 4_194_304

	default_min_compression_bytes : U64
	default_min_compression_bytes = 256

	## Returns `True` if `content_type` has media type `application/skir`
	## (ignoring optional parameters such as `; charset=...`).
	is_framed_content_type : Str -> Bool
	is_framed_content_type = |content_type| {
		media = match Str.split_first(content_type, ";") {
			Ok(parts) => parts.before
			Err(_) => content_type
		}
		SkirInternal.to_ascii_lower(Str.trim(media)) == content_type_skir
	}

	# =========================================================================
	# Timeout Formatting & Parsing (`skir-timeout`)
	# =========================================================================

	## Formats a timeout duration in milliseconds into the compact wire format
	## used by `skir-timeout` (up to 8 ASCII digits followed by `m`, `S`, `M`,
	## or `H`, matching gRPC's `grpc-timeout` grammar).
	format_skir_timeout : U64 -> Str
	format_skir_timeout = |timeout_ms| {
		clamped = if (timeout_ms == 0) 1 else timeout_ms
		if clamped < 100_000_000 {
			"${U64.to_str(clamped)}m"
		} else {
			seconds = (clamped + 999) // 1_000
			if seconds < 100_000_000 {
				"${U64.to_str(seconds)}S"
			} else {
				minutes = (seconds + 59) // 60
				if minutes < 100_000_000 {
					"${U64.to_str(minutes)}M"
				} else {
					raw_hours = (minutes + 59) // 60
					hours = if (raw_hours > 99_999_999) 99_999_999 else raw_hours
					"${U64.to_str(hours)}H"
				}
			}
		}
	}

	## Parses a `skir-timeout` wire header (`<1..8 digits><n|u|m|S|M|H>`) into
	## milliseconds, or returns `None` if invalid.
	parse_skir_timeout : Str -> Skir.Option(U64)
	parse_skir_timeout = |raw| {
		trimmed = Str.trim(raw)
		bytes = Str.to_utf8(trimmed)
		total = List.len(bytes)
		if total < 2 or total > 9 {
			return None
		}
		unit_b = List.get(bytes, total - 1).ok_or(0)
		var $val = 0.U64
		var $i = 0.U64
		while $i < total - 1 {
			b = List.get(bytes, $i).ok_or(0)
			if b < 0x30 or b > 0x39 {
				return None
			}
			$val = ($val * 10) + U8.to_u64(b - 0x30)
			$i = $i + 1
		}
		match unit_b {
			0x48 => Some($val * 3_600_000) # 'H'
			0x4D => Some($val * 60_000) # 'M'
			0x53 => Some($val * 1_000) # 'S'
			0x6D => Some($val) # 'm'
			0x75 => {
				# 'u' (microseconds -> ceil to >= 1 ms)
				ms = ($val + 999) // 1_000
				Some(if (ms == 0) 1 else ms)
			}
			0x6E => {
				# 'n' (nanoseconds -> ceil to >= 1 ms)
				ms = ($val + 999_999) // 1_000_000
				Some(if (ms == 0) 1 else ms)
			}
			_ => None
		}
	}

	# =========================================================================
	# 5-Byte Length-Prefixed Framing (`application/skir`)
	# =========================================================================

	## Wire status code in a terminal `0x02` End-Of-Stream envelope (`0` = OK,
	## `1..16` = canonical `Skir.RpcErrorCode`).
	RpcStatus := [
		OkStatus,
		ErrorStatus(Skir.RpcErrorCode),
	].{
		wire_number : RpcStatus -> U8
		wire_number = |st| match st {
			OkStatus => 0
			ErrorStatus(c) => c.wire_number()
		}

		from_wire_number : U8 -> RpcStatus
		from_wire_number = |n|
			if n == 0 {
				OkStatus
			} else {
				match Skir.RpcErrorCode.from_wire_number(n) {
					Ok(c) => ErrorStatus(c)
					Err(_) => ErrorStatus(Unknown)
				}
			}

		is_ok : RpcStatus -> Bool
		is_ok = |st| match st {
			OkStatus => True
			ErrorStatus(_) => False
		}

		is_eq : RpcStatus, RpcStatus -> Bool
		is_eq = |a, b| wire_number(a) == wire_number(b)
	}

	## Terminal End-Of-Stream envelope decoded from or encoded into a `0x02`
	## SkirRPC frame (`{ code, message?, detail?, trailers? }`).
	EndStreamEnvelope := {
		status : RpcStatus,
		message : Str,
		detail : Str,
		headers : Skir.Headers,
	}.{
		ok : EndStreamEnvelope
		ok = {
			status: OkStatus,
			message: "",
			detail: "",
			headers: Skir.Headers.empty,
		}

		ok_with_headers : Skir.Headers -> EndStreamEnvelope
		ok_with_headers = |trailers| {
			status: OkStatus,
			message: "",
			detail: "",
			headers: trailers,
		}

		from_error : Skir.RpcError -> EndStreamEnvelope
		from_error = |err| {
			status: ErrorStatus(err.code),
			message: err.message,
			detail: err.detail,
			headers: err.headers,
		}

		from_error_with_headers : Skir.RpcError, Skir.Headers -> EndStreamEnvelope
		from_error_with_headers = |err, trailers| {
			status: ErrorStatus(err.code),
			message: err.message,
			detail: err.detail,
			headers: err.headers.overridden_with(trailers),
		}

		to_rpc_error : EndStreamEnvelope -> Skir.Option(Skir.RpcError)
		to_rpc_error = |env| match env.status {
			OkStatus => None
			ErrorStatus(code) => Some({
				code,
				message: env.message,
				detail: env.detail,
				headers: env.headers,
			})
		}

		is_eq : EndStreamEnvelope, EndStreamEnvelope -> Bool
		is_eq = |a, b|
			a.status == b.status
				and a.message == b.message
				and a.detail == b.detail
				and a.headers == b.headers
	}

	## Decoded frame emitted by `FrameDecoder.push` / `decode_frames`.
	DecodedFrame := [
		MessageFrame(List(U8)),
		EndStreamFrame(EndStreamEnvelope),
	].{
		is_eq : DecodedFrame, DecodedFrame -> Bool
		is_eq = |a, b| match (a, b) {
			(MessageFrame(la), MessageFrame(lb)) => la == lb
			(EndStreamFrame(ea), EndStreamFrame(eb)) => ea == eb
			_ => False
		}
	}

	## Encodes an uncompressed message payload into a 5-byte length-prefixed
	## SkirRPC frame (`[0x00][length: u32 BE][payload]`).
	encode_message_frame : List(U8), U64 -> Try(List(U8), Skir.RpcError)
	encode_message_frame = |payload, max_message_bytes| {
		pay_len = List.len(payload)
		if pay_len > max_message_bytes {
			return Err(
				Skir.RpcError.new(
					ResourceExhausted,
					"Outbound message size (${U64.to_str(pay_len)} bytes) exceeds maximum (${U64.to_str(max_message_bytes)} bytes)",
				),
			)
		}
		Ok(build_raw_frame(flag_uncompressed, payload))
	}

	## Encodes a terminal `0x02` End-Of-Stream JSON envelope frame
	## (`[0x02][length: u32 BE][utf8_json]`).
	encode_end_stream_frame : EndStreamEnvelope, U64 -> Try(List(U8), Skir.RpcError)
	encode_end_stream_frame = |env, max_message_bytes| {
		init_fields : List((Str, SkirInternal.JsonValue))
		init_fields = [
			("code", JNumber(U8.to_str(env.status.wire_number()))),
		]
		var $fields = init_fields
		if !Str.is_empty(env.message) {
			$fields = List.append($fields, ("message", JString(env.message)))
		}
		if !Str.is_empty(env.detail) {
			$fields = List.append($fields, ("detail", JString(env.detail)))
		}
		if !env.headers.is_empty() {
			trailers_jv = headers_to_trailers_json(env.headers)
			$fields = List.append($fields, ("trailers", trailers_jv))
		}
		json_bytes = Str.to_utf8(SkirInternal.json_format_compact(JObject($fields)))
		pay_len = List.len(json_bytes)
		if pay_len > max_message_bytes {
			return Err(
				Skir.RpcError.new(
					ResourceExhausted,
					"End-stream envelope size (${U64.to_str(pay_len)} bytes) exceeds maximum (${U64.to_str(max_message_bytes)} bytes)",
				),
			)
		}
		Ok(build_raw_frame(flag_end_stream, json_bytes))
	}

	## Incremental 5-byte length-prefixed SkirRPC frame decoder.
	FrameDecoder :: {
		buffer : List(U8),
		max_message_bytes : U64,
	}.{
		empty : U64 -> FrameDecoder
		empty = |max_bytes| FrameDecoder.{
			buffer: [],
			max_message_bytes: max_bytes,
		}

		## Feeds a chunk of bytes into the decoder, returning the updated
		## decoder and all complete frames parsed so far.
		push : FrameDecoder, List(U8) -> Try((FrameDecoder, List(DecodedFrame)), Skir.RpcError)
		push = |dec, chunk| {
			combined =
				if List.is_empty(dec.buffer) {
					chunk
				} else {
					List.concat(dec.buffer, chunk)
				}
			total = List.len(combined)
			var $pos = 0.U64
			init_frames : List(DecodedFrame)
			init_frames = []
			var $frames = init_frames

			while $pos + 5 <= total {
				flags = List.get(combined, $pos).ok_or(0)
				if U8.bitwise_and(flags, 0xFC) != 0 {
					return Err(Skir.RpcError.new(Internal, "unknown SkirRPC frame flag bits: ${U8.to_str(flags)}"))
				}
				if U8.bitwise_and(flags, flag_compressed) != 0 {
					return Err(Skir.RpcError.new(Unimplemented, "compressed SkirRPC frames require a platform decompression codec"))
				}
				pay_len = U32.to_u64(read_u32_be(combined, $pos + 1))
				if pay_len > dec.max_message_bytes {
					return Err(
						Skir.RpcError.new(
							ResourceExhausted,
							"Inbound message size (${U64.to_str(pay_len)} bytes) exceeds maximum (${U64.to_str(dec.max_message_bytes)} bytes)",
						),
					)
				}
				if $pos + 5 + pay_len > total {
					break
				}
				payload = List.sublist(combined, { start: $pos + 5, len: pay_len })
				$pos = $pos + 5 + pay_len
				if U8.bitwise_and(flags, flag_end_stream) != 0 {
					env = parse_end_stream_envelope(payload)?
					$frames = List.append($frames, EndStreamFrame(env))
				} else {
					$frames = List.append($frames, MessageFrame(payload))
				}
			}

			rem =
				if $pos == 0 {
					combined
				} else if $pos >= total {
					[]
				} else {
					List.sublist(combined, { start: $pos, len: total - $pos })
				}
			Ok((FrameDecoder.{ buffer: rem, max_message_bytes: dec.max_message_bytes }, $frames))
		}

		## Verifies that no partial/truncated frame bytes remain at EOF.
		finish : FrameDecoder -> Try({}, Skir.RpcError)
		finish = |dec|
			if List.is_empty(dec.buffer) {
				Ok({})
			} else {
				Err(
					Skir.RpcError.new(
						DataLoss,
						"truncated SkirRPC frame: ${U64.to_str(List.len(dec.buffer))} trailing bytes at EOF",
					),
				)
			}
	}

	## Decodes a complete buffer of 5-byte length-prefixed SkirRPC frames,
	## failing with `DataLoss` if trailing partial bytes remain at EOF.
	decode_frames : List(U8), U64 -> Try(List(DecodedFrame), Skir.RpcError)
	decode_frames = |bytes, max_message_bytes| {
		(dec, frames) = FrameDecoder.empty(max_message_bytes).push(bytes)?
		dec.finish()?
		Ok(frames)
	}

	# =========================================================================
	# Built-in Health Check Descriptors (`-1` Check, `-2` Watch)
	# =========================================================================

	## Serving status values reported by SkirRPC's built-in health service.
	ServingStatus := [
		Serving,
		NotServing,
		Unknown,
		ServiceUnknown,
	].{
		to_str : ServingStatus -> Str
		to_str = |s| match s {
			Serving => "SERVING"
			NotServing => "NOT_SERVING"
			Unknown => "UNKNOWN"
			ServiceUnknown => "SERVICE_UNKNOWN"
		}

		from_str : Str -> Try(ServingStatus, Str)
		from_str = |raw| match Str.trim(raw) {
			"SERVING" => Ok(Serving)
			"NOT_SERVING" => Ok(NotServing)
			"UNKNOWN" => Ok(Unknown)
			"SERVICE_UNKNOWN" => Ok(ServiceUnknown)
			_ => Err("unknown ServingStatus: ${raw}")
		}

		is_eq : ServingStatus, ServingStatus -> Bool
		is_eq = |a, b| to_str(a) == to_str(b)
	}

	HealthCheckRequest : Str
	HealthCheckResponse : Str

	health_check_request_serializer : () -> Skir.Serializer(HealthCheckRequest)
	health_check_request_serializer = Skir.string_serializer

	health_check_response_serializer : () -> Skir.Serializer(HealthCheckResponse)
	health_check_response_serializer = Skir.string_serializer

	## Built-in Health Check unary method (`serviceName: Str -> ServingStatus`).
	## Method number `-1` is reserved for SkirRPC health checks.
	health_check_method : Skir.Method(HealthCheckRequest, HealthCheckResponse)
	health_check_method = {
		name: "skir.health.Check",
		number: -1,
		request_serializer: health_check_request_serializer(),
		response_serializer: health_check_response_serializer(),
		doc: "Checks the serving health status of a named service (or '' for the overall server).",
	}

	## Built-in Health Watch response-streaming method
	## (`serviceName: Str -> stream ServingStatus`).
	## Method number `-2` is reserved for SkirRPC health watches.
	health_watch_method : Skir.ResponseStreamingMethod(HealthCheckRequest, HealthCheckResponse)
	health_watch_method = {
		name: "skir.health.Watch",
		number: -2,
		request_serializer: health_check_request_serializer(),
		response_serializer: health_check_response_serializer(),
		doc: "Streams serving health status updates for a named service (or '' for the overall server).",
	}

	# =========================================================================
	# Platform-Agnostic RpcServer
	# =========================================================================

	ServerErrorInfo := {
		method_name : Str,
		method_number : I64,
		error : Skir.RpcError,
	}

	ServerCallContext(meta) := {
		method_name : Str,
		method_number : I64,
		request_headers : Skir.Headers,
		timeout_ms : Skir.Option(U64),
		meta : meta,
	}

	ServerInterceptCall(meta) := {
		method_name : Str,
		method_number : I64,
		headers : Skir.Headers,
		meta : meta,
	}

	ServerInterceptor(meta) : ServerInterceptCall(meta) -> Try(ServerInterceptCall(meta), Skir.RpcError)

	## Configuration options for `RpcServer`.
	##
	## - `keep_unrecognized_values`: Whether to keep unrecognized fields and enum
	##   variants when deserializing requests. Defaults to `False`.
	##   **WARNING:** Only enable this for data from trusted sources. Malicious actors could inject fields with IDs not yet defined in your schema. If you preserve this data and later define those IDs in a future schema version, the injected data could be deserialized as valid fields, leading to security vulnerabilities or data corruption.
	## - `max_receive_message_bytes`: Maximum inbound message payload size (default 4 MiB).
	## - `max_send_message_bytes`: Maximum outbound message payload size (default 4 MiB).
	## - `base_path`: Optional URL path prefix (e.g. `"/rpc"`). Defaults to `""`.
	## - `enable_health_service`: Enables `GET /healthz`, `skir.health.Check` (`-1`),
	##   and `skir.health.Watch` (`-2`). Defaults to `True`.
	## - `enable_cors`: Enables CORS `OPTIONS` preflight responses and headers.
	##   Defaults to `False`.
	## - `studio_app_js_url`: URL of the Skir Studio standalone JS bundle.
	##   Only used when `expose_schema` is `True` (the default).
	## - `expose_schema`: Whether to expose the service's method signatures and
	##   schema via the `?list` reflection endpoint and the `?studio` (or empty
	##   query) Skir Studio web UI. When `False`, requests to `?list`, `?studio`,
	##   or an empty query return HTTP 404 (`"not found"`), while normal RPC calls
	##   continue to work. Defaults to `True`.
	## - `interceptors`: Ordered list of `ServerInterceptor` functions executed
	##   before every framed SkirRPC handler.
	RpcServerOptions(meta) := {
		keep_unrecognized_values : Bool ?? False,

		## Maximum allowed container nesting depth when deserializing incoming
		## request payloads (both Skir binary and JSON).
		##
		## Setting a non-negative limit protects the server from denial-of-service
		## attacks (such as stack overflow) caused by maliciously crafted, deeply
		## nested payloads. Requests exceeding this limit are rejected with
		## `InvalidArgument` (framed) or HTTP 400 (HTTP/1.1 unary) before recursive
		## parsing occurs.
		##
		## Negative values disable the check. Defaults to `128`.
		max_nesting_depth : I64 ?? 128,
		max_receive_message_bytes : U64 ?? 4_194_304,
		max_send_message_bytes : U64 ?? 4_194_304,
		base_path : Str ?? "",
		enable_health_service : Bool ?? True,
		enable_cors : Bool ?? False,
		studio_app_js_url : Str ?? "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
		expose_schema : Bool ?? True,
		interceptors : List(ServerInterceptor(meta)) ?? [],
	}

	## Platform-agnostic SkirRPC server dispatcher supporting all 4 RPC modes
	## (unary, response-streaming, request-streaming, bidi-streaming) over
	## framed `application/skir` streams, plus `GET /healthz`, `?list`,
	## `?studio`, and HTTP/1.1 `GET`/`POST` unary requests on the same endpoint.
	RpcServer(meta) :: {
		options : RpcServerOptions(meta),
		entries : List(ServerMethodEntry(meta)),
		health_statuses : List((Str, ServingStatus)),
	}.{
		empty : () -> RpcServer(meta)
		empty = || with_options({})

		with_options : RpcServerOptions(meta) -> RpcServer(meta)
		with_options = |opts| RpcServer.{
			options: opts,
			entries: [],
			health_statuses: [("", Serving)],
		}

		## Sets the serving status for a named service (or `""` for the overall server).
		set_health_status : RpcServer(meta), Str, ServingStatus -> RpcServer(meta)
		set_health_status = |srv, service_name, status| {
			filtered = List.keep_if(srv.health_statuses, |(k, _)| k != service_name)
			RpcServer.{
				options: srv.options,
				entries: srv.entries,
				health_statuses: List.append(filtered, (service_name, status)),
			}
		}

		## Looks up the registered serving status for a named service.
		get_health_status : RpcServer(meta), Str -> Skir.Option(ServingStatus)
		get_health_status = |srv, service_name| {
			for (k, v) in srv.health_statuses {
				if k == service_name {
					return Some(v)
				}
			}
			None
		}

		## Registers a unary method handler returning `Try((resp, trailers), Skir.RpcError)`.
		add_unary_method : RpcServer(meta), Skir.Method(req, resp), (req, ServerCallContext(meta) -> Try((resp, Skir.Headers), Skir.RpcError)) -> RpcServer(meta)
		add_unary_method = |srv, method, handler| {
			entry : ServerMethodEntry(meta)
			entry = {
				meta_info: {
					name: method.name,
					number: method.number,
					doc: method.doc,
					request_stream: False,
					response_stream: False,
					request_td: SkirInternal.type_descriptor_to_json_value(method.request_serializer.type_descriptor()),
					response_td: SkirInternal.type_descriptor_to_json_value(method.response_serializer.type_descriptor()),
				},
				invoke_framed: |req_payloads, ctx, keep, max_depth| {
					if List.len(req_payloads) != 1 {
						return Err(Skir.RpcError.new(InvalidArgument, "unary RPC requires exactly 1 request message"))
					}
					first_payload = List.get(req_payloads, 0).ok_or([])
					req_val = decode_message_payload(method.request_serializer, first_payload, keep, max_depth)?
					(resp_val, trailers) = handler(req_val, ctx)?
					resp_bytes = method.response_serializer.to_bytes(resp_val)
					Ok(([resp_bytes], trailers))
				},
				invoke_unary_json: Some(
					|req_input, ctx, keep, max_depth, readable| {
						decoded = match req_input {
							JsonVal(req_jv) => SkirInternal.serializer_from_jv(method.request_serializer, req_jv, keep)
							JsonCode(code) => method.request_serializer.from_json_with_max_nesting_depth(code, keep, max_depth)
						}
						req_val = match decoded {
							Ok(v) => v
							Err(e) => {
								return Err(Skir.RpcError.new(InvalidArgument, "bad request: ${e}"))
							}
						}
						(resp_val, _trailers) = handler(req_val, ctx)?
						out_str =
							if readable {
								method.response_serializer.to_readable_json(resp_val)
							} else {
								method.response_serializer.to_dense_json(resp_val)
							}
						Ok(out_str)
					},
				),
			}
			upsert_entry(srv, entry)
		}

		## Convenience helper for unary handlers that do not emit trailing headers.
		add_unary : RpcServer(meta), Skir.Method(req, resp), (req, ServerCallContext(meta) -> Try(resp, Skir.RpcError)) -> RpcServer(meta)
		add_unary = |srv, method, handler|
			add_unary_method(
				srv,
				method,
				|req, ctx| {
					resp = handler(req, ctx)?
					Ok((resp, Skir.Headers.empty))
				},
			)

		## Registers a server-streaming (response-streaming) method handler.
		add_response_streaming_method : RpcServer(meta), Skir.ResponseStreamingMethod(req, resp), (req, ServerCallContext(meta) -> Try((List(resp), Skir.Headers), Skir.RpcError)) -> RpcServer(meta)
		add_response_streaming_method = |srv, method, handler| {
			entry : ServerMethodEntry(meta)
			entry = {
				meta_info: {
					name: method.name,
					number: method.number,
					doc: method.doc,
					request_stream: False,
					response_stream: True,
					request_td: SkirInternal.type_descriptor_to_json_value(method.request_serializer.type_descriptor()),
					response_td: SkirInternal.type_descriptor_to_json_value(method.response_serializer.type_descriptor()),
				},
				invoke_framed: |req_payloads, ctx, keep, max_depth| {
					if List.len(req_payloads) != 1 {
						return Err(Skir.RpcError.new(InvalidArgument, "response-streaming RPC requires exactly 1 request message"))
					}
					first_payload = List.get(req_payloads, 0).ok_or([])
					req_val = decode_message_payload(method.request_serializer, first_payload, keep, max_depth)?
					(resp_vals, trailers) = handler(req_val, ctx)?
					resp_payloads = List.map(resp_vals, |v| method.response_serializer.to_bytes(v))
					Ok((resp_payloads, trailers))
				},
				invoke_unary_json: None,
			}
			upsert_entry(srv, entry)
		}

		## Registers a client-streaming (request-streaming) method handler.
		add_request_streaming_method : RpcServer(meta), Skir.RequestStreamingMethod(req, resp), (List(req), ServerCallContext(meta) -> Try((resp, Skir.Headers), Skir.RpcError)) -> RpcServer(meta)
		add_request_streaming_method = |srv, method, handler| {
			entry : ServerMethodEntry(meta)
			entry = {
				meta_info: {
					name: method.name,
					number: method.number,
					doc: method.doc,
					request_stream: True,
					response_stream: False,
					request_td: SkirInternal.type_descriptor_to_json_value(method.request_serializer.type_descriptor()),
					response_td: SkirInternal.type_descriptor_to_json_value(method.response_serializer.type_descriptor()),
				},
				invoke_framed: |req_payloads, ctx, keep, max_depth| {
					var $reqs = List.with_capacity(List.len(req_payloads))
					for p in req_payloads {
						v = decode_message_payload(method.request_serializer, p, keep, max_depth)?
						$reqs = List.append($reqs, v)
					}
					(resp_val, trailers) = handler($reqs, ctx)?
					resp_bytes = method.response_serializer.to_bytes(resp_val)
					Ok(([resp_bytes], trailers))
				},
				invoke_unary_json: None,
			}
			upsert_entry(srv, entry)
		}

		## Registers a bidirectional-streaming method handler.
		add_bidi_streaming_method : RpcServer(meta), Skir.BidiStreamingMethod(req, resp), (List(req), ServerCallContext(meta) -> Try((List(resp), Skir.Headers), Skir.RpcError)) -> RpcServer(meta)
		add_bidi_streaming_method = |srv, method, handler| {
			entry : ServerMethodEntry(meta)
			entry = {
				meta_info: {
					name: method.name,
					number: method.number,
					doc: method.doc,
					request_stream: True,
					response_stream: True,
					request_td: SkirInternal.type_descriptor_to_json_value(method.request_serializer.type_descriptor()),
					response_td: SkirInternal.type_descriptor_to_json_value(method.response_serializer.type_descriptor()),
				},
				invoke_framed: |req_payloads, ctx, keep, max_depth| {
					var $reqs = List.with_capacity(List.len(req_payloads))
					for p in req_payloads {
						v = decode_message_payload(method.request_serializer, p, keep, max_depth)?
						$reqs = List.append($reqs, v)
					}
					(resp_vals, trailers) = handler($reqs, ctx)?
					resp_payloads = List.map(resp_vals, |v| method.response_serializer.to_bytes(v))
					Ok((resp_payloads, trailers))
				},
				invoke_unary_json: None,
			}
			upsert_entry(srv, entry)
		}

		## Dispatches an incoming `http.Request` across:
		## 1. CORS `OPTIONS` preflight (when `enable_cors` is `True`)
		## 2. `GET {base_path}/healthz?service=<name>` (when `enable_health_service` is `True`)
		## 3. Framed `POST {base_path}/{name}:{number}` with `content-type: application/skir`
		## 4. Simple HTTP/1.1 unary (`?studio`, `?list`, `GET` query unary, `POST` colon/JSON unary)
		handle_http_request : RpcServer(meta), Request, meta -> Response
		handle_http_request = |srv, http_req, req_meta| {
			method_str = Request.method_str(http_req)
			req_headers = Skir.Headers.from_http_headers(Request.headers(http_req))
			(path, query) = split_uri_path_and_query(Request.uri(http_req))
			norm_base = normalize_base_path(srv.options.base_path)

			# 1. CORS preflight
			if method_str == "OPTIONS" and srv.options.enable_cors {
				return apply_cors_headers(Response.from_status(204))
			}

			resp =
				# 2. GET {base_path}/healthz
				if method_str == "GET" and srv.options.enable_health_service and path == "${norm_base}/healthz" {
					handle_healthz(srv, query)
				} else if method_str == "POST" and is_framed_request(req_headers) {
					# 3. Framed SkirRPC stream (`application/skir`)
					handle_framed_request(srv, path, norm_base, req_headers, Request.body(http_req), req_meta)
				} else {
					# 4. Simple HTTP/1.1 unary (?studio, ?list, GET query, POST body)
					if method_str == "GET" {
						raw_body = SkirInternal.percent_decode(query)
						handle_simple_unary(srv, raw_body, req_headers, req_meta)
					} else {
						cl_exceeded = match req_headers.get("content-length") {
							Some(cl_str) => match U64.from_str(Str.trim(cl_str)) {
								Ok(cl) => cl > srv.options.max_receive_message_bytes
								Err(_) => False
							}
							None => False
						}
						body_bytes = Request.body(http_req)
						if cl_exceeded or List.len(body_bytes) > srv.options.max_receive_message_bytes {
							Response.from_status(413)
								.add_header("content-type", "text/plain; charset=utf-8")
								.with_body(Str.to_utf8("Payload Too Large"))
						} else {
							raw_body = Str.from_utf8_lossy(body_bytes)
							handle_simple_unary(srv, raw_body, req_headers, req_meta)
						}
					}
				}

			if srv.options.enable_cors {
				apply_cors_headers(resp)
			} else {
				resp
			}
		}
	}

	# =========================================================================
	# Platform-Agnostic StreamingRpcClient
	# =========================================================================

	## Retry configuration for unary RPCs on `StreamingRpcClient`.
	##
	## Defaults match the cross-language SkirRPC specification:
	## - `max_attempts`: `3`
	## - `initial_backoff_ms`: `100`
	## - `max_backoff_ms`: `5000`
	## - `backoff_multiplier`: `2.0`
	## - `jitter`: `0.2` (+/-20%)
	## - `retryable_codes`: `[Unavailable]`
	RetryPolicy := {
		max_attempts : U32 ?? 3,
		initial_backoff_ms : U64 ?? 100,
		max_backoff_ms : U64 ?? 5_000,
		backoff_multiplier : F64 ?? 2.0,
		jitter : F64 ?? 0.2,
		retryable_codes : List(Skir.RpcErrorCode) ?? [Unavailable],
	}

	ClientInterceptCall := {
		method_name : Str,
		method_number : I64,
		headers : Skir.Headers,
		timeout_ms : Skir.Option(U64),
	}

	ClientInterceptor : ClientInterceptCall -> Try(ClientInterceptCall, Skir.RpcError)

	## Per-call options for `StreamingRpcClient`.
	StreamingCallOptions := {
		headers : Skir.Headers ?? Skir.Headers.empty,
		keep_unrecognized_values : Skir.Option(Bool) ?? None,
		timeout_ms : Skir.Option(U64) ?? None,
		retry_policy : Skir.Option(RetryPolicy) ?? None,
	}

	## Client-level options for `StreamingRpcClient`.
	##
	## - `default_headers`: Default headers sent on every call.
	## - `keep_unrecognized_values`: Whether to keep unrecognized values when
	##   deserializing responses. Defaults to `True`.
	## - `max_send_message_bytes`: Maximum outbound message size (default 4 MiB).
	## - `max_receive_message_bytes`: Maximum inbound message size (default 4 MiB).
	## - `interceptors`: Ordered list of `ClientInterceptor` functions.
	## - `retry_policy`: Optional default retry policy for unary calls.
	StreamingClientOptions := {
		default_headers : Skir.Headers ?? Skir.Headers.empty,
		keep_unrecognized_values : Bool ?? True,
		max_send_message_bytes : U64 ?? 4_194_304,
		max_receive_message_bytes : U64 ?? 4_194_304,
		interceptors : List(ClientInterceptor) ?? [],
		retry_policy : Skir.Option(RetryPolicy) ?? None,
	}

	## Successful response from a framed `StreamingRpcClient` call, including
	## initial response headers and terminal End-Of-Stream trailers.
	CallResult(a) := {
		value : a,
		headers : Skir.Headers,
		trailers : Skir.Headers,
	}

	## Platform-agnostic SkirRPC framed client supporting all 4 RPC modes
	## (`application/skir` 5-byte length-prefixed framing), interceptors,
	## `skir-timeout`, trailing headers, string `RpcError.detail`, and health
	## checking (`check_health!`, `watch_health!`).
	StreamingRpcClient :: {
		service_url : Str,
		options : StreamingClientOptions,
	}.{
		new : Str -> Try(StreamingRpcClient, Str)
		new = |raw_url| with_options(raw_url, {})

		with_options : Str, StreamingClientOptions -> Try(StreamingRpcClient, Str)
		with_options = |raw_url, opts| {
			validate_client_url(raw_url)?
			trimmed = strip_trailing_slash(raw_url)
			Ok(StreamingRpcClient.{ service_url: trimmed, options: opts })
		}

		url : StreamingRpcClient -> Str
		url = |client| client.service_url

		default_headers : StreamingRpcClient -> Skir.Headers
		default_headers = |client| client.options.default_headers

		## Builds a framed `application/skir` `http.Request` for a unary `Method`.
		build_unary_request : StreamingRpcClient, Skir.Method(req, resp), req, StreamingCallOptions -> Try(Request, Skir.RpcError)
		build_unary_request = |client, method, req_val, opts| {
			payload = method.request_serializer.to_bytes(req_val)
			build_framed_request(client, method.name, method.number, [payload], opts)
		}

		## Decodes a framed `application/skir` `http.Response` for a unary `Method`.
		decode_unary_response : StreamingRpcClient, Skir.Method(req, resp), Response, StreamingCallOptions -> Try(CallResult(resp), Skir.RpcError)
		decode_unary_response = |client, method, http_resp, opts| {
			keep = resolve_keep_unrecognized(client, opts)
			(payloads, resp_hdrs, trailers) = decode_framed_http_response(http_resp, client.options.max_receive_message_bytes)?
			if List.len(payloads) != 1 {
				return Err(
					Skir.RpcError.new(Internal, "expected 1 response message for unary RPC, got ${U64.to_str(List.len(payloads))}")
						.with_headers(resp_hdrs),
				)
			}
			first = List.get(payloads, 0).ok_or([])
			val = decode_message_payload(method.response_serializer, first, keep, -1)?
			Ok({ value: val, headers: resp_hdrs, trailers })
		}

		## Invokes a unary `Method` over a platform-supplied `send!` callback.
		invoke_unary! : StreamingRpcClient, (Request => Try(Response, Str)), Skir.Method(req, resp), req, StreamingCallOptions => Try(CallResult(resp), Skir.RpcError)
		invoke_unary! = |client, send!, method, req_val, opts| {
			http_req = build_unary_request(client, method, req_val, opts)?
			match send!(http_req) {
				Err(msg) => Err(Skir.RpcError.new(Unavailable, msg))
				Ok(http_resp) => decode_unary_response(client, method, http_resp, opts)
			}
		}

		## Builds a framed `application/skir` `http.Request` for a response-streaming method.
		build_response_streaming_request : StreamingRpcClient, Skir.ResponseStreamingMethod(req, resp), req, StreamingCallOptions -> Try(Request, Skir.RpcError)
		build_response_streaming_request = |client, method, req_val, opts| {
			payload = method.request_serializer.to_bytes(req_val)
			build_framed_request(client, method.name, method.number, [payload], opts)
		}

		## Decodes a framed `application/skir` `http.Response` for a response-streaming method.
		decode_response_streaming_response : StreamingRpcClient, Skir.ResponseStreamingMethod(req, resp), Response, StreamingCallOptions -> Try(CallResult(List(resp)), Skir.RpcError)
		decode_response_streaming_response = |client, method, http_resp, opts| {
			keep = resolve_keep_unrecognized(client, opts)
			(payloads, resp_hdrs, trailers) = decode_framed_http_response(http_resp, client.options.max_receive_message_bytes)?
			vals = decode_all_messages(method.response_serializer, payloads, keep)?
			Ok({ value: vals, headers: resp_hdrs, trailers })
		}

		## Invokes a response-streaming method over a platform-supplied `send!` callback.
		invoke_response_streaming! : StreamingRpcClient, (Request => Try(Response, Str)), Skir.ResponseStreamingMethod(req, resp), req, StreamingCallOptions => Try(CallResult(List(resp)), Skir.RpcError)
		invoke_response_streaming! = |client, send!, method, req_val, opts| {
			http_req = build_response_streaming_request(client, method, req_val, opts)?
			match send!(http_req) {
				Err(msg) => Err(Skir.RpcError.new(Unavailable, msg))
				Ok(http_resp) => decode_response_streaming_response(client, method, http_resp, opts)
			}
		}

		## Builds a framed `application/skir` `http.Request` for a request-streaming method.
		build_request_streaming_request : StreamingRpcClient, Skir.RequestStreamingMethod(req, resp), List(req), StreamingCallOptions -> Try(Request, Skir.RpcError)
		build_request_streaming_request = |client, method, req_vals, opts| {
			payloads = List.map(req_vals, |v| method.request_serializer.to_bytes(v))
			build_framed_request(client, method.name, method.number, payloads, opts)
		}

		## Decodes a framed `application/skir` `http.Response` for a request-streaming method.
		decode_request_streaming_response : StreamingRpcClient, Skir.RequestStreamingMethod(req, resp), Response, StreamingCallOptions -> Try(CallResult(resp), Skir.RpcError)
		decode_request_streaming_response = |client, method, http_resp, opts| {
			keep = resolve_keep_unrecognized(client, opts)
			(payloads, resp_hdrs, trailers) = decode_framed_http_response(http_resp, client.options.max_receive_message_bytes)?
			if List.len(payloads) != 1 {
				return Err(
					Skir.RpcError.new(Internal, "expected 1 response message for request-streaming RPC, got ${U64.to_str(List.len(payloads))}")
						.with_headers(resp_hdrs),
				)
			}
			first = List.get(payloads, 0).ok_or([])
			val = decode_message_payload(method.response_serializer, first, keep, -1)?
			Ok({ value: val, headers: resp_hdrs, trailers })
		}

		## Invokes a request-streaming method over a platform-supplied `send!` callback.
		invoke_request_streaming! : StreamingRpcClient, (Request => Try(Response, Str)), Skir.RequestStreamingMethod(req, resp), List(req), StreamingCallOptions => Try(CallResult(resp), Skir.RpcError)
		invoke_request_streaming! = |client, send!, method, req_vals, opts| {
			http_req = build_request_streaming_request(client, method, req_vals, opts)?
			match send!(http_req) {
				Err(msg) => Err(Skir.RpcError.new(Unavailable, msg))
				Ok(http_resp) => decode_request_streaming_response(client, method, http_resp, opts)
			}
		}

		## Builds a framed `application/skir` `http.Request` for a bidi-streaming method.
		build_bidi_streaming_request : StreamingRpcClient, Skir.BidiStreamingMethod(req, resp), List(req), StreamingCallOptions -> Try(Request, Skir.RpcError)
		build_bidi_streaming_request = |client, method, req_vals, opts| {
			payloads = List.map(req_vals, |v| method.request_serializer.to_bytes(v))
			build_framed_request(client, method.name, method.number, payloads, opts)
		}

		## Decodes a framed `application/skir` `http.Response` for a bidi-streaming method.
		decode_bidi_streaming_response : StreamingRpcClient, Skir.BidiStreamingMethod(req, resp), Response, StreamingCallOptions -> Try(CallResult(List(resp)), Skir.RpcError)
		decode_bidi_streaming_response = |client, method, http_resp, opts| {
			keep = resolve_keep_unrecognized(client, opts)
			(payloads, resp_hdrs, trailers) = decode_framed_http_response(http_resp, client.options.max_receive_message_bytes)?
			vals = decode_all_messages(method.response_serializer, payloads, keep)?
			Ok({ value: vals, headers: resp_hdrs, trailers })
		}

		## Invokes a bidi-streaming method over a platform-supplied `send!` callback.
		invoke_bidi_streaming! : StreamingRpcClient, (Request => Try(Response, Str)), Skir.BidiStreamingMethod(req, resp), List(req), StreamingCallOptions => Try(CallResult(List(resp)), Skir.RpcError)
		invoke_bidi_streaming! = |client, send!, method, req_vals, opts| {
			http_req = build_bidi_streaming_request(client, method, req_vals, opts)?
			match send!(http_req) {
				Err(msg) => Err(Skir.RpcError.new(Unavailable, msg))
				Ok(http_resp) => decode_bidi_streaming_response(client, method, http_resp, opts)
			}
		}

		## Calls the built-in `skir.health.Check` (`-1`) unary method.
		check_health! : StreamingRpcClient, (Request => Try(Response, Str)), Str, StreamingCallOptions => Try(ServingStatus, Skir.RpcError)
		check_health! = |client, send!, service_name, opts| {
			res = invoke_unary!(client, send!, health_check_method, service_name, opts)?
			match ServingStatus.from_str(res.value) {
				Ok(st) => Ok(st)
				Err(e) => Err(Skir.RpcError.new(Internal, e))
			}
		}

		## Calls the built-in `skir.health.Watch` (`-2`) response-streaming method.
		watch_health! : StreamingRpcClient, (Request => Try(Response, Str)), Str, StreamingCallOptions => Try(List(ServingStatus), Skir.RpcError)
		watch_health! = |client, send!, service_name, opts| {
			res = invoke_response_streaming!(client, send!, health_watch_method, service_name, opts)?
			var $out = List.with_capacity(List.len(res.value))
			for raw in res.value {
				match ServingStatus.from_str(raw) {
					Ok(st) => {
						$out = List.append($out, st)
					}
					Err(e) => {
						return Err(Skir.RpcError.new(Internal, e))
					}
				}
			}
			Ok($out)
		}
	}
}

# =============================================================================
# Private Protocol Helpers
# =============================================================================

ServerMethodMeta : {
	name : Str,
	number : I64,
	doc : Str,
	request_stream : Bool,
	response_stream : Bool,
	request_td : SkirInternal.JsonValue,
	response_td : SkirInternal.JsonValue,
}

SimpleRequestInput : [JsonVal(SkirInternal.JsonValue), JsonCode(Str)]

ServerMethodEntry(meta) : {
	meta_info : ServerMethodMeta,
	invoke_framed : List(List(U8)), SkirRpc.ServerCallContext(meta), Bool, I64 -> Try((List(List(U8)), Skir.Headers), Skir.RpcError),
	invoke_unary_json : Skir.Option((SimpleRequestInput, SkirRpc.ServerCallContext(meta), Bool, I64, Bool -> Try(Str, Skir.RpcError))),
}

build_raw_frame : U8, List(U8) -> List(U8)
build_raw_frame = |flags, payload| {
	pay_len = U64.to_u32_wrap(List.len(payload))
	header = [
		flags,
		U32.to_u8_wrap(U32.shr_zf_wrap(pay_len, 24)),
		U32.to_u8_wrap(U32.shr_zf_wrap(pay_len, 16)),
		U32.to_u8_wrap(U32.shr_zf_wrap(pay_len, 8)),
		U32.to_u8_wrap(pay_len),
	]
	List.concat(header, payload)
}

read_u32_be : List(U8), U64 -> U32
read_u32_be = |bytes, pos| {
	b0 = List.get(bytes, pos).ok_or(0)
	b1 = List.get(bytes, pos + 1).ok_or(0)
	b2 = List.get(bytes, pos + 2).ok_or(0)
	b3 = List.get(bytes, pos + 3).ok_or(0)
	v0 = U32.shl_wrap(U8.to_u32(b0), 24)
	v1 = U32.shl_wrap(U8.to_u32(b1), 16)
	v2 = U32.shl_wrap(U8.to_u32(b2), 8)
	v3 = U8.to_u32(b3)
	U32.bitwise_or(U32.bitwise_or(v0, v1), U32.bitwise_or(v2, v3))
}

headers_to_trailers_json : Skir.Headers -> SkirInternal.JsonValue
headers_to_trailers_json = |hdrs| {
	init_seen : List(Str)
	init_seen = []
	var $seen_keys = init_seen
	for (k, _) in hdrs.entries() {
		var $already = False
		for sk in $seen_keys {
			if sk == k {
				$already = True
			}
		}
		if !$already {
			$seen_keys = List.append($seen_keys, k)
		}
	}
	obj_entries = List.map(
		$seen_keys,
		|k| {
			vals = List.map(hdrs.get_all(k), |v| SkirInternal.JsonValue.JString(v))
			(k, SkirInternal.JsonValue.JArray(vals))
		},
	)
	JObject(obj_entries)
}

parse_end_stream_envelope : List(U8) -> Try(SkirRpc.EndStreamEnvelope, Skir.RpcError)
parse_end_stream_envelope = |payload| {
	raw_str = Str.from_utf8_lossy(payload)
	jv = match SkirInternal.json_parse(raw_str) {
		Ok(v) => v
		Err(e) => {
			return Err(Skir.RpcError.new(Internal, "invalid End-Of-Stream JSON: ${e}"))
		}
	}
	match jv {
		JObject(entries) => {
			status = match SkirInternal.json_find_field(entries, "code") {
				Ok(JNumber(ns)) => match U8.from_str(ns) {
					Ok(n) => SkirRpc.RpcStatus.from_wire_number(n)
					Err(_) => ErrorStatus(Unknown)
				}
				Ok(JString(ss)) =>
					if SkirInternal.to_ascii_lower(Str.trim(ss)) == "ok" or Str.trim(ss) == "0" {
						OkStatus
					} else {
						match Skir.RpcErrorCode.from_str(ss) {
							Ok(c) => ErrorStatus(c)
							Err(_) => ErrorStatus(Unknown)
						}
					}
				_ => ErrorStatus(Unknown)
			}
			message = match SkirInternal.json_find_field(entries, "message") {
				Ok(JString(s)) => s
				_ => ""
			}
			detail = match SkirInternal.json_find_field(entries, "detail") {
				Ok(JString(s)) => s
				_ => ""
			}
			var $trailers = Skir.Headers.empty
			match SkirInternal.json_find_field(entries, "trailers") {
				Ok(JObject(t_entries)) => {
					for (tk, tv) in t_entries {
						match tv {
							JArray(arr) => {
								for item in arr {
									match item {
										JString(s) => {
											$trailers = $trailers.append(tk, s)
										}
										_ => {}
									}
								}
							}
							JString(s) => {
								$trailers = $trailers.append(tk, s)
							}
							_ => {}
						}
					}
				}
				_ => {}
			}
			Ok({
				status,
				message,
				detail,
				headers: $trailers,
			})
		}
		_ => Err(Skir.RpcError.new(Internal, "End-Of-Stream envelope must be a JSON object"))
	}
}

decode_message_payload : Skir.Serializer(a), List(U8), Bool, I64 -> Try(a, Skir.RpcError)
decode_message_payload = |serializer, payload, keep, max_nesting_depth|
	match serializer.from_bytes_with_max_nesting_depth(payload, keep, max_nesting_depth) {
		Ok(v) => Ok(v)
		Err(e) => Err(Skir.RpcError.new(InvalidArgument, "failed to decode Skir message: ${e}"))
	}

decode_all_messages : Skir.Serializer(a), List(List(U8)), Bool -> Try(List(a), Skir.RpcError)
decode_all_messages = |serializer, payloads, keep| {
	var $out = List.with_capacity(List.len(payloads))
	for p in payloads {
		v = decode_message_payload(serializer, p, keep, -1)?
		$out = List.append($out, v)
	}
	Ok($out)
}

upsert_entry : SkirRpc.RpcServer(meta), ServerMethodEntry(meta) -> SkirRpc.RpcServer(meta)
upsert_entry = |srv, entry| {
	filtered = List.keep_if(srv.entries, |e| e.meta_info.number != entry.meta_info.number)
	RpcServer.{
		options: srv.options,
		entries: List.append(filtered, entry),
		health_statuses: srv.health_statuses,
	}
}

split_uri_path_and_query : Str -> (Str, Str)
split_uri_path_and_query = |uri| {
	without_scheme =
		if Str.starts_with(uri, "https://") {
			rest = Str.drop_prefix(uri, "https://")
			match Str.split_first(rest, "/") {
				Ok(p) => "/${p.after}"
				Err(_) => "/"
			}
		} else if Str.starts_with(uri, "http://") {
			rest = Str.drop_prefix(uri, "http://")
			match Str.split_first(rest, "/") {
				Ok(p) => "/${p.after}"
				Err(_) => "/"
			}
		} else {
			uri
		}
	match Str.split_first(without_scheme, "?") {
		Ok(p) => (p.before, p.after)
		Err(_) => (without_scheme, "")
	}
}

normalize_base_path : Str -> Str
normalize_base_path = |base| {
	trimmed = Str.trim(base)
	if Str.is_empty(trimmed) or trimmed == "/" {
		""
	} else {
		no_trailing = strip_trailing_slash(trimmed)
		if Str.starts_with(no_trailing, "/") {
			no_trailing
		} else {
			"/${no_trailing}"
		}
	}
}

strip_trailing_slash : Str -> Str
strip_trailing_slash = |s|
	if Str.ends_with(s, "/") {
		Str.drop_suffix(s, "/")
	} else {
		s
	}

is_framed_request : Skir.Headers -> Bool
is_framed_request = |hdrs| match hdrs.get("content-type") {
	Some(ct) => SkirRpc.is_framed_content_type(ct)
	None => False
}

apply_cors_headers : Response -> Response
apply_cors_headers = |resp|
	resp
		.add_header("access-control-allow-origin", "*")
		.add_header("access-control-allow-methods", "GET, POST, OPTIONS")
		.add_header(
			"access-control-allow-headers",
			"content-type, skir-encoding, skir-accept-encoding, skir-timeout, *",
		)
		.add_header(
			"access-control-expose-headers",
			"skir-status, skir-message, skir-detail, skir-encoding",
		)

handle_healthz : SkirRpc.RpcServer(meta), Str -> Response
handle_healthz = |srv, query| {
	service_name = extract_query_param(query, "service")
	match srv.get_health_status(service_name) {
		Some(Serving) =>
			Response.from_status(200)
				.add_header("content-type", "text/plain; charset=utf-8")
				.with_body(Str.to_utf8("SERVING"))
		Some(st) =>
			Response.from_status(503)
				.add_header("content-type", "text/plain; charset=utf-8")
				.with_body(Str.to_utf8(st.to_str()))
		None =>
			Response.from_status(404)
				.add_header("content-type", "text/plain; charset=utf-8")
				.with_body(Str.to_utf8("SERVICE_UNKNOWN"))
	}
}

extract_query_param : Str, Str -> Str
extract_query_param = |query, target_key| {
	if Str.is_empty(query) {
		return ""
	}
	parts = Str.split_on(query, "&")
	for part in parts {
		match Str.split_first(part, "=") {
			Ok(kv) => {
				if kv.before == target_key {
					return SkirInternal.percent_decode(kv.after)
				}
			}
			Err(_) => {}
		}
	}
	""
}

parse_framed_method_path : Str, Str -> Try((Str, I64), Skir.RpcError)
parse_framed_method_path = |path, norm_base| {
	rel =
		if Str.is_empty(norm_base) {
			path
		} else if Str.starts_with(path, norm_base) {
			Str.drop_prefix(path, norm_base)
		} else {
			return Err(Skir.RpcError.new(NotFound, "path does not match base_path"))
		}
	segment =
		if Str.starts_with(rel, "/") {
			Str.drop_prefix(rel, "/")
		} else {
			rel
		}
	match Str.split_last(segment, ":") {
		Ok(parts) => match I64.from_str(parts.after) {
			Ok(num) => Ok((SkirInternal.percent_decode(parts.before), num))
			Err(_) => Err(Skir.RpcError.new(InvalidArgument, "invalid method number in path: ${segment}"))
		}
		Err(_) => Err(Skir.RpcError.new(NotFound, "missing :methodNumber in path: ${segment}"))
	}
}

build_framed_error_response : Skir.RpcError, U64 -> Response
build_framed_error_response = |err, max_send_bytes| {
	env = SkirRpc.EndStreamEnvelope.from_error(err)
	body_bytes = match SkirRpc.encode_end_stream_frame(env, max_send_bytes) {
		Ok(bs) => bs
		Err(_) => []
	}
	Response.from_status(200)
		.add_header("content-type", SkirRpc.content_type_skir)
		.with_body(body_bytes)
}

handle_framed_request : SkirRpc.RpcServer(meta), Str, Str, Skir.Headers, List(U8), meta -> Response
handle_framed_request = |srv, path, norm_base, req_headers, body_bytes, req_meta| {
	(method_name, method_num) = match parse_framed_method_path(path, norm_base) {
		Ok(p) => p
		Err(e) => {
			return build_framed_error_response(e, srv.options.max_send_message_bytes)
		}
	}

	# Run server interceptors
	init_call : SkirRpc.ServerInterceptCall(meta)
	init_call = {
		method_name,
		method_number: method_num,
		headers: req_headers,
		meta: req_meta,
	}
	var $intercept_call = init_call
	for interceptor in srv.options.interceptors {
		match interceptor($intercept_call) {
			Ok(next_call) => {
				$intercept_call = next_call
			}
			Err(e) => {
				return build_framed_error_response(e, srv.options.max_send_message_bytes)
			}
		}
	}

	timeout_ms = match $intercept_call.headers.get(SkirRpc.header_skir_timeout) {
		Some(raw_t) => SkirRpc.parse_skir_timeout(raw_t)
		None => None
	}

	ctx : SkirRpc.ServerCallContext(meta)
	ctx = {
		method_name,
		method_number: method_num,
		request_headers: $intercept_call.headers,
		timeout_ms,
		meta: $intercept_call.meta,
	}

	# Decode inbound frames
	decoded_frames = match SkirRpc.decode_frames(body_bytes, srv.options.max_receive_message_bytes) {
		Ok(fs) => fs
		Err(e) => {
			return build_framed_error_response(e, srv.options.max_send_message_bytes)
		}
	}
	init_req_payloads : List(List(U8))
	init_req_payloads = []
	var $req_payloads = init_req_payloads
	for f in decoded_frames {
		match f {
			MessageFrame(p) => {
				$req_payloads = List.append($req_payloads, p)
			}
			EndStreamFrame(_) => {}
		}
	}

	# Built-in health methods (-1 Check, -2 Watch)
	if srv.options.enable_health_service and (method_num == -1 or method_num == -2) {
		return handle_builtin_health_framed(srv, method_num, $req_payloads)
	}

	# Look up registered method by number
	init_found : Skir.Option(ServerMethodEntry(meta))
	init_found = None
	var $found = init_found
	for e in srv.entries {
		if e.meta_info.number == method_num {
			$found = Some(e)
		}
	}
	match $found {
		None => build_framed_error_response(
			Skir.RpcError.new(Unimplemented, "method not found: ${method_name}:${I64.to_str(method_num)}"),
			srv.options.max_send_message_bytes,
		)
		Some(entry) => {
			match (entry.invoke_framed)($req_payloads, ctx, srv.options.keep_unrecognized_values, srv.options.max_nesting_depth) {
				Err(rpc_err) => build_framed_error_response(rpc_err, srv.options.max_send_message_bytes)
				Ok((resp_payloads, trailers)) => encode_framed_success_response(resp_payloads, trailers, srv.options.max_send_message_bytes)
			}
		}
	}
}

handle_builtin_health_framed : SkirRpc.RpcServer(meta), I64, List(List(U8)) -> Response
handle_builtin_health_framed = |srv, method_num, req_payloads| {
	if List.len(req_payloads) != 1 {
		return build_framed_error_response(
			Skir.RpcError.new(InvalidArgument, "health RPC requires 1 request message"),
			srv.options.max_send_message_bytes,
		)
	}
	first = List.get(req_payloads, 0).ok_or([])
	service_name = match decode_message_payload(Skir.string_serializer(), first, False, srv.options.max_nesting_depth) {
		Ok(s) => s
		Err(e) => {
			return build_framed_error_response(e, srv.options.max_send_message_bytes)
		}
	}
	if method_num == -1 {
		match srv.get_health_status(service_name) {
			Some(st) => {
				resp_bytes = Skir.string_serializer().to_bytes(st.to_str())
				encode_framed_success_response([resp_bytes], Skir.Headers.empty, srv.options.max_send_message_bytes)
			}
			None => build_framed_error_response(
				Skir.RpcError.new(NotFound, "Unknown health service '${service_name}'"),
				srv.options.max_send_message_bytes,
			)
		}
	} else {
		# Health Watch (-2): immediately emits current status (or SERVICE_UNKNOWN)
		st = match srv.get_health_status(service_name) {
			Some(s) => s
			None => ServiceUnknown
		}
		resp_bytes = Skir.string_serializer().to_bytes(st.to_str())
		encode_framed_success_response([resp_bytes], Skir.Headers.empty, srv.options.max_send_message_bytes)
	}
}

encode_framed_success_response : List(List(U8)), Skir.Headers, U64 -> Response
encode_framed_success_response = |resp_payloads, trailers, max_send_bytes| {
	var $body = List.with_capacity(64)
	for p in resp_payloads {
		match SkirRpc.encode_message_frame(p, max_send_bytes) {
			Ok(frame) => {
				$body = List.concat($body, frame)
			}
			Err(e) => {
				return build_framed_error_response(e, max_send_bytes)
			}
		}
	}
	end_frame = match SkirRpc.encode_end_stream_frame(SkirRpc.EndStreamEnvelope.ok_with_headers(trailers), max_send_bytes) {
		Ok(f) => f
		Err(e) => {
			return build_framed_error_response(e, max_send_bytes)
		}
	}
	$body = List.concat($body, end_frame)
	Response.from_status(200)
		.add_header("content-type", SkirRpc.content_type_skir)
		.with_body($body)
}

handle_simple_unary : SkirRpc.RpcServer(meta), Str, Skir.Headers, meta -> Response
handle_simple_unary = |srv, raw_body, req_headers, req_meta| {
	if Str.is_empty(raw_body) or raw_body == "studio" {
		if !srv.options.expose_schema {
			return Response.from_status(404)
				.add_header("content-type", "text/plain; charset=utf-8")
				.with_body(Str.to_utf8("not found"))
		}
		html =
			"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>Skir Studio</title><link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>\"><script src=\"${srv.options.studio_app_js_url}\"></script></head><body><skir-studio-app></skir-studio-app></body></html>"
		return Response.from_status(200)
			.add_header("content-type", "text/html; charset=utf-8")
			.with_body(Str.to_utf8(html))
	}
	if raw_body == "list" {
		if !srv.options.expose_schema {
			return Response.from_status(404)
				.add_header("content-type", "text/plain; charset=utf-8")
				.with_body(Str.to_utf8("not found"))
		}
		# Exclude reserved health methods (-1, -2), include requestStream & responseStream
		visible = List.keep_if(srv.entries, |e| e.meta_info.number != -1 and e.meta_info.number != -2)
		method_objs = List.map(
			visible,
			|e| {
				m = e.meta_info
				base : List((Str, SkirInternal.JsonValue))
				base = [
					("method", JString(m.name)),
					("number", JNumber(I64.to_str(m.number))),
					("request", m.request_td),
					("response", m.response_td),
					("requestStream", JBool(m.request_stream)),
					("responseStream", JBool(m.response_stream)),
				]
				with_doc =
					if Str.is_empty(m.doc) {
						base
					} else {
						List.append(base, ("doc", JString(m.doc)))
					}
				SkirInternal.JsonValue.JObject(with_doc)
			},
		)
		payload = SkirInternal.json_format_pretty(JObject([("methods", JArray(method_objs))]))
		return Response.from_status(200)
			.add_header("content-type", "application/json")
			.with_body(Str.to_utf8(payload))
	}
	match parse_simple_rpc_body(raw_body, srv.options.max_nesting_depth) {
		Err(bad_msg) =>
			Response.from_status(400)
				.add_header("content-type", "text/plain; charset=utf-8")
				.with_body(Str.to_utf8(bad_msg))
		Ok(parsed) => {
			var $matches = []
			for e in srv.entries {
				is_match = match parsed.lookup {
					ByNumber(num) => e.meta_info.number == num
					ByName(nm) => e.meta_info.name == nm
				}
				if is_match {
					$matches = List.append($matches, e)
				}
			}
			if List.is_empty($matches) {
				Response.from_status(400)
					.add_header("content-type", "text/plain; charset=utf-8")
					.with_body(Str.to_utf8("bad request: method not found"))
			} else if List.len($matches) > 1 {
				Response.from_status(400)
					.add_header("content-type", "text/plain; charset=utf-8")
					.with_body(Str.to_utf8("bad request: ambiguous method name"))
			} else {
				match List.get($matches, 0) {
					Err(_) =>
						Response.from_status(400)
							.add_header("content-type", "text/plain; charset=utf-8")
							.with_body(Str.to_utf8("bad request: method not found"))
					Ok(entry) => match entry.invoke_unary_json {
						None =>
							Response.from_status(400)
								.add_header("content-type", "text/plain; charset=utf-8")
								.with_body(Str.to_utf8("bad request: streaming method requires application/skir"))
						Some(invoke_fn) => {
							ctx : SkirRpc.ServerCallContext(meta)
							ctx = {
								method_name: entry.meta_info.name,
								method_number: entry.meta_info.number,
								request_headers: req_headers,
								timeout_ms: None,
								meta: req_meta,
							}
							match invoke_fn(parsed.request_input, ctx, srv.options.keep_unrecognized_values, srv.options.max_nesting_depth, parsed.readable) {
								Ok(json_out) =>
									Response.from_status(200)
										.add_header("content-type", "application/json")
										.with_body(Str.to_utf8(json_out))
								Err(rpc_err) => {
									http_status = Skir.RpcErrorCode.to_http_status(rpc_err.code)
									var $resp =
										Response.from_status(http_status)
											.add_header("content-type", "text/plain; charset=utf-8")
									for h in rpc_err.to_http_headers().to_http_headers() {
										$resp = $resp.add_header(h.name, h.value)
									}
									$resp.with_body(Str.to_utf8(rpc_err.message))
								}
							}
						}
					}
				}
			}
		}
	}
}

SimpleParsedBody : {
	lookup : [ByNumber(I64), ByName(Str)],
	readable : Bool,
	request_input : SimpleRequestInput,
}

parse_simple_rpc_body : Str, I64 -> Try(SimpleParsedBody, Str)
parse_simple_rpc_body = |raw_body, max_nesting_depth| {
	trimmed = Str.trim_start(raw_body)
	if Str.starts_with(trimmed, "{") {
		if max_nesting_depth >= 0 {
			SkirInternal.json_expect_depth_within_limit(raw_body, max_nesting_depth + 1) ? |e| "bad request: ${e}"
		}
		root_jv = SkirInternal.json_parse(raw_body) ? |e| "bad request: invalid JSON (${e})"
		match root_jv {
			JObject(entries) => {
				method_jv = SkirInternal.json_find_field(entries, "method") ? |_| "bad request: missing 'method' field"
				req_jv = SkirInternal.json_find_field(entries, "request") ? |_| "bad request: missing 'request' field"
				lookup = match method_jv {
					JNumber(ns) => {
						num = I64.from_str(ns) ? |_| "bad request: invalid method number"
						ByNumber(num)
					}
					JString(ms) => match I64.from_str(ms) {
						Ok(num) => ByNumber(num)
						Err(_) => ByName(ms)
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

validate_client_url : Str -> Try({}, Str)
validate_client_url = |raw_url| {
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

resolve_keep_unrecognized : SkirRpc.StreamingRpcClient, SkirRpc.StreamingCallOptions -> Bool
resolve_keep_unrecognized = |client, opts| match opts.keep_unrecognized_values {
	Some(k) => k
	None => client.options.keep_unrecognized_values
}

build_framed_request : SkirRpc.StreamingRpcClient, Str, I64, List(List(U8)), SkirRpc.StreamingCallOptions -> Try(Request, Skir.RpcError)
build_framed_request = |client, method_name, method_number, payloads, opts| {
	init_call : SkirRpc.ClientInterceptCall
	init_call = {
		method_name,
		method_number,
		headers: client.options.default_headers.overridden_with(opts.headers),
		timeout_ms: opts.timeout_ms,
	}
	var $intercept_call = init_call
	for interceptor in client.options.interceptors {
		$intercept_call = interceptor($intercept_call)?
	}

	var $hdrs = $intercept_call.headers.set("content-type", SkirRpc.content_type_skir)
	http_timeout = match $intercept_call.timeout_ms {
		Some(ms) => {
			$hdrs = $hdrs.set(SkirRpc.header_skir_timeout, SkirRpc.format_skir_timeout(ms))
			TimeoutMilliseconds(ms)
		}
		None => NoTimeout
	}

	var $body = List.with_capacity(64)
	for p in payloads {
		frame = SkirRpc.encode_message_frame(p, client.options.max_send_message_bytes)?
		$body = List.concat($body, frame)
	}

	encoded_name = SkirInternal.percent_encode_uri_component(method_name)
	full_uri = "${client.service_url}/${encoded_name}:${I64.to_str(method_number)}"

	Ok(
		Request.from_method(HttpMethod.POST)
			.with_uri(full_uri)
			.with_headers($hdrs.to_http_headers())
			.with_body($body)
			.with_timeout(http_timeout),
	)
}

decode_framed_http_response : Response, U64 -> Try((List(List(U8)), Skir.Headers, Skir.Headers), Skir.RpcError)
decode_framed_http_response = |http_resp, max_recv_bytes| {
	status = Response.status(http_resp)
	resp_hdrs = Skir.Headers.from_http_headers(Response.headers(http_resp))
	body_bytes = Response.body(http_resp)

	if status != 200 or !is_framed_request(resp_hdrs) {
		body_str = Str.from_utf8_lossy(body_bytes)
		return Err(Skir.RpcError.from_http_headers(status, resp_hdrs, body_str))
	}

	frames = SkirRpc.decode_frames(body_bytes, max_recv_bytes)?
	init_messages : List(List(U8))
	init_messages = []
	var $messages = init_messages
	init_end_env : Skir.Option(SkirRpc.EndStreamEnvelope)
	init_end_env = None
	var $end_env = init_end_env

	for f in frames {
		match f {
			MessageFrame(p) => {
				$messages = List.append($messages, p)
			}
			EndStreamFrame(env) => {
				$end_env = Some(env)
			}
		}
	}

	match $end_env {
		Some(env) => match env.to_rpc_error() {
			Some(err) => Err(err)
			None => Ok(($messages, resp_hdrs, env.headers))
		}
		None =>
		# Fallback to HTTP headers if no 0x02 frame was sent
			match resp_hdrs.get(SkirRpc.header_skir_status) {
				Some(raw_st) => {
					lower = SkirInternal.to_ascii_lower(Str.trim(raw_st))
					if lower == "0" or lower == "ok" {
						Ok(($messages, resp_hdrs, Skir.Headers.empty))
					} else {
						Err(Skir.RpcError.from_http_headers(status, resp_hdrs, ""))
					}
				}
				None => Ok(($messages, resp_hdrs, Skir.Headers.empty))
			}
	}
}

# =============================================================================
# Unit & Wire-Format Compatibility Tests for SkirRpc
# =============================================================================

# 1. Exact 5-byte wire-format frame bytes & chunked incremental FrameDecoder
expect {
	# Payload "hello" (5 bytes: 0x68 0x65 0x6C 0x6C 0x6F)
	msg_payload = Str.to_utf8("\"hi\"")
	frame_res = SkirRpc.encode_message_frame(msg_payload, SkirRpc.default_max_message_bytes)
	expected_msg_frame : List(U8)
	expected_msg_frame = [0x00, 0x00, 0x00, 0x00, 0x04, 0x22, 0x68, 0x69, 0x22]

	end_env = SkirRpc.EndStreamEnvelope.ok_with_headers(
		Skir.Headers.empty.append("x-trailer", "a").append("x-trailer", "b"),
	)
	end_frame_res = SkirRpc.encode_end_stream_frame(end_env, SkirRpc.default_max_message_bytes)

	match (frame_res, end_frame_res) {
		(Ok(mf), Ok(ef)) => {
			combined = List.concat(mf, ef)
			# Feed byte-by-byte through FrameDecoder to test incremental chunking
			var $dec = SkirRpc.FrameDecoder.empty(SkirRpc.default_max_message_bytes)
			init_all_frames : List(SkirRpc.DecodedFrame)
			init_all_frames = []
			var $all_frames = init_all_frames
			var $ok = True
			for b in combined {
				match $dec.push([b]) {
					Ok((next_dec, fs)) => {
						$dec = next_dec
						$all_frames = List.concat($all_frames, fs)
					}
					Err(_) => {
						$ok = False
					}
				}
			}
			finish_ok = Try.is_ok($dec.finish())
			mf == expected_msg_frame
				and $ok
				and finish_ok
				and $all_frames == [MessageFrame(msg_payload), EndStreamFrame(end_env)]
		}
		_ => False
	}
}

# 2. Framing error handling: truncated frame (DataLoss), unknown flag (Internal), max_message_bytes (ResourceExhausted)
expect {
	trunc_res = SkirRpc.decode_frames([0x00, 0x00, 0x00, 0x00, 0x05, 0x01, 0x02], 1024)
	bad_flag_res = SkirRpc.decode_frames([0x08, 0x00, 0x00, 0x00, 0x00], 1024)
	too_big_encode = SkirRpc.encode_message_frame([1, 2, 3, 4, 5], 4)
	too_big_decode = SkirRpc.decode_frames([0x00, 0x00, 0x00, 0x00, 0x05, 1, 2, 3, 4, 5], 4)

	trunc_ok = match trunc_res {
		Err(e) => e.code == DataLoss
		Ok(_) => False
	}
	flag_ok = match bad_flag_res {
		Err(e) => e.code == Internal
		Ok(_) => False
	}
	big_enc_ok = match too_big_encode {
		Err(e) => e.code == ResourceExhausted
		Ok(_) => False
	}
	big_dec_ok = match too_big_decode {
		Err(e) => e.code == ResourceExhausted
		Ok(_) => False
	}

	trunc_ok and flag_ok and big_enc_ok and big_dec_ok
}

# 3. skir-timeout formatting & parsing across all 6 units (n, u, m, S, M, H)
expect {
	SkirRpc.format_skir_timeout(0) == "1m"
		and SkirRpc.format_skir_timeout(500) == "500m"
		and SkirRpc.format_skir_timeout(150_000_000) == "150000S"
		and SkirRpc.parse_skir_timeout("500m") == Some(500)
		and SkirRpc.parse_skir_timeout("30S") == Some(30_000)
		and SkirRpc.parse_skir_timeout("2M") == Some(120_000)
		and SkirRpc.parse_skir_timeout("1H") == Some(3_600_000)
		and SkirRpc.parse_skir_timeout("1500u") == Some(2)
		and SkirRpc.parse_skir_timeout("500n") == Some(1)
		and SkirRpc.parse_skir_timeout("invalid") == None
		and SkirRpc.parse_skir_timeout("123456789m") == None
}

# 4. RpcServer + StreamingRpcClient across all 4 RPC modes, trailers, interceptors, errors, & health
expect {
	m_unary : Skir.Method(I32, Str)
	m_unary = {
		name: "DoubleStr",
		number: 10,
		request_serializer: Skir.int32_serializer(),
		response_serializer: Skir.string_serializer(),
		doc: "Doubles an int32",
	}
	m_server_stream : Skir.ResponseStreamingMethod(I32, I32)
	m_server_stream = {
		name: "CountUp",
		number: 11,
		request_serializer: Skir.int32_serializer(),
		response_serializer: Skir.int32_serializer(),
		doc: "Counts 1..n",
	}
	m_client_stream : Skir.RequestStreamingMethod(I32, I32)
	m_client_stream = {
		name: "SumAll",
		number: 12,
		request_serializer: Skir.int32_serializer(),
		response_serializer: Skir.int32_serializer(),
		doc: "Sums stream of ints",
	}
	m_bidi : Skir.BidiStreamingMethod(Str, Str)
	m_bidi = {
		name: "EchoUpper",
		number: 13,
		request_serializer: Skir.string_serializer(),
		response_serializer: Skir.string_serializer(),
		doc: "Echoes each message with prefix",
	}

	auth_interceptor : SkirRpc.ServerInterceptor({})
	auth_interceptor = |call|
		match call.headers.get("x-auth") {
			Some("valid-token") => Ok(call)
			_ =>
				if call.method_number == -1 or call.method_number == -2 {
					Ok(call)
				} else {
					Err(
						Skir.RpcError.new(Unauthenticated, "missing or invalid x-auth header")
							.with_detail("auth_required\n100% 🚀"),
					)
				}
		}

	server =
		SkirRpc.RpcServer.with_options({
			base_path: "/rpc",
			enable_cors: True,
			interceptors: [auth_interceptor],
		})
			.set_health_status("billing", NotServing)
			.add_unary_method(
				m_unary,
				|n, _ctx|
					if n < 0 {
						Err(
							Skir.RpcError.new(InvalidArgument, "negative input")
								.with_detail("negative\n100% 🚀"),
						)
					} else {
						Ok(("val:${I32.to_str(n * 2)}", Skir.Headers.empty.set("x-done", "yes")))
					},
			)
			.add_response_streaming_method(
				m_server_stream,
				|n, _ctx| {
					var $items = []
					var $i = 1.I32
					while $i <= n {
						$items = List.append($items, $i)
						$i = $i + 1
					}
					Ok(($items, Skir.Headers.empty.set("x-count", I32.to_str(n))))
				},
			)
			.add_request_streaming_method(
				m_client_stream,
				|nums, _ctx| {
					var $sum = 0.I32
					for x in nums {
						$sum = $sum + x
					}
					Ok(($sum, Skir.Headers.empty))
				},
			)
			.add_bidi_streaming_method(
				m_bidi,
				|msgs, _ctx| {
					out = List.map(msgs, |m| "echo:${m}")
					Ok((out, Skir.Headers.empty.append("x-bidi", "1").append("x-bidi", "2")))
				},
			)

	client = match SkirRpc.StreamingRpcClient.with_options(
		"http://localhost:8787/rpc",
		{
			default_headers: Skir.Headers.empty.set("x-auth", "valid-token"),
		},
	) {
		Ok(c) => c
		Err(e) => crash e
	}

	dispatch = |req| server.handle_http_request(req, {})

	# Unary
	u_ok = match client.build_unary_request(m_unary, 21, { timeout_ms: Some(5000) }) {
		Ok(req) => match client.decode_unary_response(m_unary, dispatch(req), {}) {
			Ok(res) => res.value == "val:42" and res.trailers.get("x-done") == Some("yes")
			Err(_) => False
		}
		Err(_) => False
	}

	# Response-streaming
	rs_ok = match client.build_response_streaming_request(m_server_stream, 3, {}) {
		Ok(req) => match client.decode_response_streaming_response(m_server_stream, dispatch(req), {}) {
			Ok(res) => res.value == [1, 2, 3] and res.trailers.get("x-count") == Some("3")
			Err(_) => False
		}
		Err(_) => False
	}

	# Request-streaming
	cs_ok = match client.build_request_streaming_request(m_client_stream, [10, 20, 12], {}) {
		Ok(req) => match client.decode_request_streaming_response(m_client_stream, dispatch(req), {}) {
			Ok(res) => res.value == 42
			Err(_) => False
		}
		Err(_) => False
	}

	# Bidi-streaming
	bidi_ok = match client.build_bidi_streaming_request(m_bidi, ["a", "b"], {}) {
		Ok(req) => match client.decode_bidi_streaming_response(m_bidi, dispatch(req), {}) {
			Ok(res) => res.value == ["echo:a", "echo:b"] and res.trailers.get_all("x-bidi") == ["1", "2"]
			Err(_) => False
		}
		Err(_) => False
	}

	# Unauthenticated interceptor error + string detail round-trip
	unauth_client = match SkirRpc.StreamingRpcClient.new("http://localhost:8787/rpc") {
		Ok(c) => c
		Err(e) => crash e
	}
	unauth_ok = match unauth_client.build_unary_request(m_unary, 1, {}) {
		Ok(req) => match unauth_client.decode_unary_response(m_unary, dispatch(req), {}) {
			Err(e) =>
				e.code == Unauthenticated
					and e.detail == "auth_required\n100% 🚀"
			Ok(_) => False
		}
		Err(_) => False
	}

	# Built-in Health Check (-1), Watch (-2), and GET /healthz
	hc_ok = match client.build_unary_request(SkirRpc.health_check_method, "", {}) {
		Ok(req) => match client.decode_unary_response(SkirRpc.health_check_method, dispatch(req), {}) {
			Ok(res) => res.value == "SERVING"
			Err(_) => False
		}
		Err(_) => False
	}
	hw_ok = match client.build_response_streaming_request(SkirRpc.health_watch_method, "billing", {}) {
		Ok(req) => match client.decode_response_streaming_response(SkirRpc.health_watch_method, dispatch(req), {}) {
			Ok(res) => res.value == ["NOT_SERVING"]
			Err(_) => False
		}
		Err(_) => False
	}
	healthz_ok_resp = dispatch(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc/healthz"))
	healthz_billing_resp = dispatch(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc/healthz?service=billing"))
	healthz_unknown_resp = dispatch(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc/healthz?service=missing"))

	# ?list, ?studio, GET query unary, and SimpleRpcClient interop against RpcServer
	list_resp = dispatch(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc?list"))
	list_body = Str.from_utf8_lossy(Response.body(list_resp))
	studio_resp = dispatch(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc?studio"))
	simple_client = match Skir.SimpleRpcClient.new("http://localhost:8787/rpc") {
		Ok(c) => c
		Err(e) => crash e
	}
	simple_req = simple_client.build_request(m_unary, 7, {})
	simple_resp = Skir.SimpleRpcClient.decode_response(m_unary, dispatch(simple_req), True)
	simple_err_req = simple_client.build_request(m_unary, -1, {})
	simple_err_ok = match Skir.SimpleRpcClient.decode_response(m_unary, dispatch(simple_err_req), True) {
		Err(e) =>
			e.code == InvalidArgument
				and e.detail == "negative\n100% 🚀"
		Ok(_) => False
	}

	u_ok
		and rs_ok
		and cs_ok
		and bidi_ok
		and unauth_ok
		and hc_ok
		and hw_ok
		and Response.status(healthz_ok_resp) == 200
		and Str.from_utf8_lossy(Response.body(healthz_ok_resp)) == "SERVING"
		and Response.status(healthz_billing_resp) == 503
		and Response.status(healthz_unknown_resp) == 404
		and Str.contains(list_body, "\"requestStream\": true")
		and Str.contains(list_body, "\"responseStream\": true")
		and !Str.contains(list_body, "skir.health")
		and Str.contains(Str.from_utf8_lossy(Response.body(studio_resp)), "<skir-studio-app>")
		and simple_resp == Ok("val:14")
		and simple_err_ok
}

expect {
	# Framed Skir binary serialization, transparent JSON frame compat, and RpcServer max_nesting_depth
	echo_m : Skir.Method(Str, Str)
	echo_m = {
		name: "Echo",
		number: 201,
		request_serializer: Skir.string_serializer(),
		response_serializer: Skir.string_serializer(),
		doc: "",
	}
	nested_ser = Skir.array_serializer(Skir.array_serializer(Skir.int32_serializer()))
	deep_ser = Skir.array_serializer(nested_ser)
	nested_m : Skir.Method(List(List(I32)), List(List(I32)))
	nested_m = {
		name: "Nested",
		number: 202,
		request_serializer: nested_ser,
		response_serializer: nested_ser,
		doc: "",
	}
	srv =
		SkirRpc.RpcServer.with_options({ max_nesting_depth: 2 })
			.add_unary(echo_m, |req, _| Ok("echo:${req}"))
			.add_unary(nested_m, |req, _| Ok(req))

	client = match SkirRpc.StreamingRpcClient.new("http://localhost:8787") {
		Ok(c) => c
		Err(e) => crash e
	}

	# 1. Client outbound framed request uses Skir binary ("skir" prefix = [0x73, 0x6B, 0x69, 0x72])
	client_req_binary_ok = match client.build_unary_request(echo_m, "hi", {}) {
		Ok(http_req) => {
			dec = SkirRpc.FrameDecoder.empty(4_194_304)
			match dec.push(Request.body(http_req)) {
				Ok((_, [MessageFrame(p)])) =>
					List.sublist(p, { start: 0, len: 4 }) == [0x73, 0x6B, 0x69, 0x72]
				_ => False
			}
		}
		Err(_) => False
	}

	# 2. Server accepts incoming UTF-8 JSON frame transparently and replies in Skir binary
	json_req_frame = match SkirRpc.encode_message_frame(Str.to_utf8("\"from-json\""), 4_194_304) {
		Ok(f) => f
		Err(_) => []
	}
	json_http_req =
		Request.from_method(HttpMethod.POST)
			.with_uri("http://localhost:8787/Echo:201")
			.add_header("content-type", "application/skir")
			.with_body(json_req_frame)
	json_http_resp = srv.handle_http_request(json_http_req, {})
	server_reply_binary_ok = {
		dec = SkirRpc.FrameDecoder.empty(4_194_304)
		match dec.push(Response.body(json_http_resp)) {
			Ok((_, [MessageFrame(p), EndStreamFrame(env)])) =>
				env.status == OkStatus
					and List.sublist(p, { start: 0, len: 4 }) == [0x73, 0x6B, 0x69, 0x72]
					and Skir.string_serializer().from_bytes(p) == Ok("echo:from-json")
			_ => False
		}
	}

	# 3. Framed max_nesting_depth: depth 2 accepted, depth 3 binary & JSON rejected with InvalidArgument
	framed_depth2_ok = match client.build_unary_request(nested_m, [[1, 2]], {}) {
		Ok(req) => match client.decode_unary_response(nested_m, srv.handle_http_request(req, {}), {}) {
			Ok(res) => res.value == [[1, 2]]
			Err(_) => False
		}
		Err(_) => False
	}
	deep_bin_frame = match SkirRpc.encode_message_frame(deep_ser.to_bytes([[[1]]]), 4_194_304) {
		Ok(f) => f
		Err(_) => []
	}
	deep_bin_req =
		Request.from_method(HttpMethod.POST)
			.with_uri("http://localhost:8787/Nested:202")
			.add_header("content-type", "application/skir")
			.with_body(deep_bin_frame)
	framed_depth3_bin_err = match client.decode_unary_response(nested_m, srv.handle_http_request(deep_bin_req, {}), {}) {
		Err(e) => e.code == InvalidArgument
		Ok(_) => False
	}
	deep_json_frame = match SkirRpc.encode_message_frame(Str.to_utf8("[[[1]]]"), 4_194_304) {
		Ok(f) => f
		Err(_) => []
	}
	deep_json_req =
		Request.from_method(HttpMethod.POST)
			.with_uri("http://localhost:8787/Nested:202")
			.add_header("content-type", "application/skir")
			.with_body(deep_json_frame)
	framed_depth3_json_err = match client.decode_unary_response(nested_m, srv.handle_http_request(deep_json_req, {}), {}) {
		Err(e) => e.code == InvalidArgument
		Ok(_) => False
	}

	# 4. HTTP/1.1 unary fallback: colon & JSON object depth limits
	post_plain = |body|
		srv.handle_http_request(
			Request.from_method(HttpMethod.POST)
				.with_uri("http://localhost:8787/")
				.add_header("content-type", "text/plain")
				.with_body(Str.to_utf8(body)),
			{},
		)
	h1_ok_c = Response.status(post_plain("Nested:202::[[1,2]]")) == 200
	h1_err_c = Response.status(post_plain("Nested:202::[[[1]]]")) == 400
	h1_ok_j = Response.status(post_plain("{\"method\":\"Nested\",\"request\":[[1,2]]}")) == 200
	h1_err_j = Response.status(post_plain("{\"method\":\"Nested\",\"request\":[[[1]]]}")) == 400

	client_req_binary_ok
		and server_reply_binary_ok
		and framed_depth2_ok
		and framed_depth3_bin_err
		and framed_depth3_json_err
		and h1_ok_c
		and h1_err_c
		and h1_ok_j
		and h1_err_j
}

expect {
	# HTTP/1.1 simple unary POST max_receive_message_bytes cap (413 vs 200)
	echo_m : Skir.Method(Str, Str)
	echo_m = {
		name: "EchoLimit",
		number: 203,
		request_serializer: Skir.string_serializer(),
		response_serializer: Skir.string_serializer(),
		doc: "",
	}
	srv =
		SkirRpc.RpcServer.with_options({ max_receive_message_bytes: 64 })
			.add_unary(echo_m, |req, _| Ok("ok:${req}"))

	ok_resp = srv.handle_http_request(
		Request.from_method(HttpMethod.POST)
			.with_uri("http://localhost:8787/")
			.add_header("content-type", "text/plain")
			.with_body(Str.to_utf8("EchoLimit:203::\"hi\"")),
		{},
	)
	big_body = "EchoLimit:203::\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\""
	big_resp = srv.handle_http_request(
		Request.from_method(HttpMethod.POST)
			.with_uri("http://localhost:8787/")
			.add_header("content-type", "text/plain")
			.with_body(Str.to_utf8(big_body)),
		{},
	)
	cl_resp = srv.handle_http_request(
		Request.from_method(HttpMethod.POST)
			.with_uri("http://localhost:8787/")
			.add_header("content-type", "text/plain")
			.add_header("content-length", "100")
			.with_body(Str.to_utf8("EchoLimit:203::\"hi\"")),
		{},
	)

	Response.status(ok_resp) == 200
		and Response.status(big_resp) == 413
		and Response.status(cl_resp) == 413
}

expect {
	# RpcServer expose_schema option (default True vs False)
	echo_m : Skir.Method(Str, Str)
	echo_m = {
		name: "Echo",
		number: 204,
		request_serializer: Skir.string_serializer(),
		response_serializer: Skir.string_serializer(),
		doc: "",
	}
	default_srv =
		SkirRpc.RpcServer.with_options({ base_path: "/rpc" })
			.add_unary(echo_m, |req, _| Ok("echo:${req}"))
	hidden_srv =
		SkirRpc.RpcServer.with_options({ base_path: "/rpc", expose_schema: False })
			.add_unary(echo_m, |req, _| Ok("echo:${req}"))

	def_list = default_srv.handle_http_request(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc?list"), {})
	def_studio = default_srv.handle_http_request(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc?studio"), {})
	def_empty = default_srv.handle_http_request(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc"), {})

	hid_list = hidden_srv.handle_http_request(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc?list"), {})
	hid_studio = hidden_srv.handle_http_request(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc?studio"), {})
	hid_empty = hidden_srv.handle_http_request(Request.from_method(HttpMethod.GET).with_uri("http://localhost:8787/rpc"), {})
	hid_rpc = hidden_srv.handle_http_request(
		Request.from_method(HttpMethod.POST)
			.with_uri("http://localhost:8787/rpc")
			.add_header("content-type", "text/plain")
			.with_body(Str.to_utf8("Echo:204::\"hello\"")),
		{},
	)

	Response.status(def_list) == 200
		and Response.status(def_studio) == 200
		and Response.status(def_empty) == 200
		and Response.status(hid_list) == 404
		and Str.from_utf8_lossy(Response.body(hid_list)) == "not found"
		and Response.status(hid_studio) == 404
		and Str.from_utf8_lossy(Response.body(hid_studio)) == "not found"
		and Response.status(hid_empty) == 404
		and Str.from_utf8_lossy(Response.body(hid_empty)) == "not found"
		and Response.status(hid_rpc) == 200
		and Str.from_utf8_lossy(Response.body(hid_rpc)) == "\"echo:hello\""
}
