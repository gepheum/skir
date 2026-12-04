<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Immutable list with O(1) key-based lookup (lazily indexed on first lookup, last match wins).
 *
 * @template T
 * @template K
 * @implements \IteratorAggregate<int, T>
 * @implements \ArrayAccess<int, T>
 */
final class KeyedItems implements \IteratorAggregate, \Countable, \ArrayAccess
{
    /** @var list<T> */
    private readonly array $items;

    /** @var ?\Closure(T): K */
    private readonly ?\Closure $keyFn;

    /** @var ?T */
    private readonly mixed $defaultItem;

    /** @var ?array<string|int, T> */
    private ?array $index = null;

    /**
     * @param list<T> $items
     * @param ?\Closure(T): K $keyFn
     * @param ?T $defaultItem
     */
    public function __construct(array $items, ?\Closure $keyFn = null, mixed $defaultItem = null)
    {
        $this->items = $items;
        $this->keyFn = $keyFn;
        $this->defaultItem = $defaultItem;
    }

    /**
     * @template TItem
     * @template TKey
     * @param string $specKey
     * @param \Closure(TItem): TKey $keyFn
     * @param TItem $defaultItem
     * @return array{\Closure(TItem): TKey, TItem}
     */
    public static function keySpec(string $specKey, \Closure $keyFn, mixed $defaultItem): array
    {
        /** @var array<string, array{\Closure, mixed}> $cache */
        static $cache = [];
        if (!isset($cache[$specKey])) {
            $cache[$specKey] = [$keyFn, $defaultItem];
        }
        /** @var array{\Closure(TItem): TKey, TItem} $res */
        $res = $cache[$specKey];
        return $res;
    }

    /**
     * @return self<never, never>
     */
    public static function empty(): self
    {
        /** @var ?self<never, never> $empty */
        static $empty = null;
        return $empty ??= new self([]);
    }

    /**
     * @return list<T>
     */
    public function toArray(): array
    {
        return $this->items;
    }

    public function count(): int
    {
        return \count($this->items);
    }

    public function isEmpty(): bool
    {
        return $this->items === [];
    }

    /**
     * @return \Traversable<int, T>
     */
    public function getIterator(): \Traversable
    {
        return new \ArrayIterator($this->items);
    }

    /**
     * @param mixed $offset
     */
    public function offsetExists(mixed $offset): bool
    {
        return \is_int($offset) && \array_key_exists($offset, $this->items);
    }

    /**
     * @param mixed $offset
     * @return T
     */
    public function offsetGet(mixed $offset): mixed
    {
        if (!\is_int($offset) || !\array_key_exists($offset, $this->items)) {
            throw new \OutOfBoundsException("Index out of bounds: " . (string) $offset);
        }
        return $this->items[$offset];
    }

    public function offsetSet(mixed $offset, mixed $value): void
    {
        throw new \LogicException('KeyedItems is immutable');
    }

    public function offsetUnset(mixed $offset): void
    {
        throw new \LogicException('KeyedItems is immutable');
    }

    /**
     * Finds the last item matching $key, or null if not found.
     *
     * @param K $key
     * @return ?T
     */
    public function find(mixed $key): mixed
    {
        if ($this->items === [] || $this->keyFn === null) {
            return null;
        }
        if ($this->index === null) {
            $idx = [];
            $fn = $this->keyFn;
            foreach ($this->items as $item) {
                $k = self::normalizeKey($fn($item));
                $idx[$k] = $item;
            }
            $this->index = $idx;
        }
        $normKey = self::normalizeKey($key);
        return $this->index[$normKey] ?? null;
    }

    /**
     * Finds the last item matching $key, or returns the item type's default instance if not found.
     *
     * @param K $key
     * @return T
     */
    public function findOrDefault(mixed $key): mixed
    {
        $found = $this->find($key);
        if ($found !== null) {
            return $found;
        }
        if ($this->defaultItem === null) {
            throw new \LogicException('No default item configured on KeyedItems');
        }
        return $this->defaultItem;
    }

    private static function normalizeKey(mixed $key): string|int
    {
        if (\is_int($key) || \is_string($key)) {
            return $key;
        }
        if (\is_bool($key)) {
            return $key ? 1 : 0;
        }
        if ($key instanceof ByteString) {
            return $key->bytes;
        }
        if ($key instanceof Timestamp) {
            return $key->unixMillis;
        }
        if ($key instanceof \BackedEnum) {
            return $key->value;
        }
        if ($key instanceof \UnitEnum) {
            return $key->name;
        }
        if (\is_object($key) && \method_exists($key, '__toString')) {
            return (string) $key;
        }
        return \serialize($key);
    }
}
