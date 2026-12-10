use bytes::{Buf, BufMut, Bytes, BytesMut};
use skir_client::{
    DeserializeOptions, Headers, PackedErrorDetail, RpcError, RpcErrorCode, Serializer,
    UnrecognizedValues,
};

use crate::compression::CompressionCodec;
use crate::status::{
    decode_error_details_base64, encode_error_details_base64, parse_wire_status_value, RpcStatus,
};

/// Default maximum uncompressed message payload size (`4 MiB`, matching gRPC).
pub const DEFAULT_MAX_MESSAGE_BYTES: usize = 4 * 1024 * 1024;

/// Default minimum uncompressed payload size (in bytes) before applying
/// outbound message compression (`256`).
pub const DEFAULT_MIN_COMPRESSION_BYTES: usize = 256;

/// Frame flag bit 0 (`0x01`): payload is compressed using the negotiated
/// `skir-encoding` codec.
pub const FRAME_FLAG_COMPRESSED: u8 = 0x01;

/// Frame flag bit 1 (`0x02`): terminal End-Of-Stream JSON status & trailing
/// metadata envelope (`{ code, message?, details?, trailers? }`).
pub const FRAME_FLAG_END_STREAM: u8 = 0x02;

const KNOWN_FRAME_FLAGS: u8 = FRAME_FLAG_COMPRESSED | FRAME_FLAG_END_STREAM;

/// Canonical MIME `Content-Type` for SkirRPC length-prefixed framed streams.
pub const CONTENT_TYPE_SKIR: &str = "application/skir";

/// Returns `true` if `content_type` identifies a SkirRPC framed stream
/// (`application/skir`, ignoring parameters such as `; charset=...`).
pub fn is_framed_content_type(content_type: Option<&str>) -> bool {
    let Some(ct) = content_type else {
        return false;
    };
    let media_type = ct.split(';').next().unwrap_or("").trim();
    media_type.eq_ignore_ascii_case(CONTENT_TYPE_SKIR)
}

/// Serializes a typed Skir message into compact Skir binary bytes (prefixed with `"skir"`).
pub fn serialize_message<T: 'static>(serializer: &Serializer<T>, value: &T) -> Vec<u8> {
    serializer.to_bytes(value)
}

/// Deserializes uncompressed payload bytes into a typed Skir message using
/// [`Serializer::from_bytes`] (which accepts **both** Skir `"skir"` binary and
/// UTF-8 JSON frames transparently).
pub fn deserialize_message<T: 'static>(
    serializer: &Serializer<T>,
    payload: &[u8],
    keep_unrecognized_values: bool,
) -> Result<T, RpcError> {
    deserialize_message_with_max_depth(serializer, payload, keep_unrecognized_values, -1)
}

/// Like [`deserialize_message`], with an optional maximum container nesting
/// depth (`< 0` disables the check).
pub fn deserialize_message_with_max_depth<T: 'static>(
    serializer: &Serializer<T>,
    payload: &[u8],
    keep_unrecognized_values: bool,
    max_nesting_depth: i32,
) -> Result<T, RpcError> {
    let policy = if keep_unrecognized_values {
        UnrecognizedValues::Keep
    } else {
        UnrecognizedValues::Drop
    };
    let opts = DeserializeOptions::new()
        .with_unrecognized_values(policy)
        .with_max_nesting_depth(max_nesting_depth);
    serializer
        .from_bytes_with_options(payload, opts)
        .map_err(|e| {
            RpcError::new(
                RpcErrorCode::InvalidArgument,
                format!("Failed to decode Skir message: {e}"),
            )
        })
}

/// Terminal End-Of-Stream status and trailing metadata decoded from a `0x02`
/// envelope frame.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EndStreamEnvelope {
    /// Terminal RPC status (`Ok` or one of the 16 canonical [`RpcErrorCode`]s).
    pub status: RpcStatus,
    /// Optional human-readable error message.
    pub message: Option<String>,
    /// Optional packed binary error details.
    pub details: Vec<PackedErrorDetail>,
    /// Trailing response headers.
    pub trailers: Headers,
}

/// Discriminated frame emitted by [`FrameDecoder::push`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodedFrame {
    /// Uncompressed Skir message frame (`0x00` or `0x01`).
    Message(Bytes),
    /// Terminal End-Of-Stream status & trailers frame (`0x02` or `0x03`).
    EndStream(EndStreamEnvelope),
}

/// Encodes an uncompressed message payload into a 5-byte length-prefixed
/// SkirRPC frame (`[flags: u8][length: u32 BE][payload]`).
pub fn encode_envelope_frame(
    uncompressed_payload: &[u8],
    codec: &dyn CompressionCodec,
    min_compression_bytes: usize,
    max_send_message_bytes: usize,
) -> Result<Bytes, RpcError> {
    if uncompressed_payload.len() > max_send_message_bytes {
        return Err(RpcError::new(
            RpcErrorCode::ResourceExhausted,
            format!(
                "Outbound message size ({} bytes) exceeds maximum ({max_send_message_bytes} bytes)",
                uncompressed_payload.len()
            ),
        ));
    }

    if codec.name() != "identity" && uncompressed_payload.len() >= min_compression_bytes {
        let compressed = codec.compress(uncompressed_payload)?;
        Ok(build_raw_frame(FRAME_FLAG_COMPRESSED, &compressed))
    } else {
        Ok(build_raw_frame(0, uncompressed_payload))
    }
}

/// Encodes a terminal `0x02` End-Of-Stream JSON status & trailers frame.
pub fn encode_end_stream_frame(
    envelope: &EndStreamEnvelope,
    codec: &dyn CompressionCodec,
    min_compression_bytes: usize,
    max_send_message_bytes: usize,
) -> Result<Bytes, RpcError> {
    let mut obj = serde_json::Map::new();
    obj.insert(
        "code".to_owned(),
        serde_json::Value::Number(envelope.status.wire_number().into()),
    );
    if let Some(msg) = &envelope.message {
        if !msg.is_empty() {
            obj.insert("message".to_owned(), serde_json::Value::String(msg.clone()));
        }
    }
    if !envelope.details.is_empty() {
        obj.insert(
            "details".to_owned(),
            serde_json::Value::String(encode_error_details_base64(&envelope.details)),
        );
    }
    if !envelope.trailers.is_empty() {
        let mut trailers_map = serde_json::Map::new();
        for key in envelope.trailers.keys() {
            let vals: Vec<serde_json::Value> = envelope
                .trailers
                .get_all(key)
                .iter()
                .map(|v| serde_json::Value::String(v.clone()))
                .collect();
            trailers_map.insert(key.to_owned(), serde_json::Value::Array(vals));
        }
        obj.insert(
            "trailers".to_owned(),
            serde_json::Value::Object(trailers_map),
        );
    }

    let json_bytes = serde_json::to_vec(&serde_json::Value::Object(obj)).map_err(|e| {
        RpcError::new(
            RpcErrorCode::Internal,
            format!("Failed to serialize end-of-stream frame: {e}"),
        )
    })?;
    if json_bytes.len() > max_send_message_bytes {
        return Err(RpcError::new(
            RpcErrorCode::ResourceExhausted,
            format!(
                "End-of-stream frame ({} bytes) exceeds maximum ({max_send_message_bytes} bytes)",
                json_bytes.len()
            ),
        ));
    }

    if codec.name() != "identity" && json_bytes.len() >= min_compression_bytes {
        let compressed = codec.compress(&json_bytes)?;
        Ok(build_raw_frame(
            FRAME_FLAG_END_STREAM | FRAME_FLAG_COMPRESSED,
            &compressed,
        ))
    } else {
        Ok(build_raw_frame(FRAME_FLAG_END_STREAM, &json_bytes))
    }
}

/// Decodes an uncompressed `0x02` End-Of-Stream JSON payload into an
/// [`EndStreamEnvelope`].
pub fn decode_end_stream_payload(payload: &[u8]) -> Result<EndStreamEnvelope, RpcError> {
    let val: serde_json::Value = serde_json::from_slice(payload).map_err(|e| {
        RpcError::new(
            RpcErrorCode::Internal,
            format!("Invalid JSON in SkirRPC end-of-stream frame: {e}"),
        )
    })?;
    let Some(obj) = val.as_object() else {
        return Err(RpcError::new(
            RpcErrorCode::Internal,
            "Malformed SkirRPC end-of-stream frame payload",
        ));
    };

    let status = parse_wire_status_value(obj.get("code"));
    let message = obj
        .get("message")
        .and_then(|v| v.as_str())
        .map(ToOwned::to_owned);

    let details = match obj.get("details").and_then(|v| v.as_str()) {
        Some(b64) if !b64.is_empty() => decode_error_details_base64(b64).map_err(|e| {
            RpcError::new(
                RpcErrorCode::Internal,
                format!("Malformed error details in end-of-stream frame: {e}"),
            )
        })?,
        _ => Vec::new(),
    };

    let mut trailers = Headers::new();
    if let Some(trailers_obj) = obj.get("trailers").and_then(|v| v.as_object()) {
        for (k, raw_vals) in trailers_obj {
            if let Some(arr) = raw_vals.as_array() {
                for item in arr {
                    if let Some(s) = item.as_str() {
                        trailers.append(k, s);
                    }
                }
            } else if let Some(s) = raw_vals.as_str() {
                trailers.append(k, s);
            }
        }
    }

    Ok(EndStreamEnvelope {
        status,
        message,
        details,
        trailers,
    })
}

fn build_raw_frame(flags: u8, wire_payload: &[u8]) -> Bytes {
    let mut out = BytesMut::with_capacity(5 + wire_payload.len());
    out.put_u8(flags);
    out.put_u32(wire_payload.len() as u32);
    out.put_slice(wire_payload);
    out.freeze()
}

/// Stateful streaming decoder for 5-byte length-prefixed SkirRPC frames.
///
/// Handles arbitrary TCP/HTTP chunk boundaries, bounded streaming decompression,
/// `0x02` End-Of-Stream envelopes, and partial-frame EOF detection
/// ([`RpcErrorCode::DataLoss`]).
pub struct FrameDecoder {
    buf: BytesMut,
    end_stream_received: bool,
    max_receive_message_bytes: usize,
    codec: std::sync::Arc<dyn CompressionCodec>,
}

impl FrameDecoder {
    /// Creates a new [`FrameDecoder`] with the specified size limit and
    /// decompression codec.
    pub fn new(
        max_receive_message_bytes: usize,
        codec: std::sync::Arc<dyn CompressionCodec>,
    ) -> Self {
        Self {
            buf: BytesMut::new(),
            end_stream_received: false,
            max_receive_message_bytes,
            codec,
        }
    }

    /// Replaces the inbound decompression codec (e.g. once response headers arrive).
    pub fn set_codec(&mut self, codec: std::sync::Arc<dyn CompressionCodec>) {
        self.codec = codec;
    }

    /// Returns `true` if a `0x02` End-Of-Stream frame has been decoded.
    pub fn has_received_end_stream(&self) -> bool {
        self.end_stream_received
    }

    /// Pushes an incoming `DATA` chunk and returns all complete decoded frames.
    pub fn push(&mut self, chunk: &[u8]) -> Result<Vec<DecodedFrame>, RpcError> {
        if chunk.is_empty() {
            return Ok(Vec::new());
        }
        self.buf.extend_from_slice(chunk);

        let mut frames = Vec::new();
        while self.buf.len() >= 5 {
            if self.end_stream_received {
                return Err(RpcError::new(
                    RpcErrorCode::Internal,
                    "Received trailing frame after SkirRPC end-of-stream frame",
                ));
            }

            let flags = self.buf[0];
            let length =
                u32::from_be_bytes([self.buf[1], self.buf[2], self.buf[3], self.buf[4]]) as usize;

            if (flags & !KNOWN_FRAME_FLAGS) != 0 {
                return Err(RpcError::new(
                    RpcErrorCode::Internal,
                    format!("Unsupported envelope frame flags: 0x{flags:02x}"),
                ));
            }
            if length > self.max_receive_message_bytes {
                return Err(RpcError::new(
                    RpcErrorCode::ResourceExhausted,
                    format!(
                        "Inbound frame size ({length} bytes) exceeds maximum ({} bytes)",
                        self.max_receive_message_bytes
                    ),
                ));
            }
            if self.buf.len() < 5 + length {
                break;
            }

            self.buf.advance(5);
            let wire_payload = self.buf.split_to(length).freeze();

            let uncompressed: Bytes = if (flags & FRAME_FLAG_COMPRESSED) != 0 {
                if self.codec.name() == "identity" {
                    return Err(RpcError::new(
                        RpcErrorCode::Internal,
                        "Received compressed frame without a negotiated skir-encoding header",
                    ));
                }
                Bytes::from(
                    self.codec
                        .decompress(&wire_payload, self.max_receive_message_bytes)?,
                )
            } else {
                wire_payload
            };

            if (flags & FRAME_FLAG_END_STREAM) != 0 {
                self.end_stream_received = true;
                let envelope = decode_end_stream_payload(&uncompressed)?;
                frames.push(DecodedFrame::EndStream(envelope));
            } else {
                frames.push(DecodedFrame::Message(uncompressed));
            }
        }
        Ok(frames)
    }

    /// Must be called when the transport stream reaches EOF to ensure no
    /// truncated partial frame bytes remain buffered.
    pub fn finish(&self) -> Result<(), RpcError> {
        if !self.buf.is_empty() {
            return Err(RpcError::new(
                RpcErrorCode::DataLoss,
                format!(
                    "Truncated SkirRPC frame at end of stream ({} trailing bytes)",
                    self.buf.len()
                ),
            ));
        }
        Ok(())
    }
}
