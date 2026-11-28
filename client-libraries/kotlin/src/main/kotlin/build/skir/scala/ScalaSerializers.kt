package build.skir.scala

import build.skir.Serializer

object ScalaSerializers {
    /**
     * Creates a serializer for `scala.Option<T>`.
     */
    @JvmStatic
    fun <T> option(other: Serializer<T>): Serializer<scala.Option<T>> {
        @Suppress("UNCHECKED_CAST")
        return build.skir.internal.scalaOptionSerializer(other as Serializer<Any>) as Serializer<scala.Option<T>>
    }

    /**
     * Creates a serializer for `scala.collection.immutable.Seq<E>`.
     */
    @JvmStatic
    fun <E> seq(item: Serializer<E>): Serializer<scala.collection.immutable.Seq<E>> {
        return build.skir.internal.scalaSeqSerializer(item)
    }
}
