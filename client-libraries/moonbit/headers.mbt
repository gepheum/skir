///|
/// Case-insensitive multi-value HTTP/SkirRPC header map.
///
/// All header names are normalized to lowercase ASCII on storage and lookup.
/// Use `set` to replace all values for a header name and `append` to add an
/// additional value while preserving existing values.
pub struct Headers {
  priv entries_map : Map[String, Array[String]]
}

///|
fn normalize_header_name(name : String) -> String {
  name.to_lower()
}

///|
/// Creates an empty `Headers` container.
pub fn Headers::empty() -> Headers {
  { entries_map: {}, }
}

///|
/// Creates a `Headers` container from an array of `(name, value)` pairs.
///
/// Repeated header names preserve all values in insertion order (equivalent to
/// calling `append` for each pair).
pub fn Headers::of(pairs : Array[(String, String)]) -> Headers {
  let h = Headers::empty()
  for pair in pairs {
    let (k, v) = pair
    h.append(k, v)
  }
  h
}

///|
/// Creates a `Headers` container from a single-value `Map[String, String]`.
pub fn Headers::from_map(map : Map[String, String]) -> Headers {
  let h = Headers::empty()
  for k, v in map {
    h.set(k, v)
  }
  h
}

///|
/// Creates a `Headers` container from a multi-value `Map[String, Array[String]]`.
pub fn Headers::from_multi_map(map : Map[String, Array[String]]) -> Headers {
  let h = Headers::empty()
  for k, values in map {
    for v in values {
      h.append(k, v)
    }
  }
  h
}

///|
/// Sets `name` to a single `value`, replacing any previous values for `name`.
pub fn Headers::set(self : Headers, name : String, value : String) -> Unit {
  let key = normalize_header_name(name)
  self.entries_map.set(key, [value])
}

///|
/// Appends `value` to `name`, preserving any existing values for `name`.
pub fn Headers::append(self : Headers, name : String, value : String) -> Unit {
  let key = normalize_header_name(name)
  match self.entries_map.get(key) {
    Some(arr) => arr.push(value)
    None => self.entries_map.set(key, [value])
  }
}

///|
/// Removes all values associated with `name`.
pub fn Headers::delete(self : Headers, name : String) -> Unit {
  let key = normalize_header_name(name)
  self.entries_map.remove(key)
}

///|
/// Returns all values for `name` joined with `", "` (matching Web Fetch
/// `Headers.get`), or `None` if `name` is not present.
pub fn Headers::get(self : Headers, name : String) -> String? {
  let key = normalize_header_name(name)
  match self.entries_map.get(key) {
    Some(arr) =>
      if arr.is_empty() {
        None
      } else if arr.length() == 1 {
        Some(arr[0])
      } else {
        let sb = StringBuilder()
        for i, v in arr {
          if i > 0 {
            sb.write_string(", ")
          }
          sb.write_string(v)
        }
        Some(sb.to_string())
      }
    None => None
  }
}

///|
/// Returns the first value for `name`, or `None` if `name` is not present.
pub fn Headers::get_first(self : Headers, name : String) -> String? {
  let key = normalize_header_name(name)
  match self.entries_map.get(key) {
    Some(arr) => if arr.is_empty() { None } else { Some(arr[0]) }
    None => None
  }
}

///|
/// Returns a copy of all values for `name` (empty array if absent).
pub fn Headers::get_all(self : Headers, name : String) -> Array[String] {
  let key = normalize_header_name(name)
  match self.entries_map.get(key) {
    Some(arr) => arr.copy()
    None => []
  }
}

///|
/// Returns `true` if `name` has at least one value.
pub fn Headers::has(self : Headers, name : String) -> Bool {
  let key = normalize_header_name(name)
  match self.entries_map.get(key) {
    Some(arr) => !arr.is_empty()
    None => false
  }
}

///|
/// Returns `true` if this container has no header entries.
pub fn Headers::is_empty(self : Headers) -> Bool {
  for _, arr in self.entries_map {
    if !arr.is_empty() {
      return false
    }
  }
  true
}

///|
/// Returns all `(lowercase_name, value)` pairs in this container.
pub fn Headers::entries(self : Headers) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for k, arr in self.entries_map {
    for v in arr {
      out.push((k, v))
    }
  }
  out
}

///|
/// Returns a detached `Map[String, Array[String]]` snapshot of all headers.
pub fn Headers::to_multi_map(self : Headers) -> Map[String, Array[String]] {
  let out : Map[String, Array[String]] = Map([])
  for k, arr in self.entries_map {
    if !arr.is_empty() {
      out.set(k, arr.copy())
    }
  }
  out
}

///|
/// Returns a deep copy of this `Headers` container.
pub fn Headers::copy(self : Headers) -> Headers {
  { entries_map: self.to_multi_map(), }
}

///|
/// Returns a new `Headers` containing all entries from `self`, with every
/// header present in `overrides` replacing the corresponding entry in `self`.
pub fn Headers::overridden_with(self : Headers, overrides : Headers) -> Headers {
  let out = self.copy()
  for k, arr in overrides.entries_map {
    if !arr.is_empty() {
      out.entries_map.set(k, arr.copy())
    }
  }
  out
}

///|
/// Returns a new `Headers` containing all entries from `self` with all entries
/// from `other` appended.
pub fn Headers::merged_with(self : Headers, other : Headers) -> Headers {
  let out = self.copy()
  for k, arr in other.entries_map {
    for v in arr {
      out.append(k, v)
    }
  }
  out
}

///|
pub impl Eq for Headers with fn equal(self, other) {
  let m1 = self.to_multi_map()
  let m2 = other.to_multi_map()
  if m1.length() != m2.length() {
    return false
  }
  for k, arr1 in m1 {
    match m2.get(k) {
      Some(arr2) => if arr1 != arr2 { return false }
      None => return false
    }
  }
  true
}

///|
pub impl Show for Headers with fn output(self, logger) {
  logger.write_string("Headers(")
  let pairs = self.entries()
  for i, pair in pairs {
    if i > 0 {
      logger.write_string(", ")
    }
    let (k, v) = pair
    logger.write_string(k)
    logger.write_string(": ")
    logger.write_string(v)
  }
  logger.write_string(")")
}
