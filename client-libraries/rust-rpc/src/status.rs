use base64::Engine as _;
use skir_client::{Headers, PackedErrorDetail, RpcError, RpcErrorCode};

/// Internal wire status representing either success (`0` / `"ok"`) or one of
/// the 16 canonical [`RpcErrorCode`] failures (`1..=16`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RpcStatus {
    /// Successful RPC completion (`0`).
    Ok,
    /// Failed RPC completion (`1..=16`).
    Error(RpcErrorCode),
}

impl RpcStatus {
    /// Maps this status to its compact wire integer (`0..=16`).
    pub const fn wire_number(self) -> u8 {
        match self {
            RpcStatus::Ok => 0,
            RpcStatus::Error(code) => code.wire_number(),
        }
    }
}

/// Parses a JSON wire status value (`0..=16`, `"0".."16"`, `"ok"`, or status
/// name) into an [`RpcStatus`].
pub fn parse_wire_status_value(val: Option<&serde_json::Value>) -> RpcStatus {
    match val {
        Some(serde_json::Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                if i == 0 {
                    RpcStatus::Ok
                } else if let Some(code) = RpcErrorCode::from_wire_number(i) {
                    RpcStatus::Error(code)
                } else {
                    RpcStatus::Error(RpcErrorCode::Unknown)
                }
            } else {
                RpcStatus::Error(RpcErrorCode::Unknown)
            }
        }
        Some(serde_json::Value::String(s)) => parse_wire_status_str(s),
        _ => RpcStatus::Error(RpcErrorCode::Unknown),
    }
}

/// Parses a string wire status (`"0".."16"`, `"ok"`, or canonical status name)
/// into an [`RpcStatus`].
pub fn parse_wire_status_str(raw: &str) -> RpcStatus {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return RpcStatus::Error(RpcErrorCode::Unknown);
    }
    if !trimmed.is_empty() && trimmed.bytes().all(|b| b.is_ascii_digit()) {
        if let Ok(num) = trimmed.parse::<i64>() {
            if num == 0 {
                return RpcStatus::Ok;
            }
            if let Some(code) = RpcErrorCode::from_wire_number(num) {
                return RpcStatus::Error(code);
            }
        }
        return RpcStatus::Error(RpcErrorCode::Unknown);
    }
    if trimmed.eq_ignore_ascii_case("ok") {
        return RpcStatus::Ok;
    }
    match RpcErrorCode::from_code_str(trimmed) {
        Some(code) => RpcStatus::Error(code),
        None => RpcStatus::Error(RpcErrorCode::Unknown),
    }
}

/// Encodes a slice of [`PackedErrorDetail`] entries into the binary wire format:
/// `[count: u16 BE] ( [id_len: u16 BE][id UTF-8][payload_len: u32 BE][payload] )*`.
pub fn encode_error_details_wire(details: &[PackedErrorDetail]) -> Vec<u8> {
    let count = details.len().min(u16::MAX as usize);
    let mut total_bytes = 2usize;
    for d in details.iter().take(count) {
        total_bytes += 2 + d.type_id.len().min(u16::MAX as usize) + 4 + d.payload.len();
    }
    let mut out = Vec::with_capacity(total_bytes);
    out.extend_from_slice(&(count as u16).to_be_bytes());
    for d in details.iter().take(count) {
        let id_bytes = d.type_id.as_bytes();
        let id_len = id_bytes.len().min(u16::MAX as usize);
        out.extend_from_slice(&(id_len as u16).to_be_bytes());
        out.extend_from_slice(&id_bytes[..id_len]);
        out.extend_from_slice(&(d.payload.len() as u32).to_be_bytes());
        out.extend_from_slice(&d.payload);
    }
    out
}

/// Decodes a binary error-details buffer back into [`PackedErrorDetail`] entries.
pub fn decode_error_details_wire(buf: &[u8]) -> Vec<PackedErrorDetail> {
    if buf.len() < 2 {
        return Vec::new();
    }
    let count = u16::from_be_bytes([buf[0], buf[1]]) as usize;
    let mut offset = 2usize;
    let mut out = Vec::with_capacity(count.min(16));
    for _ in 0..count {
        if offset + 2 > buf.len() {
            break;
        }
        let id_len = u16::from_be_bytes([buf[offset], buf[offset + 1]]) as usize;
        offset += 2;
        if offset + id_len + 4 > buf.len() {
            break;
        }
        let type_id = String::from_utf8_lossy(&buf[offset..offset + id_len]).into_owned();
        offset += id_len;
        let payload_len = u32::from_be_bytes([
            buf[offset],
            buf[offset + 1],
            buf[offset + 2],
            buf[offset + 3],
        ]) as usize;
        offset += 4;
        if offset + payload_len > buf.len() {
            break;
        }
        let payload = buf[offset..offset + payload_len].to_vec();
        offset += payload_len;
        out.push(PackedErrorDetail { type_id, payload });
    }
    out
}

/// Encodes [`PackedErrorDetail`] entries as a standard Base64 string.
pub fn encode_error_details_base64(details: &[PackedErrorDetail]) -> String {
    base64::engine::general_purpose::STANDARD.encode(encode_error_details_wire(details))
}

/// Decodes a Base64-encoded error-details string into [`PackedErrorDetail`] entries.
pub fn decode_error_details_base64(b64: &str) -> Result<Vec<PackedErrorDetail>, String> {
    let raw = base64::engine::general_purpose::STANDARD
        .decode(b64.trim())
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(b64.trim()))
        .map_err(|e| format!("invalid base64 in error details: {e}"))?;
    Ok(decode_error_details_wire(&raw))
}

/// Converts a deprecated [`skir_client::ServiceError`] into an [`RpcError`].
#[allow(deprecated)]
pub fn service_error_to_rpc_error(err: &skir_client::ServiceError) -> RpcError {
    let status = err.status_code.as_u16();
    RpcError::new(RpcErrorCode::from_http_status(status), err.message.clone())
        .with_status_code(status)
}

/// Percent-encodes non-ASCII or control characters for `skir-message` HTTP headers.
pub fn encode_status_message(message: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(message.len());
    for &b in message.as_bytes() {
        if (0x20..=0x7e).contains(&b) && b != b'%' {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
    }
    out
}

/// Decodes a percent-encoded `skir-message` HTTP header back into UTF-8.
pub fn decode_status_message(encoded: &str) -> String {
    percent_decode_uri_component(encoded).unwrap_or_else(|_| encoded.to_owned())
}

/// Percent-encodes a UTF-8 string matching ECMAScript `encodeURIComponent`.
pub fn percent_encode_uri_component(input: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(input.len() + 16);
    for &b in input.as_bytes() {
        let unreserved = b.is_ascii_alphanumeric()
            || matches!(
                b,
                b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')'
            );
        if unreserved {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
    }
    out
}

/// Percent-decodes a URI component into valid UTF-8, returning an error if
/// malformed `%XX` escapes or invalid UTF-8 bytes are present.
pub fn percent_decode_uri_component(input: &str) -> Result<String, String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return Err("incomplete percent-encoding escape".to_owned());
            }
            let hex_str = std::str::from_utf8(&bytes[i + 1..i + 3])
                .map_err(|_| "invalid percent-encoding escape".to_owned())?;
            let val = u8::from_str_radix(hex_str, 16)
                .map_err(|_| "invalid hex digits in percent-encoding".to_owned())?;
            out.push(val);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).map_err(|e| format!("invalid UTF-8 after percent-decoding: {e}"))
}

/// Converts an `http::HeaderMap` into [`Headers`], skipping HTTP/2 pseudo-headers.
pub fn headers_from_http_map(map: &http::HeaderMap) -> Headers {
    let mut out = Headers::new();
    for (name, value) in map.iter() {
        let k = name.as_str();
        if k.starts_with(':') {
            continue;
        }
        if let Ok(v) = value.to_str() {
            out.append(k, v);
        }
    }
    out
}

/// Returns `true` if `name` is a connection-level or transport-managed HTTP header
/// that must not be overwritten directly by application headers.
pub fn is_reserved_transport_header(name: &str) -> bool {
    matches!(
        name,
        "connection"
            | "keep-alive"
            | "proxy-connection"
            | "transfer-encoding"
            | "upgrade"
            | "content-length"
            | "host"
            | "te"
    )
}

/// Copies non-reserved headers from [`Headers`] into an `http::HeaderMap`.
pub fn append_custom_headers_to_http_map(src: &Headers, dst: &mut http::HeaderMap) {
    for (k, v) in src.iter() {
        if k.starts_with(':') || is_reserved_transport_header(k) {
            continue;
        }
        if let (Ok(hname), Ok(hval)) = (
            http::header::HeaderName::from_bytes(k.as_bytes()),
            http::header::HeaderValue::from_str(v),
        ) {
            dst.append(hname, hval);
        }
    }
}
