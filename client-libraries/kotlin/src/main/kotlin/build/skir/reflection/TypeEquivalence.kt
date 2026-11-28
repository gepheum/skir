package build.skir.reflection

/**
 * A bidirectional converter between two equivalent runtime representations [T] and [U]
 * of a Skir type (for example, between a field's type [T] and its canonical visitor type [U]).
 *
 * Provides type-safe conversion methods to make the compiler happy without unsafe casts
 * in visitor implementations.
 */
abstract class TypeEquivalence<T, U> internal constructor() {
    /** Converts from type [U] to type [T]. */
    abstract fun toT(u: U): T

    /** Converts from type [T] to type [U]. */
    abstract fun fromT(t: T): U

    private object Identity : TypeEquivalence<Any?, Any?>() {
        override fun toT(u: Any?): Any? = u

        override fun fromT(t: Any?): Any? = t
    }

    internal class Custom<T, U>(
        private val toTFn: (U) -> T,
        private val fromTFn: (T) -> U,
    ) : TypeEquivalence<T, U>() {
        override fun toT(u: U): T = toTFn(u)

        override fun fromT(t: T): U = fromTFn(t)
    }

    companion object {
        @Suppress("UNCHECKED_CAST")
        internal fun <T, U> get(): TypeEquivalence<T, U> = Identity as TypeEquivalence<T, U>
    }
}
