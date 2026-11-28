using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace SkirClient.Internal;

public sealed class Indexer<TValue, TKey> where TKey : notnull
{
    private readonly Func<TValue, TKey> _keySelector;
    private readonly ConditionalWeakTable<TValue[], ImmutableDictionary<TKey, int>> _cache = new();

    /// <summary>Creates an indexer using <paramref name="keySelector"/> as key projection.</summary>
    public Indexer(Func<TValue, TKey> keySelector)
    {
        _keySelector = keySelector ?? throw new ArgumentNullException(nameof(keySelector));
    }

    /// <summary>
    /// Returns a map from key to element index for the provided array.
    /// </summary>
    public ImmutableDictionary<TKey, int> Index(ImmutableArray<TValue> values)
    {
        if (values.IsDefaultOrEmpty)
        {
            return ImmutableDictionary<TKey, int>.Empty;
        }

        TValue[]? backingArray = ImmutableCollectionsMarshal.AsArray(values);
        if (backingArray is null)
        {
            return ImmutableDictionary<TKey, int>.Empty;
        }

        return _cache.GetValue(backingArray, _ => BuildIndex(values));
    }

    private ImmutableDictionary<TKey, int> BuildIndex(ImmutableArray<TValue> values)
    {
        var builder = ImmutableDictionary.CreateBuilder<TKey, int>();
        for (int i = 0; i < values.Length; i++)
        {
            builder[_keySelector(values[i])] = i;
        }

        return builder.ToImmutable();
    }
}
