<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Immutable, case-insensitive, multi-value HTTP/RPC headers container.
 *
 * All header names are normalized to lowercase internally, matching HTTP/2
 * and Web `Headers` semantics. Use {@see Headers::builder()} / {@see HeadersBuilder}
 * for incremental construction, or `withSet()` / `withAppended()` / `without()` /
 * `overriddenWith()` / `mergedWith()` for functional updates.
 *
 * @implements \IteratorAggregate<int, array{string, string}>
 */
final readonly class Headers implements \IteratorAggregate, \Countable
{
    /** @var array<string, list<string>> */
    private array $map;

    /**
     * @param self|HeadersBuilder|array<int|string, mixed>|iterable<mixed, mixed>|null $init
     */
    public function __construct(self|HeadersBuilder|iterable|null $init = null)
    {
        if ($init === null) {
            $this->map = [];
            return;
        }
        if ($init instanceof self) {
            $this->map = $init->map;
            return;
        }
        if ($init instanceof HeadersBuilder) {
            $this->map = $init->toMultiMap();
            return;
        }
        $this->map = (new HeadersBuilder($init))->toMultiMap();
    }

    /**
     * Returns an empty immutable {@see Headers} container.
     */
    public static function empty(): self
    {
        return new self();
    }

    /**
     * Converts any accepted headers initializer into an immutable {@see Headers} instance.
     *
     * @param self|HeadersBuilder|array<int|string, mixed>|iterable<mixed, mixed>|null $init
     */
    public static function from(self|HeadersBuilder|iterable|null $init = null): self
    {
        if ($init instanceof self) {
            return $init;
        }
        return new self($init);
    }

    /**
     * Creates an immutable {@see Headers} container from an associative array or list of `[name, value]` pairs.
     *
     * @param array<int|string, mixed> $pairs
     */
    public static function of(array $pairs = []): self
    {
        return new self($pairs);
    }

    /**
     * Creates a new mutable {@see HeadersBuilder}, optionally seeded with `$init`.
     *
     * @param self|HeadersBuilder|array<int|string, mixed>|iterable<mixed, mixed>|null $init
     */
    public static function builder(self|HeadersBuilder|iterable|null $init = null): HeadersBuilder
    {
        return new HeadersBuilder($init);
    }

    /**
     * Returns the comma-joined (`", "`) string of all values for `$name`, or `null` if absent.
     */
    public function get(string $name): ?string
    {
        $k = self::normalizeKey($name);
        $vals = $this->map[$k] ?? null;
        if ($vals === null || $vals === []) {
            return null;
        }
        return \implode(', ', $vals);
    }

    /**
     * Returns the first value stored for `$name`, or `null` if absent.
     */
    public function getFirst(string $name): ?string
    {
        $k = self::normalizeKey($name);
        return $this->map[$k][0] ?? null;
    }

    /**
     * Returns all individual values stored for `$name` in insertion order.
     *
     * @return list<string>
     */
    public function getAll(string $name): array
    {
        $k = self::normalizeKey($name);
        return $this->map[$k] ?? [];
    }

    /**
     * Returns `true` if at least one value is stored for `$name`.
     */
    public function has(string $name): bool
    {
        $k = self::normalizeKey($name);
        return isset($this->map[$k]) && $this->map[$k] !== [];
    }

    /**
     * Returns `true` if no header entries are present.
     */
    public function isEmpty(): bool
    {
        return $this->map === [];
    }

    /**
     * Returns the total number of `[name, value]` entries across all headers.
     */
    public function count(): int
    {
        $total = 0;
        foreach ($this->map as $vals) {
            $total += \count($vals);
        }
        return $total;
    }

    /**
     * Returns all distinct lowercase header names.
     *
     * @return list<string>
     */
    public function keys(): array
    {
        return \array_keys($this->map);
    }

    /**
     * Returns all `[lowercaseName, value]` pairs preserving multi-value order.
     *
     * @return list<array{string, string}>
     */
    public function entries(): array
    {
        $out = [];
        foreach ($this->map as $k => $vals) {
            foreach ($vals as $v) {
                $out[] = [(string) $k, $v];
            }
        }
        return $out;
    }

    /**
     * Iterates over `[lowercaseName, value]` pairs.
     *
     * @return \Traversable<int, array{string, string}>
     */
    public function getIterator(): \Traversable
    {
        return new \ArrayIterator($this->entries());
    }

    /**
     * Returns a copy of the underlying `[lowercaseName => list<string>]` map.
     *
     * @return array<string, list<string>>
     */
    public function toMultiMap(): array
    {
        return $this->map;
    }

    /**
     * Returns a new mutable {@see HeadersBuilder} seeded with the entries in `$this`.
     */
    public function toBuilder(): HeadersBuilder
    {
        return new HeadersBuilder($this);
    }

    /**
     * Returns a new {@see Headers} where `$name` is replaced with `[$value]`.
     */
    public function withSet(string $name, string $value): self
    {
        $k = self::normalizeKey($name);
        if ($k === '') {
            return $this;
        }
        return $this->toBuilder()->set($k, $value)->build();
    }

    /**
     * Returns a new {@see Headers} with `$value` appended for `$name`.
     */
    public function withAppended(string $name, string $value): self
    {
        $k = self::normalizeKey($name);
        if ($k === '') {
            return $this;
        }
        return $this->toBuilder()->append($k, $value)->build();
    }

    /**
     * Returns a new {@see Headers} with all values for `$name` removed.
     */
    public function without(string $name): self
    {
        $k = self::normalizeKey($name);
        if (!isset($this->map[$k])) {
            return $this;
        }
        return $this->toBuilder()->delete($k)->build();
    }

    /**
     * Returns a new {@see Headers} where any header key present in `$overrides`
     * completely replaces matching keys from `$this` (preserving multi-values within `$overrides`).
     *
     * @param self|HeadersBuilder|array<int|string, mixed>|iterable<mixed, mixed>|null $overrides
     */
    public function overriddenWith(self|HeadersBuilder|iterable|null $overrides): self
    {
        if ($overrides === null) {
            return $this;
        }
        $parsed = self::from($overrides);
        if ($parsed->isEmpty()) {
            return $this;
        }
        $builder = $this->toBuilder();
        foreach ($parsed->map as $k => $vals) {
            $builder->delete($k);
            foreach ($vals as $v) {
                $builder->append($k, $v);
            }
        }
        return $builder->build();
    }

    /**
     * Returns a new {@see Headers} with all entries from `$other` appended to `$this`.
     *
     * @param self|HeadersBuilder|array<int|string, mixed>|iterable<mixed, mixed>|null $other
     */
    public function mergedWith(self|HeadersBuilder|iterable|null $other): self
    {
        if ($other === null) {
            return $this;
        }
        $parsed = self::from($other);
        if ($parsed->isEmpty()) {
            return $this;
        }
        $builder = $this->toBuilder();
        foreach ($parsed->entries() as [$k, $v]) {
            $builder->append($k, $v);
        }
        return $builder->build();
    }

    private static function normalizeKey(string $name): string
    {
        return \strtolower(\trim($name));
    }
}
