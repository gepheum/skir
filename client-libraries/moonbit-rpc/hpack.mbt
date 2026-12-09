///|
/// RFC 7541 HPACK encoder and decoder for HTTP/2 header compression.

///|
/// Static table entries (1-indexed: index 0 is unused placeholder).
let hpack_static_table : Array[(String, String)] = [
  ("", ""),
  (":authority", ""),
  (":method", "GET"),
  (":method", "POST"),
  (":path", "/"),
  (":path", "/index.html"),
  (":scheme", "http"),
  (":scheme", "https"),
  (":status", "200"),
  (":status", "204"),
  (":status", "206"),
  (":status", "304"),
  (":status", "400"),
  (":status", "404"),
  (":status", "500"),
  ("accept-charset", ""),
  ("accept-encoding", "gzip, deflate"),
  ("accept-language", ""),
  ("accept-ranges", ""),
  ("accept", ""),
  ("access-control-allow-origin", ""),
  ("age", ""),
  ("allow", ""),
  ("authorization", ""),
  ("cache-control", ""),
  ("content-disposition", ""),
  ("content-encoding", ""),
  ("content-language", ""),
  ("content-length", ""),
  ("content-location", ""),
  ("content-range", ""),
  ("content-type", ""),
  ("cookie", ""),
  ("date", ""),
  ("etag", ""),
  ("expect", ""),
  ("expires", ""),
  ("from", ""),
  ("host", ""),
  ("if-match", ""),
  ("if-modified-since", ""),
  ("if-none-match", ""),
  ("if-range", ""),
  ("if-unmodified-since", ""),
  ("last-modified", ""),
  ("link", ""),
  ("location", ""),
  ("max-forwards", ""),
  ("proxy-authenticate", ""),
  ("proxy-authorization", ""),
  ("range", ""),
  ("referer", ""),
  ("refresh", ""),
  ("retry-after", ""),
  ("server", ""),
  ("set-cookie", ""),
  ("strict-transport-security", ""),
  ("transfer-encoding", ""),
  ("user-agent", ""),
  ("vary", ""),
  ("via", ""),
  ("www-authenticate", ""),
]

///|
/// RFC 7541 Appendix B Huffman codes: `(code, bit_length)` for bytes 0..255.
let hpack_huffman_codes : Array[(UInt32, Int32)] = [
  (0x1ff8U, 13),
  (0x7fffd8U, 23),
  (0xfffffe2U, 28),
  (0xfffffe3U, 28),
  (0xfffffe4U, 28),
  (0xfffffe5U, 28),
  (0xfffffe6U, 28),
  (0xfffffe7U, 28),
  (0xfffffe8U, 28),
  (0xffffeaU, 24),
  (0x3ffffffcU, 30),
  (0xfffffe9U, 28),
  (0xfffffeaU, 28),
  (0x3ffffffdU, 30),
  (0xfffffebU, 28),
  (0xfffffecU, 28),
  (0xfffffedU, 28),
  (0xfffffeeU, 28),
  (0xfffffefU, 28),
  (0xffffff0U, 28),
  (0xffffff1U, 28),
  (0xffffff2U, 28),
  (0x3ffffffeU, 30),
  (0xffffff3U, 28),
  (0xffffff4U, 28),
  (0xffffff5U, 28),
  (0xffffff6U, 28),
  (0xffffff7U, 28),
  (0xffffff8U, 28),
  (0xffffff9U, 28),
  (0xffffffaU, 28),
  (0xffffffbU, 28),
  (0x14U, 6),
  (0x3f8U, 10),
  (0x3f9U, 10),
  (0xffaU, 12),
  (0x1ff9U, 13),
  (0x15U, 6),
  (0xf8U, 8),
  (0x7faU, 11),
  (0x3faU, 10),
  (0x3fbU, 10),
  (0xf9U, 8),
  (0x7fbU, 11),
  (0xfaU, 8),
  (0x16U, 6),
  (0x17U, 6),
  (0x18U, 6),
  (0x0U, 5),
  (0x1U, 5),
  (0x2U, 5),
  (0x19U, 6),
  (0x1aU, 6),
  (0x1bU, 6),
  (0x1cU, 6),
  (0x1dU, 6),
  (0x1eU, 6),
  (0x1fU, 6),
  (0x5cU, 7),
  (0xfbU, 8),
  (0x7ffcU, 15),
  (0x20U, 6),
  (0xffbU, 12),
  (0x3fcU, 10),
  (0x1ffaU, 13),
  (0x21U, 6),
  (0x5dU, 7),
  (0x5eU, 7),
  (0x5fU, 7),
  (0x60U, 7),
  (0x61U, 7),
  (0x62U, 7),
  (0x63U, 7),
  (0x64U, 7),
  (0x65U, 7),
  (0x66U, 7),
  (0x67U, 7),
  (0x68U, 7),
  (0x69U, 7),
  (0x6aU, 7),
  (0x6bU, 7),
  (0x6cU, 7),
  (0x6dU, 7),
  (0x6eU, 7),
  (0x6fU, 7),
  (0x70U, 7),
  (0x71U, 7),
  (0x72U, 7),
  (0xfcU, 8),
  (0x73U, 7),
  (0xfdU, 8),
  (0x1ffbU, 13),
  (0x7fff0U, 19),
  (0x1ffcU, 13),
  (0x3ffcU, 14),
  (0x22U, 6),
  (0x7ffdU, 15),
  (0x3U, 5),
  (0x23U, 6),
  (0x4U, 5),
  (0x24U, 6),
  (0x5U, 5),
  (0x25U, 6),
  (0x26U, 6),
  (0x27U, 6),
  (0x6U, 5),
  (0x74U, 7),
  (0x75U, 7),
  (0x28U, 6),
  (0x29U, 6),
  (0x2aU, 6),
  (0x7U, 5),
  (0x2bU, 6),
  (0x76U, 7),
  (0x2cU, 6),
  (0x8U, 5),
  (0x9U, 5),
  (0x2dU, 6),
  (0x77U, 7),
  (0x78U, 7),
  (0x79U, 7),
  (0x7aU, 7),
  (0x7bU, 7),
  (0x7ffeU, 15),
  (0x7fcU, 11),
  (0x3ffdU, 14),
  (0x1ffdU, 13),
  (0xffffffcU, 28),
  (0xfffe6U, 20),
  (0x3fffd2U, 22),
  (0xfffe7U, 20),
  (0xfffe8U, 20),
  (0x3fffd3U, 22),
  (0x3fffd4U, 22),
  (0x3fffd5U, 22),
  (0x7fffd9U, 23),
  (0x3fffd6U, 22),
  (0x7fffdaU, 23),
  (0x7fffdbU, 23),
  (0x7fffdcU, 23),
  (0x7fffddU, 23),
  (0x7fffdeU, 23),
  (0xffffebU, 24),
  (0x7fffdfU, 23),
  (0xffffecU, 24),
  (0xffffedU, 24),
  (0x3fffd7U, 22),
  (0x7fffe0U, 23),
  (0xffffeeU, 24),
  (0x7fffe1U, 23),
  (0x7fffe2U, 23),
  (0x7fffe3U, 23),
  (0x7fffe4U, 23),
  (0x1fffdcU, 21),
  (0x3fffd8U, 22),
  (0x7fffe5U, 23),
  (0x3fffd9U, 22),
  (0x7fffe6U, 23),
  (0x7fffe7U, 23),
  (0xffffefU, 24),
  (0x3fffdaU, 22),
  (0x1fffddU, 21),
  (0xfffe9U, 20),
  (0x3fffdbU, 22),
  (0x3fffdcU, 22),
  (0x7fffe8U, 23),
  (0x7fffe9U, 23),
  (0x1fffdeU, 21),
  (0x7fffeaU, 23),
  (0x3fffddU, 22),
  (0x3fffdeU, 22),
  (0xfffff0U, 24),
  (0x1fffdfU, 21),
  (0x3fffdfU, 22),
  (0x7fffebU, 23),
  (0x7fffecU, 23),
  (0x1fffe0U, 21),
  (0x1fffe1U, 21),
  (0x3fffe0U, 22),
  (0x1fffe2U, 21),
  (0x7fffedU, 23),
  (0x3fffe1U, 22),
  (0x7fffeeU, 23),
  (0x7fffefU, 23),
  (0xfffeaU, 20),
  (0x3fffe2U, 22),
  (0x3fffe3U, 22),
  (0x3fffe4U, 22),
  (0x7ffff0U, 23),
  (0x3fffe5U, 22),
  (0x3fffe6U, 22),
  (0x7ffff1U, 23),
  (0x3ffffe0U, 26),
  (0x3ffffe1U, 26),
  (0xfffebU, 20),
  (0x7fff1U, 19),
  (0x3fffe7U, 22),
  (0x7ffff2U, 23),
  (0x3fffe8U, 22),
  (0x1ffffecU, 25),
  (0x3ffffe2U, 26),
  (0x3ffffe3U, 26),
  (0x3ffffe4U, 26),
  (0x7ffffdeU, 27),
  (0x7ffffdfU, 27),
  (0x3ffffe5U, 26),
  (0xfffff1U, 24),
  (0x1ffffedU, 25),
  (0x7fff2U, 19),
  (0x1fffe3U, 21),
  (0x3ffffe6U, 26),
  (0x7ffffe0U, 27),
  (0x7ffffe1U, 27),
  (0x3ffffe7U, 26),
  (0x7ffffe2U, 27),
  (0xfffff2U, 24),
  (0x1fffe4U, 21),
  (0x1fffe5U, 21),
  (0x3ffffe8U, 26),
  (0x3ffffe9U, 26),
  (0xffffffdU, 28),
  (0x7ffffe3U, 27),
  (0x7ffffe4U, 27),
  (0x7ffffe5U, 27),
  (0xfffecU, 20),
  (0xfffff3U, 24),
  (0xfffedU, 20),
  (0x1fffe6U, 21),
  (0x3fffe9U, 22),
  (0x1fffe7U, 21),
  (0x1fffe8U, 21),
  (0x7ffff3U, 23),
  (0x3fffeaU, 22),
  (0x3fffebU, 22),
  (0x1ffffeeU, 25),
  (0x1ffffefU, 25),
  (0xfffff4U, 24),
  (0xfffff5U, 24),
  (0x3ffffeaU, 26),
  (0x7ffff4U, 23),
  (0x3ffffebU, 26),
  (0x7ffffe6U, 27),
  (0x3ffffecU, 26),
  (0x3ffffedU, 26),
  (0x7ffffe7U, 27),
  (0x7ffffe8U, 27),
  (0x7ffffe9U, 27),
  (0x7ffffeaU, 27),
  (0x7ffffebU, 27),
  (0xffffffeU, 28),
  (0x7ffffecU, 27),
  (0x7ffffedU, 27),
  (0x7ffffeeU, 27),
  (0x7ffffefU, 27),
  (0x7fffff0U, 27),
  (0x3ffffeeU, 26),
]

///|
priv struct HuffmanNode {
  mut left : Int32 // child index for bit 0, -1 if none
  mut right : Int32 // child index for bit 1, -1 if none
  mut symbol : Int32 // 0..255 if leaf, -1 otherwise
}

///|
let huffman_trie : Array[HuffmanNode] = build_huffman_trie()

///|
fn build_huffman_trie() -> Array[HuffmanNode] {
  let nodes : Array[HuffmanNode] = [{ left: -1, right: -1, symbol: -1, }]
  for sym in 0..<256 {
    let (code, bits) = hpack_huffman_codes[sym]
    let mut cur = 0
    for b in 0..<bits {
      let shift = bits - 1 - b
      let bit = ((code >> shift) & 1U).reinterpret_as_int()
      if bit == 0 {
        if nodes[cur].left == -1 {
          let next_idx = nodes.length()
          nodes.push({ left: -1, right: -1, symbol: -1, })
          nodes[cur].left = next_idx
        }
        cur = nodes[cur].left
      } else {
        if nodes[cur].right == -1 {
          let next_idx = nodes.length()
          nodes.push({ left: -1, right: -1, symbol: -1, })
          nodes[cur].right = next_idx
        }
        cur = nodes[cur].right
      }
    }
    nodes[cur].symbol = sym
  }
  nodes
}

///|
fn hpack_huffman_decode(
  data : Bytes,
  start : Int32,
  len : Int32,
) -> Bytes raise {
  let out : Array[Byte] = []
  let mut cur = 0
  let mut pending_bits = 0
  let mut all_ones = true
  for i in 0..<len {
    let byte_val = data[start + i].to_int()
    for b in 0..<8 {
      let bit = (byte_val >> (7 - b)) & 1
      if bit == 0 {
        all_ones = false
      }
      pending_bits = pending_bits + 1
      let next = if bit == 0 {
        huffman_trie[cur].left
      } else {
        huffman_trie[cur].right
      }
      if next == -1 {
        fail("invalid HPACK Huffman code")
      }
      cur = next
      if huffman_trie[cur].symbol != -1 {
        out.push(huffman_trie[cur].symbol.to_byte())
        cur = 0
        pending_bits = 0
        all_ones = true
      }
    }
  }
  if pending_bits > 7 || (pending_bits > 0 && !all_ones) {
    fail("invalid HPACK Huffman padding")
  }
  Bytes::from_array(out)
}

///|
/// HPACK dynamic table + decoder state (one per HTTP/2 connection direction).
pub struct HpackDecoder {
  priv mut max_table_size : Int32
  priv mut current_size : Int32
  priv entries : Array[(String, String)]
}

///|
pub fn HpackDecoder::new(max_table_size~ : Int32 = 4096) -> HpackDecoder {
  { max_table_size, current_size: 0, entries: [], }
}

///|
pub fn HpackDecoder::set_max_table_size(
  self : HpackDecoder,
  size : Int32,
) -> Unit {
  self.max_table_size = size
  self.evict()
}

///|
fn HpackDecoder::evict(self : HpackDecoder) -> Unit {
  while self.current_size > self.max_table_size && !self.entries.is_empty() {
    match self.entries.pop() {
      Some((k, v)) =>
        self.current_size = self.current_size - (k.length() + v.length() + 32)
      None => break
    }
  }
}

///|
fn HpackDecoder::insert_dynamic(
  self : HpackDecoder,
  name : String,
  value : String,
) -> Unit {
  let entry_size = name.length() + value.length() + 32
  if entry_size > self.max_table_size {
    self.entries.clear()
    self.current_size = 0
    return
  }
  self.entries.insert(0, (name, value))
  self.current_size = self.current_size + entry_size
  self.evict()
}

///|
fn HpackDecoder::lookup(
  self : HpackDecoder,
  index : Int32,
) -> (String, String) raise {
  if index <= 0 {
    fail("HPACK index 0 is invalid")
  }
  if index < hpack_static_table.length() {
    return hpack_static_table[index]
  }
  let dyn_idx = index - hpack_static_table.length()
  if dyn_idx >= self.entries.length() {
    fail("HPACK dynamic index out of bounds: " + index.to_string())
  }
  self.entries[dyn_idx]
}

///|
fn decode_hpack_int(
  data : Bytes,
  offset : Int32,
  prefix_bits : Int32,
) -> (Int32, Int32) raise {
  if offset >= data.length() {
    fail("truncated HPACK integer")
  }
  let mask = (1 << prefix_bits) - 1
  let mut val = data[offset].to_int() & mask
  let mut pos = offset + 1
  if val < mask {
    return (val, pos)
  }
  let mut m = 0
  while true {
    if pos >= data.length() {
      fail("truncated HPACK varint")
    }
    let b = data[pos].to_int()
    pos = pos + 1
    val = val + ((b & 0x7F) << m)
    m = m + 7
    if (b & 0x80) == 0 {
      break
    }
    if m > 28 {
      fail("HPACK integer overflow")
    }
  }
  (val, pos)
}

///|
fn decode_hpack_string(data : Bytes, offset : Int32) -> (String, Int32) raise {
  if offset >= data.length() {
    fail("truncated HPACK string")
  }
  let huffman = (data[offset].to_int() & 0x80) != 0
  let (len, start) = decode_hpack_int(data, offset, 7)
  if len < 0 || start + len > data.length() {
    fail("truncated HPACK string payload")
  }
  let raw_bytes = if huffman {
    hpack_huffman_decode(data, start, len)
  } else {
    let arr = FixedArray::make(len, b'\x00')
    for i in 0..<len {
      arr[i] = data[start + i]
    }
    Bytes::from_array(arr)
  }
  let s = @utf8.decode(raw_bytes[:]) catch {
    _ => {
      // Fallback latin-1 decoding for raw header bytes
      let sb = StringBuilder()
      for i in 0..<raw_bytes.length() {
        sb.write_char(Int32::unsafe_to_char(raw_bytes[i].to_int()))
      }
      sb.to_string()
    }
  }
  (s, start + len)
}

///|
/// Decodes an HPACK header block into `(name, value)` pairs.
pub fn HpackDecoder::decode(
  self : HpackDecoder,
  block : Bytes,
) -> Array[(String, String)] raise {
  let out : Array[(String, String)] = []
  let mut pos = 0
  while pos < block.length() {
    let b = block[pos].to_int()
    if (b & 0x80) != 0 {
      // Indexed Header Field (1xxxxxxx)
      let (idx, next_pos) = decode_hpack_int(block, pos, 7)
      pos = next_pos
      out.push(self.lookup(idx))
    } else if (b & 0x40) != 0 {
      // Literal Header Field with Incremental Indexing (01xxxxxx)
      let (idx, next_pos) = decode_hpack_int(block, pos, 6)
      pos = next_pos
      let name = if idx > 0 {
        let (k, _) = self.lookup(idx)
        k
      } else {
        let (k, np) = decode_hpack_string(block, pos)
        pos = np
        k
      }
      let (val, np) = decode_hpack_string(block, pos)
      pos = np
      self.insert_dynamic(name, val)
      out.push((name, val))
    } else if (b & 0x20) != 0 {
      // Dynamic Table Size Update (001xxxxx)
      let (new_size, next_pos) = decode_hpack_int(block, pos, 5)
      pos = next_pos
      self.set_max_table_size(new_size)
    } else {
      // Literal Header Field without Indexing (0000xxxx) or Never Indexed (0001xxxx)
      let (idx, next_pos) = decode_hpack_int(block, pos, 4)
      pos = next_pos
      let name = if idx > 0 {
        let (k, _) = self.lookup(idx)
        k
      } else {
        let (k, np) = decode_hpack_string(block, pos)
        pos = np
        k
      }
      let (val, np) = decode_hpack_string(block, pos)
      pos = np
      out.push((name, val))
    }
  }
  out
}

///|
fn encode_hpack_int(
  out : Array[Byte],
  first_byte_prefix : Int32,
  prefix_bits : Int32,
  value : Int32,
) -> Unit {
  let mask = (1 << prefix_bits) - 1
  if value < mask {
    out.push((first_byte_prefix | value).to_byte())
  } else {
    out.push((first_byte_prefix | mask).to_byte())
    let mut rem = value - mask
    while rem >= 128 {
      out.push(((rem & 0x7F) | 0x80).to_byte())
      rem = rem >> 7
    }
    out.push(rem.to_byte())
  }
}

///|
fn encode_hpack_string(out : Array[Byte], s : String) -> Unit {
  let bytes = @utf8.encode(s)
  encode_hpack_int(out, 0x00, 7, bytes.length())
  for i in 0..<bytes.length() {
    out.push(bytes[i])
  }
}

///|
fn find_static_exact(name : String, value : String) -> Int32? {
  for i in 1..<hpack_static_table.length() {
    let (k, v) = hpack_static_table[i]
    if k == name && v == value {
      return Some(i)
    }
  }
  None
}

///|
fn find_static_name(name : String) -> Int32? {
  for i in 1..<hpack_static_table.length() {
    let (k, _) = hpack_static_table[i]
    if k == name {
      return Some(i)
    }
  }
  None
}

///|
/// Encodes a list of `(lowercase_name, value)` header pairs into an HPACK
/// header block using static-table indexing and literal-without-indexing
/// (stateless and immune to dynamic-table desync).
pub fn encode_hpack_headers(headers : Array[(String, String)]) -> Bytes {
  let out : Array[Byte] = []
  for pair in headers {
    let (name, value) = pair
    match find_static_exact(name, value) {
      Some(idx) => encode_hpack_int(out, 0x80, 7, idx)
      None =>
        match find_static_name(name) {
          Some(idx) => {
            encode_hpack_int(out, 0x00, 4, idx)
            encode_hpack_string(out, value)
          }
          None => {
            out.push(b'\x00')
            encode_hpack_string(out, name)
            encode_hpack_string(out, value)
          }
        }
    }
  }
  Bytes::from_array(out)
}
