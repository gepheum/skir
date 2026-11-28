package build.skir.scala

/** An immutable Scala sequence (`scala.collection.immutable.Seq[E]`) which
  * exposes fast `O(1)` key-based lookups via [[findByKey]] and [[mapView]].
  *
  * The indexing, which runs in `O(N)`, only happens the first time [[mapView]]
  * or [[findByKey]] is requested. If multiple elements have the same key, only
  * the last one is added to the map.
  *
  * @tparam E
  *   The type of elements in the sequence; contains the key
  * @tparam K
  *   The type of keys used for indexing
  */
trait KeyedSeq[E, K] extends scala.collection.immutable.Seq[E] {

  /** An immutable Scala map providing fast key-based access to elements in the
    * sequence.
    */
  def mapView: scala.collection.immutable.Map[K, E]

  /** Returns the last element associated with the specified key, wrapped in
    * `Some`, or `None` if the key is not present.
    */
  def findByKey(key: K): scala.Option[E]
}

object KeyedSeq {

  /** Creates an immutable [[KeyedSeq]] from the given Scala
    * [[scala.collection.Iterable]], using the provided function to extract
    * keys.
    */
  def toKeyedSeq[E, K](
      elements: scala.collection.Iterable[E],
      getKey: E => K
  ): KeyedSeq[E, K] = {
    if (elements.isEmpty) {
      empty[E, K]
    } else {
      new KeyedScalaSeqImpl[E, K](elements.toIndexedSeq, "", getKey)
    }
  }

  private val EmptyInstance: KeyedSeq[Any, Any] =
    new KeyedScalaSeqImpl[Any, Any](Vector.empty, "", identity)

  def empty[E, K]: KeyedSeq[E, K] = EmptyInstance.asInstanceOf[KeyedSeq[E, K]]
}

final class KeyedScalaSeqImpl[E, K](
    private val underlying: scala.collection.immutable.IndexedSeq[E],
    val getKeySpec: String,
    private val getKey: E => K
) extends scala.collection.immutable.AbstractSeq[E]
    with scala.collection.immutable.IndexedSeq[E]
    with KeyedSeq[E, K]
    with Serializable {

  override def apply(i: Int): E = underlying.apply(i)

  override def length: Int = underlying.length

  @volatile private var cachedMapView: scala.collection.immutable.Map[K, E] =
    null

  override def mapView: scala.collection.immutable.Map[K, E] = {
    var result = cachedMapView
    if (result eq null) {
      this.synchronized {
        result = cachedMapView
        if (result eq null) {
          val builder = scala.collection.immutable.Map.newBuilder[K, E]
          val iter = underlying.iterator
          while (iter.hasNext) {
            val item = iter.next()
            builder.addOne((getKey(item), item))
          }
          result = builder.result()
          cachedMapView = result
        }
      }
    }
    result
  }

  override def findByKey(key: K): scala.Option[E] = mapView.get(key)
}
