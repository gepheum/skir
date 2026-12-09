using System.Collections;

namespace SkirClient;

/// <summary>
/// Immutable, case-insensitive HTTP header multi-map used across SkirRPC clients and servers.
/// <para>
/// Construct instances via <see cref="Empty"/>, <see cref="Of(ValueTuple{string, string}[])"/>,
/// <see cref="FromDictionary(IEnumerable{KeyValuePair{string, string}})"/>,
/// <see cref="FromMultiMap(IEnumerable{KeyValuePair{string, IReadOnlyList{string}}})"/>,
/// or <see cref="CreateBuilder"/>, and stage incremental mutations via <see cref="Builder"/>
/// (or <see cref="ToBuilder"/>, <see cref="WithSet"/>, <see cref="WithAppended"/>,
/// <see cref="Without"/>, <see cref="MergedWith"/>, and <see cref="OverriddenWith"/>).
/// </para>
/// </summary>
public sealed class Headers : IEnumerable<KeyValuePair<string, string>>, IEquatable<Headers>
{
    private static readonly IReadOnlyList<string> EmptyValues = Array.Empty<string>();

    // Preserves insertion order of distinct lowercase header names.
    private readonly List<string> _orderedNames;
    private readonly Dictionary<string, IReadOnlyList<string>> _map;

    /// <summary>An empty immutable <see cref="Headers"/> instance.</summary>
    public static Headers Empty { get; } = new(new List<string>(), new Dictionary<string, IReadOnlyList<string>>(StringComparer.Ordinal));

    private Headers(List<string> orderedNames, Dictionary<string, IReadOnlyList<string>> map)
    {
        _orderedNames = orderedNames;
        _map = map;
    }

    /// <summary>
    /// Creates an immutable <see cref="Headers"/> instance from the provided <c>(name, value)</c> pairs.
    /// Repeated keys preserve all values in order.
    /// </summary>
    public static Headers Of(params (string Name, string Value)[] entries)
    {
        if (entries.Length == 0)
            return Empty;
        var builder = new Builder();
        foreach (var (name, value) in entries)
            builder.Append(name, value);
        return builder.Build();
    }

    /// <summary>
    /// Creates an immutable <see cref="Headers"/> instance from key/value pairs.
    /// </summary>
    public static Headers FromDictionary(IEnumerable<KeyValuePair<string, string>> entries)
    {
        ArgumentNullException.ThrowIfNull(entries);
        var builder = new Builder();
        foreach (var kv in entries)
            builder.Append(kv.Key, kv.Value);
        return builder.Build();
    }

    /// <summary>
    /// Creates an immutable <see cref="Headers"/> instance from a multi-value map.
    /// </summary>
    public static Headers FromMultiMap(IEnumerable<KeyValuePair<string, IReadOnlyList<string>>> multiMap)
    {
        ArgumentNullException.ThrowIfNull(multiMap);
        var builder = new Builder();
        foreach (var kv in multiMap)
        {
            foreach (var v in kv.Value)
                builder.Append(kv.Key, v);
        }
        return builder.Build();
    }

    /// <summary>
    /// Creates an immutable <see cref="Headers"/> instance from a multi-value enumerable map.
    /// </summary>
    public static Headers FromMultiMap(IEnumerable<KeyValuePair<string, IEnumerable<string>>> multiMap)
    {
        ArgumentNullException.ThrowIfNull(multiMap);
        var builder = new Builder();
        foreach (var kv in multiMap)
        {
            foreach (var v in kv.Value)
                builder.Append(kv.Key, v);
        }
        return builder.Build();
    }

    /// <summary>Creates a new empty mutable <see cref="Builder"/>.</summary>
    public static Builder CreateBuilder() => new();

    /// <summary>
    /// Returns the comma-joined value(s) for <paramref name="name"/> (case-insensitive),
    /// or <see langword="null"/> if absent.
    /// </summary>
    public string? this[string name] => Get(name);

    /// <summary>
    /// Returns the comma-joined value(s) for <paramref name="name"/> (case-insensitive),
    /// or <see langword="null"/> if absent.
    /// </summary>
    public string? Get(string name)
    {
        string key = NormalizeKey(name);
        if (!_map.TryGetValue(key, out var values) || values.Count == 0)
            return null;
        return values.Count == 1 ? values[0] : string.Join(", ", values);
    }

    /// <summary>
    /// Returns the first value associated with <paramref name="name"/> (case-insensitive),
    /// or <see langword="null"/> if absent.
    /// </summary>
    public string? GetFirst(string name)
    {
        string key = NormalizeKey(name);
        return _map.TryGetValue(key, out var values) && values.Count > 0 ? values[0] : null;
    }

    /// <summary>
    /// Returns all values associated with <paramref name="name"/> (case-insensitive) in insertion order.
    /// </summary>
    public IReadOnlyList<string> GetAll(string name)
    {
        string key = NormalizeKey(name);
        return _map.TryGetValue(key, out var values) ? values : EmptyValues;
    }

    /// <summary>Returns <see langword="true"/> if at least one value is present for <paramref name="name"/>.</summary>
    public bool Has(string name)
    {
        string key = NormalizeKey(name);
        return _map.TryGetValue(key, out var values) && values.Count > 0;
    }

    /// <summary>Returns <see langword="true"/> if no headers are stored.</summary>
    public bool IsEmpty => _orderedNames.Count == 0;

    /// <summary>Returns the number of distinct header names.</summary>
    public int Count => _orderedNames.Count;

    /// <summary>Returns all distinct lowercase header names in insertion order.</summary>
    public IReadOnlyList<string> Names => _orderedNames;

    /// <summary>Returns all <c>(lowercaseName, value)</c> pairs in insertion order.</summary>
    public IReadOnlyList<KeyValuePair<string, string>> Entries
    {
        get
        {
            if (_orderedNames.Count == 0)
                return Array.Empty<KeyValuePair<string, string>>();
            var result = new List<KeyValuePair<string, string>>();
            foreach (string name in _orderedNames)
            {
                foreach (string value in _map[name])
                    result.Add(new KeyValuePair<string, string>(name, value));
            }
            return result;
        }
    }

    /// <summary>Returns this collection as a read-only multi-value dictionary.</summary>
    public IReadOnlyDictionary<string, IReadOnlyList<string>> ToMultiMap() => _map;

    /// <summary>Creates a mutable <see cref="Builder"/> pre-populated with all entries from this instance.</summary>
    public Builder ToBuilder() => new(_orderedNames, _map);

    /// <summary>Returns a new <see cref="Headers"/> with any existing values for <paramref name="name"/> replaced by <paramref name="value"/>.</summary>
    public Headers WithSet(string name, string value) => ToBuilder().Set(name, value).Build();

    /// <summary>Returns a new <see cref="Headers"/> with <paramref name="value"/> appended to the values for <paramref name="name"/>.</summary>
    public Headers WithAppended(string name, string value) => ToBuilder().Append(name, value).Build();

    /// <summary>Returns a new <see cref="Headers"/> with all values for <paramref name="name"/> removed.</summary>
    public Headers Without(string name)
    {
        if (!Has(name))
            return this;
        return ToBuilder().Delete(name).Build();
    }

    /// <summary>
    /// Returns a new <see cref="Headers"/> containing all entries from this instance followed by
    /// all entries from <paramref name="other"/> (appending multi-values when keys collide).
    /// </summary>
    public Headers MergedWith(Headers? other)
    {
        if (other is null || other.IsEmpty)
            return this;
        if (IsEmpty)
            return other;
        return ToBuilder().AddAll(other).Build();
    }

    /// <summary>
    /// Returns a new <see cref="Headers"/> starting from this instance, where any key present in
    /// <paramref name="overrides"/> replaces the existing key's values (preserving multi-values within <paramref name="overrides"/>).
    /// </summary>
    public Headers OverriddenWith(Headers? overrides)
    {
        if (overrides is null || overrides.IsEmpty)
            return this;
        if (IsEmpty)
            return overrides;
        var builder = ToBuilder();
        foreach (string key in overrides._orderedNames)
        {
            builder.Delete(key);
            foreach (string value in overrides._map[key])
                builder.Append(key, value);
        }
        return builder.Build();
    }

    /// <inheritdoc />
    public IEnumerator<KeyValuePair<string, string>> GetEnumerator() => Entries.GetEnumerator();

    IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();

    /// <inheritdoc />
    public bool Equals(Headers? other)
    {
        if (ReferenceEquals(this, other))
            return true;
        if (other is null || _map.Count != other._map.Count)
            return false;
        foreach (var kv in _map)
        {
            if (!other._map.TryGetValue(kv.Key, out var otherVals) || kv.Value.Count != otherVals.Count)
                return false;
            for (int i = 0; i < kv.Value.Count; i++)
            {
                if (!string.Equals(kv.Value[i], otherVals[i], StringComparison.Ordinal))
                    return false;
            }
        }
        return true;
    }

    /// <inheritdoc />
    public override bool Equals(object? obj) => Equals(obj as Headers);

    /// <inheritdoc />
    public override int GetHashCode()
    {
        int hash = 0;
        foreach (var kv in _map)
        {
            int entryHash = kv.Key.GetHashCode(StringComparison.Ordinal);
            foreach (string val in kv.Value)
                entryHash = HashCode.Combine(entryHash, val.GetHashCode(StringComparison.Ordinal));
            hash ^= entryHash;
        }
        return hash;
    }

    /// <inheritdoc />
    public override string ToString()
    {
        var entries = Entries;
        if (entries.Count == 0)
            return "Headers()";
        return "Headers(" + string.Join(", ", entries.Select(e => $"{e.Key}: {e.Value}")) + ")";
    }

    internal static string NormalizeKey(string name) =>
        string.IsNullOrWhiteSpace(name) ? string.Empty : name.Trim().ToLowerInvariant();

    /// <summary>
    /// Mutable builder for constructing an immutable <see cref="Headers"/> instance (also used for
    /// staging outgoing response headers and trailers on <c>ServerCallContext</c>).
    /// </summary>
    public sealed class Builder : IEnumerable<KeyValuePair<string, string>>
    {
        private readonly List<string> _orderedNames = [];
        private readonly Dictionary<string, List<string>> _map = new(StringComparer.Ordinal);

        /// <summary>Creates an empty builder.</summary>
        public Builder() { }

        internal Builder(List<string> orderedNames, Dictionary<string, IReadOnlyList<string>> map)
        {
            foreach (string name in orderedNames)
            {
                if (map.TryGetValue(name, out var vals) && vals.Count > 0)
                {
                    _orderedNames.Add(name);
                    _map[name] = [.. vals];
                }
            }
        }

        /// <summary>Replaces any existing values for <paramref name="name"/> with <paramref name="value"/>.</summary>
        public Builder Set(string name, string value)
        {
            string key = NormalizeKey(name);
            if (key.Length == 0)
                return this;
            if (!_map.ContainsKey(key))
                _orderedNames.Add(key);
            _map[key] = [value];
            return this;
        }

        /// <summary>Appends <paramref name="value"/> to the list of values for <paramref name="name"/>.</summary>
        public Builder Append(string name, string value)
        {
            string key = NormalizeKey(name);
            if (key.Length == 0)
                return this;
            if (!_map.TryGetValue(key, out var list))
            {
                list = [];
                _orderedNames.Add(key);
                _map[key] = list;
            }
            list.Add(value);
            return this;
        }

        /// <summary>Alias for <see cref="Append"/> (enables C# collection initializer syntax).</summary>
        public Builder Add(string name, string value) => Append(name, value);

        /// <summary>Appends all entries from <paramref name="other"/> into this builder.</summary>
        public Builder AddAll(Headers? other)
        {
            if (other is null || other.IsEmpty)
                return this;
            foreach (string name in other._orderedNames)
            {
                foreach (string val in other._map[name])
                    Append(name, val);
            }
            return this;
        }

        /// <summary>Removes all values associated with <paramref name="name"/>.</summary>
        public Builder Delete(string name)
        {
            string key = NormalizeKey(name);
            if (_map.Remove(key))
                _orderedNames.Remove(key);
            return this;
        }

        /// <summary>Removes all headers from this builder.</summary>
        public Builder Clear()
        {
            _orderedNames.Clear();
            _map.Clear();
            return this;
        }

        /// <summary>Returns the comma-joined value(s) for <paramref name="name"/>, or <see langword="null"/> if absent.</summary>
        public string? Get(string name)
        {
            string key = NormalizeKey(name);
            if (!_map.TryGetValue(key, out var values) || values.Count == 0)
                return null;
            return values.Count == 1 ? values[0] : string.Join(", ", values);
        }

        /// <summary>Returns the first value for <paramref name="name"/>, or <see langword="null"/> if absent.</summary>
        public string? GetFirst(string name)
        {
            string key = NormalizeKey(name);
            return _map.TryGetValue(key, out var values) && values.Count > 0 ? values[0] : null;
        }

        /// <summary>Returns all values for <paramref name="name"/> in insertion order.</summary>
        public IReadOnlyList<string> GetAll(string name)
        {
            string key = NormalizeKey(name);
            return _map.TryGetValue(key, out var values) ? values.ToArray() : EmptyValues;
        }

        /// <summary>Returns <see langword="true"/> if at least one value is present for <paramref name="name"/>.</summary>
        public bool Has(string name)
        {
            string key = NormalizeKey(name);
            return _map.TryGetValue(key, out var values) && values.Count > 0;
        }

        /// <summary>Returns <see langword="true"/> if no headers are currently staged.</summary>
        public bool IsEmpty => _orderedNames.Count == 0;

        /// <summary>Creates an immutable <see cref="Headers"/> snapshot from this builder.</summary>
        public Headers Build()
        {
            if (_orderedNames.Count == 0)
                return Empty;
            var namesCopy = new List<string>(_orderedNames);
            var mapCopy = new Dictionary<string, IReadOnlyList<string>>(_map.Count, StringComparer.Ordinal);
            foreach (string name in namesCopy)
                mapCopy[name] = _map[name].ToArray();
            return new Headers(namesCopy, mapCopy);
        }

        /// <inheritdoc />
        public IEnumerator<KeyValuePair<string, string>> GetEnumerator()
        {
            foreach (string name in _orderedNames)
            {
                foreach (string val in _map[name])
                    yield return new KeyValuePair<string, string>(name, val);
            }
        }

        IEnumerator IEnumerable.GetEnumerator() => GetEnumerator();
    }
}
