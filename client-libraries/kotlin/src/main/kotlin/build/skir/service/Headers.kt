package build.skir.service

import java.util.Collections

/**
 * Immutable case-insensitive HTTP header multi-map used across SkirRPC clients and servers.
 *
 * Construct instances via [Headers.EMPTY], [Headers.empty], [Headers.of], [Headers.fromMap],
 * [Headers.fromMultiMap], or [Headers.builder], and stage incremental mutations via [Builder]
 * (or [toBuilder], [withSet], [withAppended], [without], [mergedWith], and [overriddenWith]).
 */
data class Headers(
    private val rawMap: Map<String, List<String>> = emptyMap(),
) : Iterable<Pair<String, String>> {
    private val map: Map<String, List<String>> = normalizeMultiMap(rawMap)

    /**
     * Returns the comma-joined value(s) for [name] (case-insensitive), or `null` if absent.
     */
    operator fun get(name: String): String? {
        val values = map[normalizeKey(name)] ?: return null
        return if (values.isEmpty()) null else values.joinToString(", ")
    }

    /**
     * Returns the first value associated with [name] (case-insensitive), or `null` if absent.
     */
    fun getFirst(name: String): String? = map[normalizeKey(name)]?.firstOrNull()

    /**
     * Returns all values associated with [name] (case-insensitive) in insertion order.
     */
    fun getAll(name: String): List<String> = map[normalizeKey(name)] ?: emptyList()

    /** Returns `true` if at least one value is present for [name] (case-insensitive). */
    fun has(name: String): Boolean = !map[normalizeKey(name)].isNullOrEmpty()

    /** Operator alias for [has] (`"authorization" in headers`). */
    operator fun contains(name: String): Boolean = has(name)

    /** Returns `true` if no headers are stored. */
    fun isEmpty(): Boolean = map.isEmpty()

    /** Returns all distinct lowercase header names in insertion order. */
    fun names(): Set<String> = map.keys

    /** Returns all `(lowercaseName, value)` pairs in insertion order. */
    fun entries(): List<Pair<String, String>> {
        if (map.isEmpty()) return emptyList()
        val result = ArrayList<Pair<String, String>>()
        for ((k, values) in map) {
            for (v in values) {
                result.add(k to v)
            }
        }
        return result
    }

    override fun iterator(): Iterator<Pair<String, String>> = entries().iterator()

    /** Returns this [Headers] collection as an immutable `Map<String, List<String>>`. */
    fun toMultiMap(): Map<String, List<String>> = map

    /** Creates a mutable [Builder] pre-populated with all entries from this [Headers] instance. */
    fun toBuilder(): Builder = Builder(map)

    /** Returns a new [Headers] with any existing values for [name] replaced by [value]. */
    fun withSet(
        name: String,
        value: String,
    ): Headers = toBuilder().set(name, value).build()

    /** Returns a new [Headers] with [value] appended to the list of values for [name]. */
    fun withAppended(
        name: String,
        value: String,
    ): Headers = toBuilder().append(name, value).build()

    /** Returns a new [Headers] with all values for [name] removed. */
    fun without(name: String): Headers {
        if (!has(name)) return this
        return toBuilder().delete(name).build()
    }

    /**
     * Returns a new [Headers] containing all entries from `this` followed by all entries from [other]
     * (appending multi-values when keys collide).
     */
    fun mergedWith(other: Headers?): Headers {
        if (other == null || other.isEmpty()) return this
        if (isEmpty()) return other
        return toBuilder().addAll(other).build()
    }

    /**
     * Returns a new [Headers] starting from `this`, where any key present in [overrides]
     * replaces the existing key's values from `this` (preserving multi-values within [overrides]).
     */
    fun overriddenWith(overrides: Headers?): Headers {
        if (overrides == null || overrides.isEmpty()) return this
        if (isEmpty()) return overrides
        val builder = toBuilder()
        for ((k, values) in overrides.map) {
            builder.delete(k)
            for (v in values) {
                builder.append(k, v)
            }
        }
        return builder.build()
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is Headers) return false
        return map == other.map
    }

    override fun hashCode(): Int = map.hashCode()

    override fun toString(): String = entries().joinToString(prefix = "Headers(", postfix = ")") { (k, v) -> "$k: $v" }

    /**
     * Mutable builder for constructing an immutable [Headers] instance (also used for staging
     * outgoing response headers and trailers on `ServerCallContext`).
     */
    class Builder internal constructor(
        initial: Map<String, List<String>>,
    ) : Iterable<Pair<String, String>> {
        private val map: LinkedHashMap<String, MutableList<String>> = LinkedHashMap()

        constructor() : this(emptyMap())

        init {
            for ((k, values) in initial) {
                val key = normalizeKey(k)
                if (key.isNotEmpty() && values.isNotEmpty()) {
                    map.getOrPut(key) { mutableListOf() }.addAll(values)
                }
            }
        }

        /** Replaces any existing values for [name] with [value], returning `this` builder. */
        fun set(
            name: String,
            value: String,
        ): Builder {
            val key = normalizeKey(name)
            if (key.isNotEmpty()) {
                map[key] = mutableListOf(value)
            }
            return this
        }

        /** Appends [value] to the list of values for [name], returning `this` builder. */
        fun append(
            name: String,
            value: String,
        ): Builder {
            val key = normalizeKey(name)
            if (key.isNotEmpty()) {
                map.getOrPut(key) { mutableListOf() }.add(value)
            }
            return this
        }

        /** Alias for [append], returning `this` builder. */
        fun add(
            name: String,
            value: String,
        ): Builder = append(name, value)

        /** Appends all entries from [headers] onto `this` builder. */
        fun addAll(headers: Headers): Builder {
            for ((k, v) in headers.entries()) {
                append(k, v)
            }
            return this
        }

        /** Removes all values for [name], returning `this` builder. */
        fun delete(name: String): Builder {
            map.remove(normalizeKey(name))
            return this
        }

        /** Removes all staged entries from `this` builder. */
        fun clear(): Builder {
            map.clear()
            return this
        }

        /** Returns the comma-joined value(s) currently staged for [name], or `null` if absent. */
        operator fun get(name: String): String? {
            val values = map[normalizeKey(name)] ?: return null
            return if (values.isEmpty()) null else values.joinToString(", ")
        }

        /** Returns the first value currently staged for [name], or `null` if absent. */
        fun getFirst(name: String): String? = map[normalizeKey(name)]?.firstOrNull()

        /** Returns all values currently staged for [name] in insertion order. */
        fun getAll(name: String): List<String> = map[normalizeKey(name)]?.toList() ?: emptyList()

        /** Returns `true` if at least one value is staged for [name]. */
        fun has(name: String): Boolean = !map[normalizeKey(name)].isNullOrEmpty()

        /** Operator alias for [has]. */
        operator fun contains(name: String): Boolean = has(name)

        /** Returns `true` if no headers are currently staged. */
        fun isEmpty(): Boolean = map.isEmpty()

        /** Returns all staged `(lowercaseName, value)` pairs in insertion order. */
        fun entries(): List<Pair<String, String>> {
            val result = ArrayList<Pair<String, String>>()
            for ((k, values) in map) {
                for (v in values) {
                    result.add(k to v)
                }
            }
            return result
        }

        override fun iterator(): Iterator<Pair<String, String>> = entries().iterator()

        /** Builds an immutable [Headers] snapshot of the staged entries. */
        fun build(): Headers = if (map.isEmpty()) EMPTY else Headers(map)
    }

    companion object {
        /** Shared empty immutable [Headers] singleton. */
        @JvmField
        val EMPTY: Headers = Headers(emptyMap())

        /** Returns the empty immutable [Headers] instance. */
        @JvmStatic
        fun empty(): Headers = EMPTY

        /** Creates a new mutable [Builder] for constructing a [Headers] instance. */
        @JvmStatic
        fun builder(): Builder = Builder()

        /**
         * Builds an immutable [Headers] instance using a Kotlin DSL block:
         * ```kotlin
         * val headers = Headers.build {
         *     set("authorization", "Bearer $token")
         *     append("x-tag", "blue")
         * }
         * ```
         */
        inline fun build(block: Builder.() -> Unit): Headers = Builder().apply(block).build()

        /** Creates an immutable [Headers] instance containing a single `(name, value)` entry. */
        @JvmStatic
        fun of(
            name: String,
            value: String,
        ): Headers = Builder().append(name, value).build()

        /** Creates an immutable [Headers] instance from `(name, value)` pairs, preserving duplicate keys. */
        @JvmStatic
        fun of(vararg pairs: Pair<String, String>): Headers {
            if (pairs.isEmpty()) return EMPTY
            val builder = Builder()
            for ((k, v) in pairs) {
                builder.append(k, v)
            }
            return builder.build()
        }

        /** Creates an immutable [Headers] instance from a single-value `Map<String, String>`. */
        @JvmStatic
        fun fromMap(map: Map<String, String>): Headers {
            if (map.isEmpty()) return EMPTY
            val builder = Builder()
            for ((k, v) in map) {
                builder.set(k, v)
            }
            return builder.build()
        }

        /** Creates an immutable [Headers] instance from a multi-value `Map<String, List<String>>`. */
        @JvmStatic
        fun fromMultiMap(multiMap: Map<String, List<String>>): Headers {
            if (multiMap.isEmpty()) return EMPTY
            return Headers(multiMap)
        }

        private fun normalizeKey(name: String): String = name.trim().lowercase()

        private fun normalizeMultiMap(input: Map<String, List<String>>): Map<String, List<String>> {
            if (input.isEmpty()) return emptyMap()
            val acc = LinkedHashMap<String, MutableList<String>>(input.size)
            for ((rawKey, values) in input) {
                val key = normalizeKey(rawKey)
                if (key.isEmpty() || values.isEmpty()) continue
                acc.getOrPut(key) { ArrayList(values.size) }.addAll(values)
            }
            if (acc.isEmpty()) return emptyMap()
            val frozen = LinkedHashMap<String, List<String>>(acc.size)
            for ((k, list) in acc) {
                frozen[k] = Collections.unmodifiableList(ArrayList(list))
            }
            return Collections.unmodifiableMap(frozen)
        }
    }
}
