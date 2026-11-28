package build.skir.internal

import build.skir.Serializer
import build.skir.reflection.ArrayDescriptor
import build.skir.reflection.OptionalDescriptor
import build.skir.reflection.TypeDescriptor
import build.skir.scala.KeyedSeq
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import okio.Buffer
import okio.BufferedSource

@Suppress("UNCHECKED_CAST")
fun <M, E> toFrozenSeq(
    elements: scala.collection.Iterable<M>,
    toFrozen: (M) -> E,
): scala.collection.immutable.Seq<E> {
    if (elements.isEmpty) {
        return emptyFrozenSeq()
    }
    if (elements is scala.collection.immutable.Seq<*>) {
        var allFrozen = true
        val iter = elements.iterator()
        while (iter.hasNext()) {
            val item = iter.next() as M
            if (toFrozen(item) !== item) {
                allFrozen = false
                break
            }
        }
        if (allFrozen) {
            return elements as scala.collection.immutable.Seq<E>
        }
    }
    val builder = scala.collection.immutable.Vector.newBuilder<E>()
    val iter = elements.iterator()
    while (iter.hasNext()) {
        builder.addOne(toFrozen(iter.next()))
    }
    return builder.result()
}

@Suppress("UNCHECKED_CAST")
fun <E> toFrozenSeq(elements: scala.collection.Iterable<E>): scala.collection.immutable.Seq<E> {
    return if (elements is scala.collection.immutable.Seq<*>) {
        elements as scala.collection.immutable.Seq<E>
    } else {
        toFrozenSeq(elements) { it }
    }
}

@Suppress("UNCHECKED_CAST")
fun <M, E, K> toKeyedSeq(
    elements: scala.collection.Iterable<M>,
    getKeySpec: String,
    getKey: (E) -> K,
    toFrozen: (M) -> E,
): KeyedSeq<E, K> {
    return if (elements is build.skir.scala.KeyedScalaSeqImpl<*, *> &&
        elements.getKeySpec().isNotEmpty() &&
        elements.getKeySpec() == getKeySpec
    ) {
        elements as KeyedSeq<E, K>
    } else if (elements.isEmpty) {
        emptyKeyedSeq()
    } else {
        val builder = scala.collection.immutable.Vector.newBuilder<E>()
        val iter = elements.iterator()
        while (iter.hasNext()) {
            builder.addOne(toFrozen(iter.next()))
        }
        val vec = builder.result()
        if (vec.isEmpty) emptyKeyedSeq() else build.skir.scala.KeyedScalaSeqImpl(vec, getKeySpec, getKey)
    }
}

fun <E, K> toKeyedSeq(
    elements: scala.collection.Iterable<E>,
    getKeySpec: String,
    getKey: (E) -> K,
): KeyedSeq<E, K> {
    return toKeyedSeq(elements, getKeySpec, getKey) { it }
}

@Suppress("UNCHECKED_CAST")
fun <E> emptyFrozenSeq(): scala.collection.immutable.Seq<E> = EMPTY_SCALA_SEQ as scala.collection.immutable.Seq<E>

fun <E, K> emptyKeyedSeq(): KeyedSeq<E, K> = build.skir.scala.`KeyedSeq$`.`MODULE$`.empty()

fun <T : Any> scalaOptionSerializer(other: Serializer<T>): Serializer<scala.Option<T>> {
    return Serializer(ScalaOptionSerializer(other.impl))
}

fun <E> scalaSeqSerializer(item: Serializer<E>): Serializer<scala.collection.immutable.Seq<E>> {
    return Serializer(ScalaSeqSerializer(item.impl))
}

fun <E, K> keyedSeqSerializer(
    item: Serializer<E>,
    keyExtractor: String,
    getKey: (E) -> K,
): Serializer<KeyedSeq<E, K>> {
    return Serializer(KeyedSeqSerializer(item.impl, keyExtractor, getKey))
}

private val EMPTY_SCALA_SEQ: scala.collection.immutable.Seq<Any> =
    scala.collection.immutable.Vector.newBuilder<Any>().result()

private class ScalaOptionSerializer<T : Any>(val other: SerializerImpl<T>) :
    SerializerImpl<scala.Option<T>>(), OptionalDescriptor.AdaptedReflective<T, scala.Option<T>> {
    override fun extract(wrapper: scala.Option<T>): T? {
        return if (wrapper.isDefined) wrapper.get() else null
    }

    override fun wrap(value: T?): scala.Option<T> {
        return if (value == null) scala.Option.empty() else scala.Some.apply(value)
    }

    override fun isDefault(value: scala.Option<T>): Boolean {
        return value.isEmpty
    }

    override fun encode(
        input: scala.Option<T>,
        buffer: Buffer,
    ) {
        if (input.isDefined) {
            this.other.encode(input.get(), buffer)
        } else {
            buffer.writeByte(255)
        }
    }

    override fun decode(
        buffer: BufferedSource,
        keepUnrecognizedValues: Boolean,
    ): scala.Option<T> {
        return if (buffer.peek().readByte().toInt() and 0xFF == 255) {
            buffer.skip(1)
            scala.Option.empty()
        } else {
            scala.Some.apply(this.other.decode(buffer, keepUnrecognizedValues = keepUnrecognizedValues))
        }
    }

    override fun appendString(
        input: scala.Option<T>,
        out: StringBuilder,
        eolIndent: String,
    ) {
        if (input.isDefined) {
            val newEolIndent = eolIndent + INDENT_UNIT
            out.append("Some(").append(newEolIndent)
            this.other.appendString(input.get(), out, newEolIndent)
            out.append(eolIndent).append(")")
        } else {
            out.append("None")
        }
    }

    override fun toJson(
        input: scala.Option<T>,
        readableFlavor: Boolean,
    ): JsonElement {
        return if (input.isDefined) {
            this.other.toJson(input.get(), readableFlavor = readableFlavor)
        } else {
            JsonNull
        }
    }

    override fun fromJson(
        json: JsonElement,
        keepUnrecognizedValues: Boolean,
    ): scala.Option<T> {
        return if (json is JsonNull) {
            scala.Option.empty()
        } else {
            scala.Some.apply(this.other.fromJson(json, keepUnrecognizedValues = keepUnrecognizedValues))
        }
    }

    override val otherType: TypeDescriptor.Reflective<T>
        get() = other.typeDescriptor

    override val typeSignature: JsonElement
        get() =
            JsonObject(
                mapOf(
                    "kind" to JsonPrimitive("optional"),
                    "value" to other.typeSignature,
                ),
            )

    override val typeDescriptor get() = this
}

private abstract class AbstractScalaSeqSerializer<E, L : scala.collection.immutable.Seq<E>>(
    val item: SerializerImpl<E>,
) : SerializerImpl<L>(), ArrayDescriptor.AdaptedReflective<E, L> {
    override fun toJavaList(collection: L): List<E> {
        if (collection.isEmpty) {
            return emptyList()
        }
        val list = ArrayList<E>(collection.size())
        val iter = collection.iterator()
        while (iter.hasNext()) {
            list.add(iter.next())
        }
        return toFrozenList(list)
    }

    final override fun isDefault(value: L): Boolean {
        return value.isEmpty
    }

    final override fun encode(
        input: L,
        buffer: Buffer,
    ) {
        val size = input.size()
        if (size <= 3) {
            buffer.writeByte(246 + size)
        } else {
            buffer.writeByte(250)
            encodeLengthPrefix(size, buffer)
        }
        var numItems = 0
        val iter = input.iterator()
        while (iter.hasNext()) {
            this.item.encode(iter.next(), buffer)
            numItems++
        }
        if (numItems != size) {
            throw IllegalArgumentException("Expected: $size items; got: $numItems")
        }
    }

    final override fun decode(
        buffer: BufferedSource,
        keepUnrecognizedValues: Boolean,
    ): L {
        val wire = buffer.readByte().toInt() and 0xFF
        if (wire == 0 || wire == 246) {
            return emptySeq
        }
        val size =
            when (wire) {
                250 -> {
                    decodeNumber(buffer).toInt()
                }
                in 247..249 -> {
                    wire - 246
                }
                else -> {
                    throw IllegalArgumentException("Expected: list; wire: $wire")
                }
            }
        val items = ArrayList<E>(size)
        for (i in 0 until size) {
            items.add(item.decode(buffer, keepUnrecognizedValues = keepUnrecognizedValues))
        }
        return fromJavaList(items)
    }

    final override fun toJson(
        input: L,
        readableFlavor: Boolean,
    ): JsonElement {
        val elements = ArrayList<JsonElement>(input.size())
        val iter = input.iterator()
        while (iter.hasNext()) {
            elements.add(item.toJson(iter.next(), readableFlavor = readableFlavor))
        }
        return JsonArray(elements)
    }

    final override fun fromJson(
        json: JsonElement,
        keepUnrecognizedValues: Boolean,
    ): L {
        return if (json is JsonPrimitive && 0 == json.intOrNull) {
            emptySeq
        } else {
            fromJavaList(json.jsonArray.map { item.fromJson(it, keepUnrecognizedValues = keepUnrecognizedValues) })
        }
    }

    final override fun appendString(
        input: L,
        out: StringBuilder,
        eolIndent: String,
    ) {
        if (input.isEmpty) {
            out.append("Seq()")
        } else {
            val newEolIndent = eolIndent + INDENT_UNIT
            out.append("Seq(")
            val iter = input.iterator()
            while (iter.hasNext()) {
                out.append(newEolIndent)
                this.item.appendString(iter.next(), out, newEolIndent)
                out.append(',')
            }
            out.append(eolIndent).append(')')
        }
    }

    abstract val emptySeq: L

    final override val itemType: TypeDescriptor.Reflective<E>
        get() = item.typeDescriptor

    final override val typeSignature: JsonElement
        get() =
            JsonObject(
                mapOf(
                    "kind" to JsonPrimitive("array"),
                    "item" to item.typeSignature,
                ),
            )

    final override val typeDescriptor get() = this
}

private class ScalaSeqSerializer<E>(
    item: SerializerImpl<E>,
) : AbstractScalaSeqSerializer<E, scala.collection.immutable.Seq<E>>(item) {
    override val emptySeq: scala.collection.immutable.Seq<E> = emptyFrozenSeq()

    override fun fromJavaList(list: List<E>): scala.collection.immutable.Seq<E> {
        if (list.isEmpty()) return emptyFrozenSeq()
        val builder = scala.collection.immutable.Vector.newBuilder<E>()
        for (item in list) {
            builder.addOne(item)
        }
        return builder.result()
    }

    override val keyProperty: String?
        get() = null
}

private class KeyedSeqSerializer<E, K>(
    item: SerializerImpl<E>,
    override val keyProperty: String,
    val getKey: (E) -> K,
) : AbstractScalaSeqSerializer<E, KeyedSeq<E, K>>(item) {
    override val emptySeq: KeyedSeq<E, K> = emptyKeyedSeq()

    override fun fromJavaList(list: List<E>): KeyedSeq<E, K> {
        if (list.isEmpty()) return emptyKeyedSeq()
        val builder = scala.collection.immutable.Vector.newBuilder<E>()
        for (item in list) {
            builder.addOne(item)
        }
        return build.skir.scala.KeyedScalaSeqImpl(builder.result(), keyProperty, getKey)
    }
}
