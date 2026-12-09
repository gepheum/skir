import gleam/dict.{type Dict}
import gleam/list
import gleam/string

/// An immutable, case-insensitive, multi-value HTTP/SkirRPC headers container.
///
/// Header names are normalized to lowercase ASCII on insertion and lookup.
/// Multiple values for the same header name preserve insertion order.
///
/// Use `set` to replace all values for a header name, or `append` to add
/// another value while keeping existing ones.
pub opaque type Headers {
  Headers(map: Dict(String, List(String)))
}

/// Returns an empty `Headers` container.
pub fn empty() -> Headers {
  Headers(map: dict.new())
}

/// Creates a `Headers` container from a list of `#(name, value)` pairs.
///
/// Multiple entries with the same name (case-insensitively) are appended in
/// order rather than overwriting previous entries.
pub fn of(pairs: List(#(String, String))) -> Headers {
  from_list(pairs)
}

/// Creates a `Headers` container from a list of `#(name, value)` pairs.
///
/// Multiple entries with the same name (case-insensitively) are appended in
/// order.
pub fn from_list(pairs: List(#(String, String))) -> Headers {
  list.fold(pairs, empty(), fn(acc, pair) { append(acc, pair.0, pair.1) })
}

/// Creates a `Headers` container from a map of header names to value lists.
pub fn from_multi_map(map: Dict(String, List(String))) -> Headers {
  dict.fold(map, empty(), fn(acc, key, values) {
    list.fold(values, acc, fn(inner, v) { append(inner, key, v) })
  })
}

/// Returns a new `Headers` with `name` set to a single `value`, replacing any
/// existing values for `name`.
pub fn set(headers: Headers, name: String, value: String) -> Headers {
  let key = normalize_name(name)
  Headers(map: dict.insert(headers.map, key, [value]))
}

/// Returns a new `Headers` with `value` appended to the existing values for
/// `name`.
pub fn append(headers: Headers, name: String, value: String) -> Headers {
  let key = normalize_name(name)
  let updated = case dict.get(headers.map, key) {
    Ok(existing) -> list.append(existing, [value])
    Error(_) -> [value]
  }
  Headers(map: dict.insert(headers.map, key, updated))
}

/// Returns a new `Headers` with all values for `name` removed.
pub fn delete(headers: Headers, name: String) -> Headers {
  let key = normalize_name(name)
  Headers(map: dict.delete(headers.map, key))
}

/// Returns all values for `name` joined with `", "` (matching standard HTTP
/// header semantics), or `Error(Nil)` if `name` is not present.
pub fn get(headers: Headers, name: String) -> Result(String, Nil) {
  let key = normalize_name(name)
  case dict.get(headers.map, key) {
    Ok([]) -> Error(Nil)
    Ok(values) -> Ok(string.join(values, ", "))
    Error(_) -> Error(Nil)
  }
}

/// Returns the first value for `name`, or `Error(Nil)` if `name` is not
/// present.
pub fn get_first(headers: Headers, name: String) -> Result(String, Nil) {
  let key = normalize_name(name)
  case dict.get(headers.map, key) {
    Ok([first, ..]) -> Ok(first)
    _ -> Error(Nil)
  }
}

/// Returns all values for `name` in insertion order, or `[]` if `name` is not
/// present.
pub fn get_all(headers: Headers, name: String) -> List(String) {
  let key = normalize_name(name)
  case dict.get(headers.map, key) {
    Ok(values) -> values
    Error(_) -> []
  }
}

/// Returns `True` if at least one value is stored for `name`.
pub fn has(headers: Headers, name: String) -> Bool {
  let key = normalize_name(name)
  case dict.get(headers.map, key) {
    Ok([_, ..]) -> True
    _ -> False
  }
}

/// Returns `True` if no headers are stored.
pub fn is_empty(headers: Headers) -> Bool {
  dict.is_empty(headers.map)
}

/// Returns a flat list of `#(lowercase_name, value)` entries.
pub fn entries(headers: Headers) -> List(#(String, String)) {
  dict.fold(headers.map, [], fn(acc, key, values) {
    let pairs = list.map(values, fn(v) { #(key, v) })
    list.append(acc, pairs)
  })
}

/// Returns a `Dict` mapping lowercase header names to their ordered value
/// lists.
pub fn to_multi_map(headers: Headers) -> Dict(String, List(String)) {
  headers.map
}

/// Returns a new `Headers` containing all entries from `base`, with any header
/// name present in `overrides` completely replaced by `overrides`'s values.
pub fn overridden_with(base: Headers, overrides: Headers) -> Headers {
  let merged =
    dict.fold(overrides.map, base.map, fn(acc, key, values) {
      dict.insert(acc, key, values)
    })
  Headers(map: merged)
}

/// Returns a new `Headers` containing all entries from `base`, with all values
/// from `extra` appended to matching header names.
pub fn merged_with(base: Headers, extra: Headers) -> Headers {
  dict.fold(extra.map, base, fn(acc, key, values) {
    list.fold(values, acc, fn(inner, v) { append(inner, key, v) })
  })
}

fn normalize_name(name: String) -> String {
  name
  |> string.trim()
  |> string.lowercase()
}
