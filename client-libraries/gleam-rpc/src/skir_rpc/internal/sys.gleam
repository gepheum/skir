import gleam/option.{type Option}

pub type Cell(a)

pub type CancelToken

pub type Channel(a)

pub type HealthRegistry

pub type HealthSubId

pub type ChanPopResult(a) {
  ChanItem(a)
  ChanClosed
  ChanTimeout
}

pub type FfiDecompressError {
  ResourceExhausted
  DataError(String)
}

@external(erlang, "skir_rpc_sys_ffi", "now_ms")
pub fn now_ms() -> Int

@external(erlang, "skir_rpc_sys_ffi", "sleep_ms")
pub fn sleep_ms(ms: Int) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "random_float")
pub fn random_float() -> Float

@external(erlang, "skir_rpc_sys_ffi", "gzip_compress")
pub fn gzip_compress(data: BitArray) -> Result(BitArray, String)

@external(erlang, "skir_rpc_sys_ffi", "gzip_decompress_bounded")
pub fn gzip_decompress_bounded(
  data: BitArray,
  max_bytes: Int,
) -> Result(BitArray, FfiDecompressError)

@external(erlang, "skir_rpc_sys_ffi", "deflate_compress")
pub fn deflate_compress(data: BitArray) -> Result(BitArray, String)

@external(erlang, "skir_rpc_sys_ffi", "deflate_decompress_bounded")
pub fn deflate_decompress_bounded(
  data: BitArray,
  max_bytes: Int,
) -> Result(BitArray, FfiDecompressError)

@external(erlang, "skir_rpc_sys_ffi", "dns_resolve")
pub fn dns_resolve(host: String) -> Result(List(String), String)

@external(erlang, "skir_rpc_sys_ffi", "cell_new")
pub fn cell_new(initial: a) -> Cell(a)

@external(erlang, "skir_rpc_sys_ffi", "cell_get")
pub fn cell_get(cell: Cell(a)) -> a

@external(erlang, "skir_rpc_sys_ffi", "cell_set")
pub fn cell_set(cell: Cell(a), value: a) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "cell_update")
pub fn cell_update(cell: Cell(a), fun: fn(a) -> a) -> a

@external(erlang, "skir_rpc_sys_ffi", "cancel_new")
pub fn cancel_new() -> CancelToken

@external(erlang, "skir_rpc_sys_ffi", "cancel_trigger")
pub fn cancel_trigger(token: CancelToken) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "cancel_is_cancelled")
pub fn cancel_is_cancelled(token: CancelToken) -> Bool

@external(erlang, "skir_rpc_sys_ffi", "cancel_on_cancel")
pub fn cancel_on_cancel(token: CancelToken, callback: fn() -> Nil) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "spawn_fn")
pub fn spawn_fn(fun: fn() -> Nil) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "chan_new")
pub fn chan_new() -> Channel(a)

@external(erlang, "skir_rpc_sys_ffi", "chan_push")
pub fn chan_push(chan: Channel(a), item: a) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "chan_close")
pub fn chan_close(chan: Channel(a)) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "chan_pop")
pub fn chan_pop(chan: Channel(a), timeout_ms: Int) -> ChanPopResult(a)

@external(erlang, "skir_rpc_sys_ffi", "url_encode")
pub fn url_encode(value: String) -> String

@external(erlang, "skir_rpc_sys_ffi", "url_decode")
pub fn url_decode(value: String) -> String

@external(erlang, "skir_rpc_sys_ffi", "health_new")
pub fn health_new() -> HealthRegistry

@external(erlang, "skir_rpc_sys_ffi", "health_set")
pub fn health_set(
  registry: HealthRegistry,
  service: String,
  status: String,
) -> Nil

@external(erlang, "skir_rpc_sys_ffi", "health_get")
pub fn health_get(
  registry: HealthRegistry,
  service: String,
) -> Result(String, Nil)

@external(erlang, "skir_rpc_sys_ffi", "health_subscribe")
pub fn health_subscribe(
  registry: HealthRegistry,
  service: String,
) -> #(HealthSubId, Channel(String))

@external(erlang, "skir_rpc_sys_ffi", "health_unsubscribe")
pub fn health_unsubscribe(
  registry: HealthRegistry,
  service: String,
  id: HealthSubId,
) -> Nil

/// Type-erased parent cancellation & deadline token for cascading downstream
/// calls (`parent_context` in `CallOptions`).
pub type ParentContext {
  ParentContext(deadline_epoch_ms: Option(Int), cancel_token: CancelToken)
}
