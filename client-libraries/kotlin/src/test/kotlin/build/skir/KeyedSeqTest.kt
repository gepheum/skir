package build.skir

import build.skir.internal.emptyFrozenSeq
import build.skir.internal.toKeyedSeq
import build.skir.scala.KeyedSeq
import com.google.common.truth.Truth.assertThat
import org.junit.jupiter.api.Test

class KeyedSeqTest {
    private fun <T> scalaSeqOf(vararg items: T): scala.collection.immutable.Seq<T> {
        val builder = scala.collection.immutable.Vector.newBuilder<T>()
        for (item in items) {
            builder.addOne(item)
        }
        return builder.result()
    }

    private fun <K, V> scalaMapOf(vararg pairs: Pair<K, V>): scala.collection.immutable.Map<K, V> {
        val builder = scala.collection.immutable.Map.newBuilder<K, V>()
        for (pair in pairs) {
            builder.addOne(scala.Tuple2(pair.first, pair.second))
        }
        return builder.result()
    }

    @Test
    fun `test keyed seq - works`() {
        val keyedSeq = KeyedSeq.toKeyedSeq(scalaSeqOf("a", "bb", "ccc")) { it.length }
        assertThat(keyedSeq.size()).isEqualTo(3)
        assertThat(keyedSeq.apply(0)).isEqualTo("a")
        assertThat(keyedSeq.apply(1)).isEqualTo("bb")
        assertThat(keyedSeq.apply(2)).isEqualTo("ccc")
        assertThat(keyedSeq).isEqualTo(scalaSeqOf("a", "bb", "ccc"))
        assertThat(keyedSeq.mapView()).isEqualTo(
            scalaMapOf(
                1 to "a",
                2 to "bb",
                3 to "ccc",
            ),
        )
        assertThat(keyedSeq.findByKey(2)).isEqualTo(scala.Some.apply("bb"))
        assertThat(keyedSeq.findByKey(4)).isEqualTo(scala.Option.empty<String>())
    }

    @Test
    fun `test keyed seq - duplicate keys`() {
        val keyedSeq = KeyedSeq.toKeyedSeq(scalaSeqOf("a", "bb", "cc")) { it.length }
        assertThat(keyedSeq.mapView()).isEqualTo(
            scalaMapOf(
                1 to "a",
                2 to "cc",
            ),
        )
        assertThat(keyedSeq.findByKey(2)).isEqualTo(scala.Some.apply("cc"))
    }

    @Test
    fun `test keyed seq - empty`() {
        val keyedSeq = KeyedSeq.toKeyedSeq(emptyFrozenSeq<String>()) { it.length }
        assertThat(keyedSeq).isSameInstanceAs(KeyedSeq.toKeyedSeq(emptyFrozenSeq<String>()) { it.length })
        assertThat(keyedSeq.isEmpty).isTrue()
        assertThat(keyedSeq.mapView()).isEqualTo(scalaMapOf<Int, String>())
        assertThat(keyedSeq.findByKey(2)).isEqualTo(scala.Option.empty<String>())
    }

    @Test
    fun `test keyed seq - copy or not`() {
        val keyedSeq = toKeyedSeq(scalaSeqOf("a", "bb", "cc"), "foo") { it.length }
        assertThat(
            KeyedSeq.toKeyedSeq(keyedSeq) { it.length },
        ).isNotSameInstanceAs(keyedSeq)
        assertThat(
            toKeyedSeq(keyedSeq, "bar") { it.length },
        ).isNotSameInstanceAs(keyedSeq)
        assertThat(
            toKeyedSeq(keyedSeq, "foo") { it.length },
        ).isSameInstanceAs(keyedSeq)
    }
}
