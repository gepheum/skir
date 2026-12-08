use std::collections::HashMap;
use std::io::{Read, Write};
use std::sync::Arc;

use flate2::read::{GzDecoder, ZlibDecoder};
use flate2::write::{GzEncoder, ZlibEncoder};
use flate2::Compression;
use skir_client::{RpcError, RpcErrorCode};

/// Pluggable per-message compression codec for SkirRPC framed streams.
///
/// Built-in codecs for `"identity"`, `"gzip"`, `"deflate"`, and `"br"` (Brotli)
/// are registered automatically. Implement this trait to register custom codecs
/// (such as Zstandard or Snappy) on [`RpcServer`][crate::RpcServer] and
/// [`StreamingRpcClient`][crate::StreamingRpcClient].
pub trait CompressionCodec: Send + Sync {
    /// Wire encoding identifier used in `skir-encoding` and
    /// `skir-accept-encoding` headers (e.g. `"gzip"`, `"br"`, `"zstd"`).
    fn name(&self) -> &str;

    /// Compresses an outbound message payload.
    fn compress(&self, data: &[u8]) -> Result<Vec<u8>, RpcError>;

    /// Decompresses an inbound message payload while enforcing `max_output_bytes`.
    ///
    /// Implementations **must** abort with [`RpcErrorCode::ResourceExhausted`]
    /// if the uncompressed output exceeds `max_output_bytes` (decompression-bomb
    /// protection).
    fn decompress(&self, data: &[u8], max_output_bytes: usize) -> Result<Vec<u8>, RpcError>;
}

/// No-op `"identity"` pass-through codec.
#[derive(Debug, Clone, Copy, Default)]
pub struct IdentityCodec;

impl CompressionCodec for IdentityCodec {
    fn name(&self) -> &str {
        "identity"
    }

    fn compress(&self, data: &[u8]) -> Result<Vec<u8>, RpcError> {
        Ok(data.to_vec())
    }

    fn decompress(&self, data: &[u8], max_output_bytes: usize) -> Result<Vec<u8>, RpcError> {
        if data.len() > max_output_bytes {
            return Err(RpcError::new(
                RpcErrorCode::ResourceExhausted,
                format!(
                    "Inbound message size ({} bytes) exceeds maximum ({max_output_bytes} bytes)",
                    data.len()
                ),
            ));
        }
        Ok(data.to_vec())
    }
}

/// Built-in `"gzip"` codec (`RFC 1952`).
#[derive(Debug, Clone, Copy, Default)]
pub struct GzipCodec;

impl CompressionCodec for GzipCodec {
    fn name(&self) -> &str {
        "gzip"
    }

    fn compress(&self, data: &[u8]) -> Result<Vec<u8>, RpcError> {
        let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
        encoder.write_all(data).map_err(|e| {
            RpcError::new(
                RpcErrorCode::Internal,
                format!("Failed to compress 'gzip' message: {e}"),
            )
        })?;
        encoder.finish().map_err(|e| {
            RpcError::new(
                RpcErrorCode::Internal,
                format!("Failed to finish 'gzip' compression: {e}"),
            )
        })
    }

    fn decompress(&self, data: &[u8], max_output_bytes: usize) -> Result<Vec<u8>, RpcError> {
        let decoder = GzDecoder::new(data);
        read_bounded(decoder, data.len(), max_output_bytes, "gzip")
    }
}

/// Built-in `"deflate"` codec (`RFC 1950` zlib-wrapped deflate).
#[derive(Debug, Clone, Copy, Default)]
pub struct DeflateCodec;

impl CompressionCodec for DeflateCodec {
    fn name(&self) -> &str {
        "deflate"
    }

    fn compress(&self, data: &[u8]) -> Result<Vec<u8>, RpcError> {
        let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
        encoder.write_all(data).map_err(|e| {
            RpcError::new(
                RpcErrorCode::Internal,
                format!("Failed to compress 'deflate' message: {e}"),
            )
        })?;
        encoder.finish().map_err(|e| {
            RpcError::new(
                RpcErrorCode::Internal,
                format!("Failed to finish 'deflate' compression: {e}"),
            )
        })
    }

    fn decompress(&self, data: &[u8], max_output_bytes: usize) -> Result<Vec<u8>, RpcError> {
        let decoder = ZlibDecoder::new(data);
        read_bounded(decoder, data.len(), max_output_bytes, "deflate")
    }
}

/// Built-in `"br"` Brotli codec (`RFC 7932`).
#[derive(Debug, Clone, Copy, Default)]
pub struct BrotliCodec;

impl CompressionCodec for BrotliCodec {
    fn name(&self) -> &str {
        "br"
    }

    fn compress(&self, data: &[u8]) -> Result<Vec<u8>, RpcError> {
        let mut out = Vec::new();
        {
            let mut writer = brotli::CompressorWriter::new(&mut out, 4096, 4, 22);
            writer.write_all(data).map_err(|e| {
                RpcError::new(
                    RpcErrorCode::Internal,
                    format!("Failed to compress 'br' message: {e}"),
                )
            })?;
            writer.flush().map_err(|e| {
                RpcError::new(
                    RpcErrorCode::Internal,
                    format!("Failed to flush 'br' message: {e}"),
                )
            })?;
        }
        Ok(out)
    }

    fn decompress(&self, data: &[u8], max_output_bytes: usize) -> Result<Vec<u8>, RpcError> {
        let decoder = brotli::Decompressor::new(data, 4096);
        read_bounded(decoder, data.len(), max_output_bytes, "br")
    }
}

fn read_bounded<R: Read>(
    reader: R,
    compressed_len: usize,
    max_output_bytes: usize,
    encoding_name: &str,
) -> Result<Vec<u8>, RpcError> {
    let limit = (max_output_bytes as u64).saturating_add(1);
    let mut limited = reader.take(limit);
    let initial_cap = compressed_len
        .saturating_mul(2)
        .clamp(64, 65_536)
        .min(max_output_bytes + 1);
    let mut out = Vec::with_capacity(initial_cap);
    limited.read_to_end(&mut out).map_err(|e| {
        RpcError::new(
            RpcErrorCode::Internal,
            format!("Failed to decompress '{encoding_name}' message: {e}"),
        )
    })?;
    if out.len() > max_output_bytes {
        return Err(RpcError::new(
            RpcErrorCode::ResourceExhausted,
            format!(
                "Decompressed '{encoding_name}' message exceeds maximum size ({max_output_bytes} bytes)"
            ),
        ));
    }
    Ok(out)
}

/// Registry of named [`CompressionCodec`] implementations shared by an
/// [`RpcServer`][crate::RpcServer] or [`StreamingRpcClient`][crate::StreamingRpcClient].
#[derive(Clone)]
pub struct CompressionRegistry {
    codecs: HashMap<String, Arc<dyn CompressionCodec>>,
    identity: Arc<dyn CompressionCodec>,
    accept_header_value: String,
}

impl Default for CompressionRegistry {
    fn default() -> Self {
        Self::new(&[])
    }
}

impl CompressionRegistry {
    /// Creates a [`CompressionRegistry`] containing `"identity"`, `"gzip"`,
    /// `"deflate"`, `"br"`, and any `custom_codecs` (which may override or
    /// extend built-in codecs).
    pub fn new(custom_codecs: &[Arc<dyn CompressionCodec>]) -> Self {
        let identity: Arc<dyn CompressionCodec> = Arc::new(IdentityCodec);
        let mut codecs: HashMap<String, Arc<dyn CompressionCodec>> = HashMap::new();
        let mut order: Vec<String> = Vec::new();

        let mut register = |codec: Arc<dyn CompressionCodec>| {
            let key = codec.name().trim().to_ascii_lowercase();
            if key.is_empty() {
                return;
            }
            if key != "identity" && !order.contains(&key) {
                order.push(key.clone());
            }
            codecs.insert(key, codec);
        };

        register(Arc::clone(&identity));
        register(Arc::new(GzipCodec));
        register(Arc::new(DeflateCodec));
        register(Arc::new(BrotliCodec));
        for custom in custom_codecs {
            register(Arc::clone(custom));
        }

        let accept_header_value = order.join(", ");
        Self {
            codecs,
            identity,
            accept_header_value,
        }
    }

    /// Returns the `"identity"` codec.
    pub fn identity(&self) -> Arc<dyn CompressionCodec> {
        Arc::clone(&self.identity)
    }

    /// Looks up a codec by name (`None`, `Some("")`, or `Some("identity")`
    /// returns the identity codec).
    pub fn get(&self, name: Option<&str>) -> Option<Arc<dyn CompressionCodec>> {
        match name.map(str::trim) {
            None | Some("") => Some(Arc::clone(&self.identity)),
            Some(n) if n.eq_ignore_ascii_case("identity") => Some(Arc::clone(&self.identity)),
            Some(n) => self.codecs.get(&n.to_ascii_lowercase()).cloned(),
        }
    }

    /// Negotiates the first supported codec advertised in a comma-separated
    /// `skir-accept-encoding` header value.
    pub fn negotiate(&self, accept_encoding: &str) -> Option<Arc<dyn CompressionCodec>> {
        for part in accept_encoding.split(',') {
            let token = part.split(';').next().unwrap_or("").trim();
            if token.is_empty() {
                continue;
            }
            if let Some(codec) = self.codecs.get(&token.to_ascii_lowercase()) {
                return Some(Arc::clone(codec));
            }
        }
        None
    }

    /// Comma-separated `skir-accept-encoding` value listing all non-identity
    /// registered codecs (e.g. `"gzip, deflate, br"`).
    pub fn accept_encoding_header_value(&self) -> &str {
        &self.accept_header_value
    }
}
