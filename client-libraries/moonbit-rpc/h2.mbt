///|
/// RFC 7540 HTTP/2 framing and multiplexed async connection engine.

///|
let h2_client_preface : Bytes = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

///|
let h2_frame_data : Byte = b'\x00'

///|
let h2_frame_headers : Byte = b'\x01'

///|
let h2_frame_priority : Byte = b'\x02'

///|
let h2_frame_rst_stream : Byte = b'\x03'

///|
let h2_frame_settings : Byte = b'\x04'

///|
let h2_frame_ping : Byte = b'\x06'

///|
let h2_frame_goaway : Byte = b'\x07'

///|
let h2_frame_window_update : Byte = b'\x08'

///|
let h2_frame_continuation : Byte = b'\x09'

///|
let h2_flag_end_stream : Byte = b'\x01'

///|
let h2_flag_ack : Byte = b'\x01'

///|
let h2_flag_end_headers : Byte = b'\x04'

///|
let h2_flag_padded : Byte = b'\x08'

///|
let h2_flag_priority : Byte = b'\x20'

///|
let h2_error_no_error : Int32 = 0

///|
let h2_error_refused_stream : Int32 = 7

///|
let h2_error_cancel : Int32 = 8

///|
let h2_error_enhance_your_calm : Int32 = 11

///|
let h2_rapid_reset_window_ms : Int64 = 10_000L

///|
let h2_initial_window_size : Int32 = 65535

///|
let h2_target_recv_window : Int32 = 1024 * 1024

///|
/// Wraps an already-read prefix with an underlying `&@io.Reader` so a server
/// can peek the first 4 bytes (`"PRI "`) to demux HTTP/2 vs HTTP/1.1 on one
/// port.
priv struct PrefixedReader {
  prefix : Bytes
  mut prefix_pos : Int32
  inner : &@io.Reader
  rbuf : @io.ReaderBuffer
}

///|
fn PrefixedReader::new(prefix : Bytes, inner : &@io.Reader) -> PrefixedReader {
  { prefix, prefix_pos: 0, inner, rbuf: @io.ReaderBuffer::new(), }
}

///|
impl @io.Reader for PrefixedReader with fn _get_internal_buffer(self) {
  self.rbuf
}

///|
impl @io.Reader for PrefixedReader with fn _direct_read(
  self,
  dst,
  offset~,
  max_len~,
) {
  let rem = self.prefix.length() - self.prefix_pos
  if rem > 0 {
    let n = if rem < max_len { rem } else { max_len }
    for i in 0..<n {
      dst[offset + i] = self.prefix[self.prefix_pos + i]
    }
    self.prefix_pos = self.prefix_pos + n
    return n
  }
  self.inner.read(dst, offset~, max_len~)
}

///|
priv struct H2Frame {
  frame_type : Byte
  flags : Byte
  stream_id : Int32
  payload : Bytes
}

///|
fn encode_h2_frame(
  frame_type : Byte,
  flags : Byte,
  stream_id : Int32,
  payload : Bytes,
) -> Bytes {
  let len = payload.length()
  let out = FixedArray::make(9 + len, b'\x00')
  out[0] = ((len >> 16) & 0xFF).to_byte()
  out[1] = ((len >> 8) & 0xFF).to_byte()
  out[2] = (len & 0xFF).to_byte()
  out[3] = frame_type
  out[4] = flags
  let sid = stream_id & 0x7FFF_FFFF
  out[5] = ((sid >> 24) & 0xFF).to_byte()
  out[6] = ((sid >> 16) & 0xFF).to_byte()
  out[7] = ((sid >> 8) & 0xFF).to_byte()
  out[8] = (sid & 0xFF).to_byte()
  for i in 0..<len {
    out[9 + i] = payload[i]
  }
  Bytes::from_array(out)
}

///|
async fn read_h2_frame(reader : &@io.Reader) -> H2Frame? {
  let hdr = reader.read_exactly(9) catch { _ => return None }
  let len = (hdr[0].to_int() << 16) | (hdr[1].to_int() << 8) | hdr[2].to_int()
  let frame_type = hdr[3]
  let flags = hdr[4]
  let stream_id = ((hdr[5].to_int() & 0x7F) << 24) |
    (hdr[6].to_int() << 16) |
    (hdr[7].to_int() << 8) |
    hdr[8].to_int()
  let payload = if len == 0 {
    b""
  } else {
    reader.read_exactly(len) catch {
      _ => return None
    }
  }
  Some({ frame_type, flags, stream_id, payload, })
}

///|
fn read_be_u32(b : Bytes, offset : Int32) -> Int32 {
  (b[offset].to_int() << 24) |
  (b[offset + 1].to_int() << 16) |
  (b[offset + 2].to_int() << 8) |
  b[offset + 3].to_int()
}

///|
fn write_be_u32(val : Int32) -> Bytes {
  Bytes::from_array([
    ((val >> 24) & 0xFF).to_byte(),
    ((val >> 16) & 0xFF).to_byte(),
    ((val >> 8) & 0xFF).to_byte(),
    (val & 0xFF).to_byte(),
  ])
}

///|
/// Events delivered in strict order to an `H2Stream`.
priv enum H2StreamEvent {
  Headers(Array[(String, String)], Bool)
  Data(Bytes, Bool)
  Reset(Int32)
  Eof
}

///|
/// A single bidirectional HTTP/2 stream.
priv struct H2Stream {
  stream_id : Int32
  conn : H2Connection
  events : @aqueue.Queue[H2StreamEvent]
  mut closed_local : Bool
  mut closed_remote : Bool
  mut reset : Bool
  mut cancel_callbacks : Array[() -> Unit]
}

///|
fn H2Stream::new(stream_id : Int32, conn : H2Connection) -> H2Stream {
  {
    stream_id,
    conn,
    events: @aqueue.Queue(kind=@aqueue.Kind::Unbounded),
    closed_local: false,
    closed_remote: false,
    reset: false,
    cancel_callbacks: [],
  }
}

///|
fn H2Stream::on_reset(self : H2Stream, cb : () -> Unit) -> Unit {
  if self.reset {
    cb()
  } else {
    self.cancel_callbacks.push(cb)
  }
}

///|
fn H2Stream::notify_reset(self : H2Stream, error_code : Int32) -> Unit {
  if !self.reset {
    self.reset = true
    self.closed_remote = true
    let cbs = self.cancel_callbacks
    self.cancel_callbacks = []
    for cb in cbs {
      cb()
    }
    let _ = self.events.try_put(Reset(error_code)) catch { _ => false }
  }
}

///|
async fn H2Stream::send_headers(
  self : H2Stream,
  headers : Array[(String, String)],
  end_stream~ : Bool,
) -> Unit {
  if self.closed_local {
    return
  }
  if end_stream {
    self.closed_local = true
  }
  let block = encode_hpack_headers(headers)
  let max_size = self.conn.peer_max_frame_size
  if block.length() <= max_size {
    let mut flags = h2_flag_end_headers
    if end_stream {
      flags = (flags.to_int() | h2_flag_end_stream.to_int()).to_byte()
    }
    self.conn.write_frame(h2_frame_headers, flags, self.stream_id, block)
  } else {
    let mut pos = 0
    let mut first = true
    while pos < block.length() {
      let end = if pos + max_size < block.length() {
        pos + max_size
      } else {
        block.length()
      }
      let slice = slice_bytes(block, pos, end - pos)
      let is_last = end >= block.length()
      if first {
        first = false
        let mut flags = b'\x00'
        if end_stream {
          flags = (flags.to_int() | h2_flag_end_stream.to_int()).to_byte()
        }
        if is_last {
          flags = (flags.to_int() | h2_flag_end_headers.to_int()).to_byte()
        }
        self.conn.write_frame(h2_frame_headers, flags, self.stream_id, slice)
      } else {
        let flags = if is_last { h2_flag_end_headers } else { b'\x00' }
        self.conn.write_frame(
          h2_frame_continuation,
          flags,
          self.stream_id,
          slice,
        )
      }
      pos = end
    }
  }
  if self.closed_local && self.closed_remote {
    self.conn.remove_stream(self.stream_id)
  }
}

///|
async fn H2Stream::send_data(
  self : H2Stream,
  data : Bytes,
  end_stream~ : Bool,
) -> Unit {
  if self.closed_local {
    return
  }
  let max_size = self.conn.peer_max_frame_size
  if data.length() == 0 {
    if end_stream {
      self.closed_local = true
      self.conn.write_frame(
        h2_frame_data,
        h2_flag_end_stream,
        self.stream_id,
        b"",
      )
    }
  } else {
    let mut pos = 0
    while pos < data.length() {
      let end = if pos + max_size < data.length() {
        pos + max_size
      } else {
        data.length()
      }
      let is_last = end >= data.length()
      let chunk = slice_bytes(data, pos, end - pos)
      let flags = if is_last && end_stream {
        self.closed_local = true
        h2_flag_end_stream
      } else {
        b'\x00'
      }
      self.conn.write_frame(h2_frame_data, flags, self.stream_id, chunk)
      pos = end
    }
  }
  if self.closed_local && self.closed_remote {
    self.conn.remove_stream(self.stream_id)
  }
}

///|
async fn H2Stream::send_rst_stream(
  self : H2Stream,
  error_code~ : Int32 = h2_error_cancel,
) -> Unit noraise {
  if self.closed_local && self.closed_remote {
    return
  }
  self.closed_local = true
  self.closed_remote = true
  self.reset = true
  self.conn.write_frame(
    h2_frame_rst_stream,
    b'\x00',
    self.stream_id,
    write_be_u32(error_code),
  ) catch {
    _ => ()
  }
  self.conn.remove_stream(self.stream_id)
}

///|
/// Multiplexed HTTP/2 connection (supports both server and client roles).
priv struct H2Connection {
  is_server : Bool
  reader : &@io.Reader
  writer : &@io.Writer
  close_fn : () -> Unit
  write_mutex : @async.Mutex
  hpack_decoder : HpackDecoder
  streams : Map[Int32, H2Stream]
  mut next_client_stream_id : Int32
  mut last_peer_stream_id : Int32
  local_max_concurrent_streams : Int32
  max_rapid_resets : Int32
  header_read_timeout_ms : Int32
  idle_timeout_ms : Int32
  mut rapid_reset_window_start_ms : Int64
  mut rapid_reset_count : Int32
  mut peer_max_concurrent_streams : Int32
  mut peer_max_frame_size : Int32
  mut goaway_received : Bool
  mut goaway_sent : Bool
  mut closed : Bool
  ping_ack_queue : @aqueue.Queue[Bytes]
}

///|
fn H2Connection::new(
  is_server~ : Bool,
  reader : &@io.Reader,
  writer : &@io.Writer,
  close_fn : () -> Unit,
  local_max_concurrent_streams~ : Int32 = default_max_concurrent_streams,
  max_rapid_resets~ : Int32 = default_max_concurrent_streams * 2,
  header_read_timeout_ms~ : Int32 = default_header_read_timeout_ms,
  idle_timeout_ms~ : Int32 = default_idle_timeout_ms,
) -> H2Connection {
  {
    is_server,
    reader,
    writer,
    close_fn,
    write_mutex: @async.Mutex(),
    hpack_decoder: HpackDecoder::new(),
    streams: Map([]),
    next_client_stream_id: 1,
    last_peer_stream_id: 0,
    local_max_concurrent_streams,
    max_rapid_resets,
    header_read_timeout_ms,
    idle_timeout_ms,
    rapid_reset_window_start_ms: 0L,
    rapid_reset_count: 0,
    peer_max_concurrent_streams: 100,
    peer_max_frame_size: 16384,
    goaway_received: false,
    goaway_sent: false,
    closed: false,
    ping_ack_queue: @aqueue.Queue(kind=@aqueue.Kind::Unbounded),
  }
}

///|
fn H2Connection::active_stream_count(self : H2Connection) -> Int32 {
  self.streams.length()
}

///|
fn H2Connection::remove_stream(self : H2Connection, stream_id : Int32) -> Unit {
  self.streams.remove(stream_id)
}

///|
async fn H2Connection::write_raw(self : H2Connection, data : Bytes) -> Unit {
  self.write_mutex.acquire()
  let res : Result[Unit, Error] = Ok(self.writer.write(data)) catch {
    e => Err(e)
  }
  self.write_mutex.release()
  match res {
    Ok(_) => ()
    Err(e) => raise e
  }
}

///|
async fn H2Connection::write_frame(
  self : H2Connection,
  frame_type : Byte,
  flags : Byte,
  stream_id : Int32,
  payload : Bytes,
) -> Unit {
  let frame_bytes = encode_h2_frame(frame_type, flags, stream_id, payload)
  self.write_raw(frame_bytes)
}

///|
/// Sends initial HTTP/2 SETTINGS and connection-level WINDOW_UPDATE.
async fn H2Connection::send_initial_settings(self : H2Connection) -> Unit {
  // SETTINGS_MAX_CONCURRENT_STREAMS (3) = local_max_concurrent_streams
  // SETTINGS_INITIAL_WINDOW_SIZE (4) = 1 MiB
  let max_streams = self.local_max_concurrent_streams
  let payload = Bytes::from_array([
    b'\x00',
    b'\x03',
    ((max_streams >> 24) & 0xFF).to_byte(),
    ((max_streams >> 16) & 0xFF).to_byte(),
    ((max_streams >> 8) & 0xFF).to_byte(),
    (max_streams & 0xFF).to_byte(),
    b'\x00',
    b'\x04',
    b'\x00',
    b'\x10',
    b'\x00',
    b'\x00',
  ])
  if !self.is_server {
    // Client sends 24-byte preface + SETTINGS together
    let combined = concat_bytes(
      h2_client_preface,
      encode_h2_frame(h2_frame_settings, b'\x00', 0, payload),
    )
    self.write_raw(combined)
  } else {
    self.write_frame(h2_frame_settings, b'\x00', 0, payload)
  }
  // Increase connection-level receive window to 1 MiB
  let delta = h2_target_recv_window - h2_initial_window_size
  if delta > 0 {
    self.write_frame(h2_frame_window_update, b'\x00', 0, write_be_u32(delta))
  }
}

///|
/// Opens a new client-initiated stream (odd stream ID).
fn H2Connection::open_client_stream(
  self : H2Connection,
) -> H2Stream raise @client.RpcError {
  if self.closed || self.goaway_received {
    raise @client.RpcError::new(
      @client.RpcErrorCode::Unavailable,
      "HTTP/2 connection is closed or draining",
    )
  }
  let sid = self.next_client_stream_id
  self.next_client_stream_id = sid + 2
  let stream = H2Stream::new(sid, self)
  self.streams.set(sid, stream)
  stream
}

///|
/// Sends a `GOAWAY` frame to gracefully drain the connection.
async fn H2Connection::send_goaway(
  self : H2Connection,
  error_code~ : Int32 = h2_error_no_error,
) -> Unit {
  if self.goaway_sent || self.closed {
    return
  }
  self.goaway_sent = true
  let last_sid = self.last_peer_stream_id
  let payload = concat_bytes(write_be_u32(last_sid), write_be_u32(error_code))
  self.write_frame(h2_frame_goaway, b'\x00', 0, payload) catch {
    _ => ()
  }
}

///|
/// Sends a `PING` frame and awaits its `PING ACK` within `timeout_ms`.
async fn H2Connection::ping(self : H2Connection, timeout_ms : Int32) -> Bool {
  if self.closed {
    return false
  }
  let ping_data = b"SKIRPING"
  self.write_frame(h2_frame_ping, b'\x00', 0, ping_data) catch {
    _ => return false
  }
  let ack = @async.with_timeout_opt(timeout_ms, () => self.ping_ack_queue.get()) catch {
    _ => return false
  }
  match ack {
    Some(_) => true
    None => false
  }
}

///|
/// Closes the underlying transport and notifies all active streams.
fn H2Connection::close(self : H2Connection) -> Unit {
  if self.closed {
    return
  }
  self.closed = true
  (self.close_fn)()
  let active : Array[H2Stream] = []
  for _, s in self.streams {
    active.push(s)
  }
  self.streams.clear()
  for s in active {
    s.notify_reset(h2_error_cancel)
  }
}

///|
/// Runs the HTTP/2 read loop until the peer disconnects or an error occurs.
///
/// For server connections, `on_new_stream` is invoked whenever a client opens
/// a new stream with an initial `HEADERS` frame.
async fn H2Connection::run_read_loop(
  self : H2Connection,
  on_new_stream : (H2Stream, Array[(String, String)], Bool) -> Unit,
) -> Unit {
  if self.is_server {
    // Verify 24-byte HTTP/2 client connection preface within header_read_timeout_ms
    let preface_opt : Bytes? = if self.header_read_timeout_ms > 0 {
      @async.with_timeout_opt(self.header_read_timeout_ms, () => {
        self.reader.read_exactly(24)
      }) catch {
        _ => None
      }
    } else {
      Some(self.reader.read_exactly(24)) catch {
        _ => None
      }
    }
    let preface = match preface_opt {
      Some(b) => b
      None => {
        self.close()
        return
      }
    }
    if preface != h2_client_preface {
      self.close()
      return
    }
  }

  let mut pending_header_stream : Int32 = 0
  let mut pending_header_end_stream : Bool = false
  let pending_header_chunks : Array[Byte] = []

  while !self.closed {
    let frame_opt : H2Frame? = if self.is_server &&
      pending_header_stream != 0 &&
      self.header_read_timeout_ms > 0 {
      match
        (@async.with_timeout_opt(self.header_read_timeout_ms, () => {
          read_h2_frame(self.reader)
        }) catch {
          _ => None
        }) {
        Some(f) => f
        None => break
      }
    } else if self.is_server &&
      self.idle_timeout_ms > 0 &&
      self.streams.is_empty() {
      match
        (@async.with_timeout_opt(self.idle_timeout_ms, () => {
          read_h2_frame(self.reader)
        }) catch {
          _ => None
        }) {
        Some(f) => f
        None => {
          self.send_goaway(error_code=h2_error_no_error)
          break
        }
      }
    } else {
      read_h2_frame(self.reader)
    }
    let frame = match frame_opt {
      Some(f) => f
      None => break
    }

    if frame.frame_type == h2_frame_settings {
      if (frame.flags.to_int() & h2_flag_ack.to_int()) == 0 {
        let mut i = 0
        while i + 6 <= frame.payload.length() {
          let id = (frame.payload[i].to_int() << 8) |
            frame.payload[i + 1].to_int()
          let val = read_be_u32(frame.payload, i + 2)
          if id == 1 && val >= 0 {
            self.hpack_decoder.set_max_table_size(val)
          } else if id == 3 && val > 0 {
            self.peer_max_concurrent_streams = val
          } else if id == 5 && val >= 16384 && val <= 16_777_215 {
            self.peer_max_frame_size = val
          }
          i = i + 6
        }
        // Send SETTINGS ACK
        self.write_frame(h2_frame_settings, h2_flag_ack, 0, b"") catch {
          _ => break
        }
      }
    } else if frame.frame_type == h2_frame_ping {
      if (frame.flags.to_int() & h2_flag_ack.to_int()) != 0 {
        let _ = self.ping_ack_queue.try_put(frame.payload) catch { _ => false }
      } else if frame.payload.length() == 8 {
        self.write_frame(h2_frame_ping, h2_flag_ack, 0, frame.payload) catch {
          _ => break
        }
      }
    } else if frame.frame_type == h2_frame_goaway {
      self.goaway_received = true
    } else if frame.frame_type == h2_frame_window_update ||
      frame.frame_type == h2_frame_priority {
      // Flow control / priority hint acknowledged
      ()
    } else if frame.frame_type == h2_frame_rst_stream {
      let err_code = if frame.payload.length() >= 4 {
        read_be_u32(frame.payload, 0)
      } else {
        h2_error_cancel
      }
      match self.streams.get(frame.stream_id) {
        Some(stream) => {
          stream.notify_reset(err_code)
          self.remove_stream(frame.stream_id)
        }
        None => ()
      }
      if self.is_server && self.max_rapid_resets > 0 {
        let now = @async.now()
        if self.rapid_reset_window_start_ms == 0L ||
          now - self.rapid_reset_window_start_ms >= h2_rapid_reset_window_ms {
          self.rapid_reset_window_start_ms = now
          self.rapid_reset_count = 1
        } else {
          self.rapid_reset_count = self.rapid_reset_count + 1
        }
        if self.rapid_reset_count > self.max_rapid_resets {
          self.send_goaway(error_code=h2_error_enhance_your_calm)
          break
        }
      }
    } else if frame.frame_type == h2_frame_headers {
      let mut start = 0
      let mut end = frame.payload.length()
      if (frame.flags.to_int() & h2_flag_padded.to_int()) != 0 && end > 0 {
        let pad_len = frame.payload[0].to_int()
        start = start + 1
        end = end - pad_len
      }
      if (frame.flags.to_int() & h2_flag_priority.to_int()) != 0 {
        start = start + 5
      }
      if end < start {
        end = start
      }
      let end_stream = (frame.flags.to_int() & h2_flag_end_stream.to_int()) != 0
      let end_headers = (frame.flags.to_int() & h2_flag_end_headers.to_int()) !=
        0
      if end_headers {
        let block = slice_bytes(frame.payload, start, end - start)
        let decoded = self.hpack_decoder.decode(block) catch { _ => break }
        self.dispatch_headers(
          frame.stream_id,
          decoded,
          end_stream,
          on_new_stream,
        )
      } else {
        pending_header_stream = frame.stream_id
        pending_header_end_stream = end_stream
        pending_header_chunks.clear()
        for i in start..<end {
          pending_header_chunks.push(frame.payload[i])
        }
      }
    } else if frame.frame_type == h2_frame_continuation {
      if frame.stream_id != pending_header_stream {
        break
      }
      for i in 0..<frame.payload.length() {
        pending_header_chunks.push(frame.payload[i])
      }
      if (frame.flags.to_int() & h2_flag_end_headers.to_int()) != 0 {
        let block = Bytes::from_array(pending_header_chunks)
        pending_header_chunks.clear()
        let sid = pending_header_stream
        let es = pending_header_end_stream
        pending_header_stream = 0
        let decoded = self.hpack_decoder.decode(block) catch { _ => break }
        self.dispatch_headers(sid, decoded, es, on_new_stream)
      }
    } else if frame.frame_type == h2_frame_data {
      let mut start = 0
      let mut end = frame.payload.length()
      if (frame.flags.to_int() & h2_flag_padded.to_int()) != 0 && end > 0 {
        let pad_len = frame.payload[0].to_int()
        start = start + 1
        end = end - pad_len
      }
      if end < start {
        end = start
      }
      let data_len = frame.payload.length()
      if data_len > 0 {
        // Replenish connection & stream flow control windows immediately
        let inc = write_be_u32(data_len)
        self.write_frame(h2_frame_window_update, b'\x00', 0, inc) catch {
          _ => ()
        }
        self.write_frame(h2_frame_window_update, b'\x00', frame.stream_id, inc) catch {
          _ => ()
        }
      }
      let end_stream = (frame.flags.to_int() & h2_flag_end_stream.to_int()) != 0
      let data = slice_bytes(frame.payload, start, end - start)
      match self.streams.get(frame.stream_id) {
        Some(stream) => {
          if end_stream {
            stream.closed_remote = true
          }
          let _ = stream.events.try_put(Data(data, end_stream)) catch {
            _ => false
          }
          if stream.closed_local && stream.closed_remote {
            self.remove_stream(frame.stream_id)
          }
        }
        None => ()
      }
    }
  }

  self.close()
}

///|
async fn H2Connection::dispatch_headers(
  self : H2Connection,
  stream_id : Int32,
  headers : Array[(String, String)],
  end_stream : Bool,
  on_new_stream : (H2Stream, Array[(String, String)], Bool) -> Unit,
) -> Unit {
  match self.streams.get(stream_id) {
    Some(stream) => {
      if end_stream {
        stream.closed_remote = true
      }
      let _ = stream.events.try_put(Headers(headers, end_stream)) catch {
        _ => false
      }
      if stream.closed_local && stream.closed_remote {
        self.remove_stream(stream_id)
      }
    }
    None =>
      if self.is_server && !self.goaway_sent {
        if self.local_max_concurrent_streams > 0 &&
          self.streams.length() >= self.local_max_concurrent_streams {
          self.write_frame(
            h2_frame_rst_stream,
            b'\x00',
            stream_id,
            write_be_u32(h2_error_refused_stream),
          ) catch {
            _ => ()
          }
          return
        }
        if stream_id > self.last_peer_stream_id {
          self.last_peer_stream_id = stream_id
        }
        let stream = H2Stream::new(stream_id, self)
        if end_stream {
          stream.closed_remote = true
        }
        self.streams.set(stream_id, stream)
        on_new_stream(stream, headers, end_stream)
      }
  }
}

///|
fn slice_bytes(b : Bytes, start : Int32, len : Int32) -> Bytes {
  if len <= 0 {
    return b""
  }
  let arr = FixedArray::make(len, b'\x00')
  for i in 0..<len {
    arr[i] = b[start + i]
  }
  Bytes::from_array(arr)
}

///|
fn concat_bytes(a : Bytes, b : Bytes) -> Bytes {
  let out = FixedArray::make(a.length() + b.length(), b'\x00')
  for i in 0..<a.length() {
    out[i] = a[i]
  }
  for i in 0..<b.length() {
    out[a.length() + i] = b[i]
  }
  Bytes::from_array(out)
}
