/// Case-insensitive multi-value HTTP/RPC headers container with Swift value semantics.
///
/// Header names are normalized to lowercase internally, while preserving the insertion
/// order of keys and values for each key.
public struct Headers: Sendable, Hashable, Sequence, ExpressibleByDictionaryLiteral,
  CustomStringConvertible
{
  private var keyOrder: [String]
  private var storage: [String: [String]]

  /// An empty `Headers` instance.
  public static let empty = Headers()

  /// Creates an empty `Headers` instance.
  public init() {
    self.keyOrder = []
    self.storage = [:]
  }

  /// Creates a `Headers` instance from a dictionary literal.
  public init(dictionaryLiteral elements: (String, String)...) {
    self.init()
    for (name, value) in elements {
      self.append(name, value)
    }
  }

  /// Creates a `Headers` instance from variadic `(name, value)` pairs, appending
  /// duplicate keys in order.
  public static func of(_ pairs: (String, String)...) -> Headers {
    var h = Headers()
    for (name, value) in pairs {
      h.append(name, value)
    }
    return h
  }

  /// Creates a `Headers` instance from a sequence of `(name, value)` pairs.
  public static func of<S: Sequence>(_ pairs: S) -> Headers where S.Element == (String, String) {
    var h = Headers()
    for (name, value) in pairs {
      h.append(name, value)
    }
    return h
  }

  /// Creates a `Headers` instance from a single-value `[String: String]` dictionary.
  public static func fromMap(_ map: [String: String]) -> Headers {
    var h = Headers()
    for (name, value) in map.sorted(by: { $0.key < $1.key }) {
      h.set(name, value)
    }
    return h
  }

  /// Creates a `Headers` instance from a multi-value `[String: [String]]` dictionary.
  public static func fromMultiMap(_ map: [String: [String]]) -> Headers {
    var h = Headers()
    for (name, values) in map.sorted(by: { $0.key < $1.key }) {
      for value in values {
        h.append(name, value)
      }
    }
    return h
  }

  // MARK: - Mutators

  /// Replaces all existing values for `name` (case-insensitive) with a single `value`.
  public mutating func set(_ name: String, _ value: String) {
    let key = name.lowercased()
    if storage[key] == nil {
      keyOrder.append(key)
    }
    storage[key] = [value]
  }

  /// Appends `value` to any existing values for `name` (case-insensitive).
  public mutating func append(_ name: String, _ value: String) {
    let key = name.lowercased()
    if storage[key] == nil {
      keyOrder.append(key)
      storage[key] = [value]
    } else {
      storage[key]?.append(value)
    }
  }

  /// Removes all values for `name` (case-insensitive).
  public mutating func delete(_ name: String) {
    let key = name.lowercased()
    if storage.removeValue(forKey: key) != nil {
      keyOrder.removeAll { $0 == key }
    }
  }

  // MARK: - Non-mutating combinators

  /// Returns a copy with `name` set to `value`.
  public func withSet(_ name: String, _ value: String) -> Headers {
    var copy = self
    copy.set(name, value)
    return copy
  }

  /// Returns a copy with `value` appended to `name`.
  public func withAppended(_ name: String, _ value: String) -> Headers {
    var copy = self
    copy.append(name, value)
    return copy
  }

  /// Returns a copy without any entries for `name`.
  public func without(_ name: String) -> Headers {
    var copy = self
    copy.delete(name)
    return copy
  }

  /// Returns a copy where every key present in `other` replaces all values for that
  /// key in `self`.
  public func overridden(with other: Headers) -> Headers {
    var copy = self
    for key in other.keyOrder {
      if let values = other.storage[key], !values.isEmpty {
        if copy.storage[key] == nil {
          copy.keyOrder.append(key)
        }
        copy.storage[key] = values
      }
    }
    return copy
  }

  /// Returns a copy with all entries from `other` appended to `self`.
  public func merged(with other: Headers) -> Headers {
    var copy = self
    for (name, value) in other {
      copy.append(name, value)
    }
    return copy
  }

  // MARK: - Queries

  /// Returns all values for `name` joined by `", "` (matching the Fetch `Headers.get`
  /// convention), or `nil` if `name` is not present.
  public func get(_ name: String) -> String? {
    guard let values = storage[name.lowercased()], !values.isEmpty else {
      return nil
    }
    return values.joined(separator: ", ")
  }

  /// Returns the first value for `name`, or `nil` if `name` is not present.
  public func getFirst(_ name: String) -> String? {
    storage[name.lowercased()]?.first
  }

  /// Returns all values for `name` (empty array if not present).
  public func getAll(_ name: String) -> [String] {
    storage[name.lowercased()] ?? []
  }

  /// Returns `true` if `name` has at least one value.
  public func has(_ name: String) -> Bool {
    !(storage[name.lowercased()]?.isEmpty ?? true)
  }

  /// Returns `true` if there are no header entries.
  public var isEmpty: Bool {
    storage.isEmpty
  }

  /// All `(name, value)` pairs in insertion order.
  public var entries: [(name: String, value: String)] {
    var result: [(name: String, value: String)] = []
    for key in keyOrder {
      if let values = storage[key] {
        for value in values {
          result.append((name: key, value: value))
        }
      }
    }
    return result
  }

  /// Returns a lowercase-keyed multi-value map of all headers.
  public func toMultiMap() -> [String: [String]] {
    storage
  }

  // MARK: - Sequence

  public func makeIterator() -> IndexingIterator<[(name: String, value: String)]> {
    entries.makeIterator()
  }

  // MARK: - Equatable / Hashable

  public static func == (lhs: Headers, rhs: Headers) -> Bool {
    lhs.storage == rhs.storage
  }

  public func hash(into hasher: inout Hasher) {
    for key in storage.keys.sorted() {
      hasher.combine(key)
      hasher.combine(storage[key])
    }
  }

  // MARK: - CustomStringConvertible

  public var description: String {
    let pairs = entries.map { "\($0.name): \($0.value)" }.joined(separator: ", ")
    return "Headers(\(pairs))"
  }
}
