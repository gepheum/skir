<?php

declare(strict_types=1);

namespace SkirClient;

/**
 * Mutable builder for {@see Headers}.
 *
 * All header names are normalized to lowercase internally, matching HTTP/2
 * and Web `Headers` semantics.
 *
 * @implements \IteratorAggregate<int, array{string, string}>
 */
final class HeadersBuilder implements \IteratorAggregate, \Countable
{
    /** @var array<string, list<string>> */
    private array $map = [];

    /**
     * @param Headers|self|array<int|string, mixed>|iterable<mixed, mixed>|null $init
     */
    public function __construct(Headers|self|iterable|null $init = null)
    {
        if ($init === null) {
            return;
        }
        if ($init instanceof self) {
            $this->map = $init->map;
            return;
        }
        if ($init instanceof Headers) {
            $this->map = $init->toMultiMap();
            return;
        }
        if (\is_array($init)) {
            if (\array_is_list($init)) {
                foreach ($init as $entry) {
                    if (\is_array($entry) && \count($entry) >= 2 && isset($entry[0], $entry[1])) {
                        $this->append((string) $entry[0], (string) $entry[1]);
                    }
                }
            } else {
                foreach ($init as $rawKey => $rawVal) {
                    if ($rawVal === null) {
                        continue;
                    }
                    $key = (string) $rawKey;
                    if (\is_array($rawVal)) {
                        foreach ($rawVal as $item) {
                            if ($item !== null) {
                                $this->append($key, (string) $item);
                            }
                        }
                    } else {
                        $this->set($key, (string) $rawVal);
                    }
                }
            }
            return;
        }
        foreach ($init as $rawKey => $rawVal) {
            if (\is_int($rawKey) && \is_array($rawVal) && \count($rawVal) >= 2 && isset($rawVal[0], $rawVal[1])) {
                $this->append((string) $rawVal[0], (string) $rawVal[1]);
            } elseif (\is_string($rawKey) && $rawVal !== null) {
                if (\is_array($rawVal)) {
                    foreach ($rawVal as $item) {
                        if ($item !== null) {
                            $this->append($rawKey, (string) $item);
                        }
                    }
                } else {
                    $this->set($rawKey, (string) $rawVal);
                }
            }
        }
    }

    /**
     * Replaces any existing values for `$name` with `[$value]`.
     *
     * @return $this
     */
    public function set(string $name, string $value): self
    {
        $k = self::normalizeKey($name);
        if ($k !== '') {
            $this->map[$k] = [$value];
        }
        return $this;
    }

    /**
     * Appends an additional value for `$name`.
     *
     * @return $this
     */
    public function append(string $name, string $value): self
    {
        $k = self::normalizeKey($name);
        if ($k !== '') {
            $this->map[$k][] = $value;
        }
        return $this;
    }

    /**
     * Alias for {@see append()}.
     *
     * @return $this
     */
    public function add(string $name, string $value): self
    {
        return $this->append($name, $value);
    }

    /**
     * Removes all values for `$name` if present.
     *
     * @return $this
     */
    public function delete(string $name): self
    {
        $k = self::normalizeKey($name);
        unset($this->map[$k]);
        return $this;
    }

    /**
     * Removes all header entries from this builder.
     *
     * @return $this
     */
    public function clear(): self
    {
        $this->map = [];
        return $this;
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
     * Builds an immutable {@see Headers} snapshot from the current builder contents.
     */
    public function build(): Headers
    {
        return new Headers($this);
    }

    private static function normalizeKey(string $name): string
    {
        return \strtolower(\trim($name));
    }
}
