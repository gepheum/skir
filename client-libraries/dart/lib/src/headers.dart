part of "../skir_client.dart";

/// An immutable, case-insensitive, multi-value HTTP/RPC headers container.
///
/// Header names are normalized to lowercase. Multiple values for the same
/// header name are preserved in insertion order.
///
/// Use static factories ([Headers.empty], [Headers.of], [Headers.fromMap],
/// [Headers.fromMultiMap], [Headers.builder]) to construct instances, and
/// non-mutating copy helpers ([withSet], [withAppended], [without],
/// [overriddenWith], [mergedWith]) or [toBuilder] to derive modified copies.
final class Headers {
  /// An empty [Headers] instance.
  static const Headers empty = Headers._(<String, List<String>>{});

  final Map<String, List<String>> _map;

  const Headers._(this._map);

  /// Creates [Headers] from a single-value [map].
  factory Headers.of(Map<String, String> map) => Headers.fromMap(map);

  /// Creates [Headers] from a single-value [map].
  factory Headers.fromMap(Map<String, String> map) {
    if (map.isEmpty) return empty;
    final builder = HeadersBuilder();
    for (final entry in map.entries) {
      builder.set(entry.key, entry.value);
    }
    return builder.build();
  }

  /// Creates [Headers] from a multi-value [map].
  factory Headers.fromMultiMap(Map<String, Iterable<String>> map) {
    if (map.isEmpty) return empty;
    final builder = HeadersBuilder();
    for (final entry in map.entries) {
      for (final value in entry.value) {
        builder.append(entry.key, value);
      }
    }
    return builder.build();
  }

  /// Creates [Headers] from an iterable of name/value [entries].
  factory Headers.fromEntries(Iterable<MapEntry<String, String>> entries) {
    final builder = HeadersBuilder();
    for (final entry in entries) {
      builder.append(entry.key, entry.value);
    }
    return builder.build();
  }

  /// Creates a new empty mutable [HeadersBuilder].
  static HeadersBuilder builder() => HeadersBuilder();

  /// Returns a mutable [HeadersBuilder] pre-populated with this instance's
  /// entries.
  HeadersBuilder toBuilder() {
    final b = HeadersBuilder();
    for (final entry in _map.entries) {
      b._map[entry.key] = List<String>.of(entry.value);
    }
    return b;
  }

  /// Returns all values for [name] joined by `', '`, or `null` if [name] is
  /// not present.
  String? get(String name) {
    final values = _map[name.toLowerCase()];
    if (values == null || values.isEmpty) return null;
    if (values.length == 1) return values.first;
    return values.join(', ');
  }

  /// Returns the first value for [name], or `null` if [name] is not present.
  String? getFirst(String name) {
    final values = _map[name.toLowerCase()];
    if (values == null || values.isEmpty) return null;
    return values.first;
  }

  /// Returns an unmodifiable list of all values for [name], or an empty list
  /// if [name] is not present.
  List<String> getAll(String name) {
    final values = _map[name.toLowerCase()];
    return values ?? const <String>[];
  }

  /// Returns `true` if [name] is present (case-insensitive).
  bool has(String name) => _map.containsKey(name.toLowerCase());

  /// Returns `true` if there are no headers.
  bool get isEmpty => _map.isEmpty;

  /// Returns `true` if there is at least one header.
  bool get isNotEmpty => _map.isNotEmpty;

  /// Returns the number of distinct header names.
  int get length => _map.length;

  /// Returns all distinct lowercase header names.
  Iterable<String> get keys => _map.keys;

  /// Returns all `(name, value)` pairs, flattening multi-value headers in
  /// insertion order.
  Iterable<MapEntry<String, String>> get entries sync* {
    for (final entry in _map.entries) {
      for (final value in entry.value) {
        yield MapEntry<String, String>(entry.key, value);
      }
    }
  }

  /// Returns a new map of lowercase header names to unmodifiable lists of
  /// values.
  Map<String, List<String>> toMultiMap() {
    return {
      for (final entry in _map.entries) entry.key: entry.value,
    };
  }

  /// Returns a new [Headers] with [name] set to a single [value] (replacing
  /// any existing values for [name]).
  Headers withSet(String name, String value) {
    return (toBuilder()..set(name, value)).build();
  }

  /// Returns a new [Headers] with [value] appended to [name].
  Headers withAppended(String name, String value) {
    return (toBuilder()..append(name, value)).build();
  }

  /// Returns a new [Headers] without any entries for [name].
  Headers without(String name) {
    final key = name.toLowerCase();
    if (!_map.containsKey(key)) return this;
    return (toBuilder()..delete(key)).build();
  }

  /// Returns a new [Headers] where any header present in [other] replaces the
  /// corresponding header in `this`.
  Headers overriddenWith(Headers other) {
    if (other.isEmpty) return this;
    if (isEmpty) return other;
    final b = toBuilder();
    for (final entry in other._map.entries) {
      b._map[entry.key] = List<String>.of(entry.value);
    }
    return b.build();
  }

  /// Returns a new [Headers] where all values in [other] are appended to
  /// `this`.
  Headers mergedWith(Headers other) {
    if (other.isEmpty) return this;
    if (isEmpty) return other;
    final b = toBuilder();
    for (final entry in other._map.entries) {
      b._map.putIfAbsent(entry.key, () => <String>[]).addAll(entry.value);
    }
    return b.build();
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! Headers) return false;
    if (_map.length != other._map.length) return false;
    for (final entry in _map.entries) {
      final otherValues = other._map[entry.key];
      if (otherValues == null || otherValues.length != entry.value.length) {
        return false;
      }
      for (var i = 0; i < entry.value.length; i++) {
        if (entry.value[i] != otherValues[i]) return false;
      }
    }
    return true;
  }

  @override
  int get hashCode {
    var hash = 0;
    for (final entry in _map.entries) {
      hash ^= Object.hash(entry.key, Object.hashAll(entry.value));
    }
    return hash;
  }

  @override
  String toString() => 'Headers($_map)';
}

/// A mutable builder for constructing immutable [Headers] instances.
///
/// Header names are normalized to lowercase.
final class HeadersBuilder {
  final Map<String, List<String>> _map = <String, List<String>>{};

  /// Sets [name] to a single [value], replacing any existing values for [name].
  HeadersBuilder set(String name, String value) {
    _map[name.toLowerCase()] = <String>[value];
    return this;
  }

  /// Appends [value] to the list of values for [name].
  HeadersBuilder append(String name, String value) {
    _map.putIfAbsent(name.toLowerCase(), () => <String>[]).add(value);
    return this;
  }

  /// Alias for [append]. Appends [value] to the list of values for [name].
  HeadersBuilder add(String name, String value) => append(name, value);

  /// Removes all values for [name].
  HeadersBuilder delete(String name) {
    _map.remove(name.toLowerCase());
    return this;
  }

  /// Removes all headers from this builder.
  HeadersBuilder clear() {
    _map.clear();
    return this;
  }

  /// Returns all values for [name] joined by `', '`, or `null` if absent.
  String? get(String name) {
    final values = _map[name.toLowerCase()];
    if (values == null || values.isEmpty) return null;
    if (values.length == 1) return values.first;
    return values.join(', ');
  }

  /// Returns the first value for [name], or `null` if absent.
  String? getFirst(String name) {
    final values = _map[name.toLowerCase()];
    if (values == null || values.isEmpty) return null;
    return values.first;
  }

  /// Returns an unmodifiable view of the current values for [name].
  List<String> getAll(String name) {
    final values = _map[name.toLowerCase()];
    if (values == null) return const <String>[];
    return List<String>.unmodifiable(values);
  }

  /// Returns `true` if [name] is present.
  bool has(String name) => _map.containsKey(name.toLowerCase());

  /// Returns `true` if no headers are currently stored.
  bool get isEmpty => _map.isEmpty;

  /// Returns `true` if at least one header is stored.
  bool get isNotEmpty => _map.isNotEmpty;

  /// Returns all `(name, value)` pairs currently stored.
  Iterable<MapEntry<String, String>> get entries sync* {
    for (final entry in _map.entries) {
      for (final value in entry.value) {
        yield MapEntry<String, String>(entry.key, value);
      }
    }
  }

  /// Builds an immutable [Headers] snapshot from the current builder state.
  Headers build() {
    if (_map.isEmpty) return Headers.empty;
    final frozen = <String, List<String>>{
      for (final entry in _map.entries)
        entry.key: List<String>.unmodifiable(entry.value),
    };
    return Headers._(Map<String, List<String>>.unmodifiable(frozen));
  }
}
