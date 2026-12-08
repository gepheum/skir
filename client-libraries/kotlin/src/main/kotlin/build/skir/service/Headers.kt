package build.skir.service

/**
 * Case-insensitive HTTP header multi-map used across SkirRPC clients and servers.
 */
class Headers() : Iterable<Pair<String, String>> {
    private val map: LinkedHashMap<String, MutableList<String>> = LinkedHashMap()

    constructor(initial: Map<String, String>) : this() {
        for ((k, v) in initial) {
            append(k, v)
        }
    }

    /**
     * Returns the comma-joined value(s) for [name] (case-insensitive), or `null` if absent.
     */
    fun get(name: String): String? {
        val values = map[normalizeKey(name)] ?: return null
        return if (values.isEmpty()) null else values.joinToString(", ")
    }

    /**
     * Returns all values associated with [name] (case-insensitive) in insertion order.
     */
    fun getAll(name: String): List<String> {
        return map[normalizeKey(name)]?.toList() ?: emptyList()
    }

    /** Returns `true` if at least one value is present for [name] (case-insensitive). */
    fun has(name: String): Boolean {
        return !map[normalizeKey(name)].isNullOrEmpty()
    }

    /** Operator alias for [has] (`"authorization" in headers`). */
    operator fun contains(name: String): Boolean = has(name)

    /** Replaces any existing values for [name] with [value], returning `this`. */
    fun set(
        name: String,
        value: String,
    ): Headers {
        val key = normalizeKey(name)
        if (key.isEmpty()) return this
        map[key] = mutableListOf(value)
        return this
    }

    /** Appends [value] to the list of values for [name], returning `this`. */
    fun append(
        name: String,
        value: String,
    ): Headers {
        val key = normalizeKey(name)
        if (key.isEmpty()) return this
        map.getOrPut(key) { mutableListOf() }.add(value)
        return this
    }

    /** Removes all values for [name], returning `this`. */
    fun delete(name: String): Headers {
        map.remove(normalizeKey(name))
        return this
    }

    /** Returns `true` if no headers are stored. */
    fun isEmpty(): Boolean = map.isEmpty()

    /** Returns all `(lowercaseName, value)` pairs in insertion order. */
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

    /** Converts this [Headers] collection into an immutable `Map<String, List<String>>`. */
    fun toMultiMap(): Map<String, List<String>> {
        val out = LinkedHashMap<String, List<String>>(map.size)
        for ((k, values) in map) {
            if (values.isNotEmpty()) {
                out[k] = values.toList()
            }
        }
        return out
    }

    /** Creates a mutable deep copy of this [Headers] instance. */
    fun copy(): Headers {
        val out = Headers()
        for ((k, values) in map) {
            out.map[k] = values.toMutableList()
        }
        return out
    }

    /**
     * Returns a new [Headers] containing all entries from `this` followed by all entries from [other]
     * (appending multi-values when keys collide).
     */
    fun mergedWith(other: Headers?): Headers {
        val out = copy()
        if (other != null) {
            for ((k, v) in other.entries()) {
                out.append(k, v)
            }
        }
        return out
    }

    /**
     * Returns a new [Headers] starting from `this`, where any key present in [overrides]
     * replaces the existing key's values from `this` (preserving multi-values within [overrides]).
     */
    fun overriddenWith(overrides: Headers?): Headers {
        val out = copy()
        if (overrides != null) {
            for ((k, values) in overrides.map) {
                out.map[k] = values.toMutableList()
            }
        }
        return out
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is Headers) return false
        return map == other.map
    }

    override fun hashCode(): Int = map.hashCode()

    override fun toString(): String = entries().joinToString(prefix = "Headers(", postfix = ")") { (k, v) -> "$k: $v" }

    companion object {
        /** Returns an empty mutable [Headers] instance. */
        @JvmStatic
        fun empty(): Headers = Headers()

        /** Creates a [Headers] instance from `(name, value)` pairs, preserving duplicate keys. */
        @JvmStatic
        fun of(vararg pairs: Pair<String, String>): Headers {
            val out = Headers()
            for ((k, v) in pairs) {
                out.append(k, v)
            }
            return out
        }

        /** Creates a [Headers] instance from a single-value `Map<String, String>`. */
        @JvmStatic
        fun fromMap(map: Map<String, String>): Headers = Headers(map)

        /** Creates a [Headers] instance from a multi-value `Map<String, List<String>>`. */
        @JvmStatic
        fun fromMultiMap(multiMap: Map<String, List<String>>): Headers {
            val out = Headers()
            for ((k, values) in multiMap) {
                for (v in values) {
                    out.append(k, v)
                }
            }
            return out
        }

        private fun normalizeKey(name: String): String = name.trim().lowercase()
    }
}
