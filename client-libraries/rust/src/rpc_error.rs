use super::headers::Headers;
use super::serializer::{JsonFlavor, Serializer, UnrecognizedValues};

/// Canonical error status codes for SkirRPC, aligned 1:1 with the 16 non-OK
/// gRPC status codes (`1` through `16`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RpcErrorCode {
    /// The operation was cancelled, typically by the caller (`1`, HTTP `499`).
    Cancelled,
    /// Unknown error (`2`, HTTP `500`).
    Unknown,
    /// The client specified an invalid argument (`3`, HTTP `400`).
    InvalidArgument,
    /// The deadline expired before the operation could complete (`4`, HTTP `504`).
    DeadlineExceeded,
    /// Some requested entity was not found (`5`, HTTP `404`).
    NotFound,
    /// The entity that a client attempted to create already exists (`6`, HTTP `409`).
    AlreadyExists,
    /// The caller does not have permission to execute the specified operation (`7`, HTTP `403`).
    PermissionDenied,
    /// Some resource has been exhausted, such as a per-user quota or message size limit (`8`, HTTP `429`).
    ResourceExhausted,
    /// The operation was rejected because the system is not in a required state (`9`, HTTP `400`).
    FailedPrecondition,
    /// The operation was aborted, typically due to a concurrency issue (`10`, HTTP `409`).
    Aborted,
    /// The operation was attempted past the valid range (`11`, HTTP `400`).
    OutOfRange,
    /// The operation is not implemented or not supported/enabled (`12`, HTTP `501`).
    Unimplemented,
    /// Internal invariants were broken (`13`, HTTP `500`).
    Internal,
    /// The service is currently unavailable (`14`, HTTP `503`).
    Unavailable,
    /// Unrecoverable data loss or corruption (`15`, HTTP `500`).
    DataLoss,
    /// The request does not have valid authentication credentials (`16`, HTTP `401`).
    Unauthenticated,
}

impl RpcErrorCode {
    /// All 16 canonical [`RpcErrorCode`] variants in wire-number order (`1..=16`).
    pub const ALL: [RpcErrorCode; 16] = [
        RpcErrorCode::Cancelled,
        RpcErrorCode::Unknown,
        RpcErrorCode::InvalidArgument,
        RpcErrorCode::DeadlineExceeded,
        RpcErrorCode::NotFound,
        RpcErrorCode::AlreadyExists,
        RpcErrorCode::PermissionDenied,
        RpcErrorCode::ResourceExhausted,
        RpcErrorCode::FailedPrecondition,
        RpcErrorCode::Aborted,
        RpcErrorCode::OutOfRange,
        RpcErrorCode::Unimplemented,
        RpcErrorCode::Internal,
        RpcErrorCode::Unavailable,
        RpcErrorCode::DataLoss,
        RpcErrorCode::Unauthenticated,
    ];

    /// Returns the canonical `snake_case` string identifier (e.g. `"not_found"`).
    pub const fn as_str(&self) -> &'static str {
        match self {
            RpcErrorCode::Cancelled => "cancelled",
            RpcErrorCode::Unknown => "unknown",
            RpcErrorCode::InvalidArgument => "invalid_argument",
            RpcErrorCode::DeadlineExceeded => "deadline_exceeded",
            RpcErrorCode::NotFound => "not_found",
            RpcErrorCode::AlreadyExists => "already_exists",
            RpcErrorCode::PermissionDenied => "permission_denied",
            RpcErrorCode::ResourceExhausted => "resource_exhausted",
            RpcErrorCode::FailedPrecondition => "failed_precondition",
            RpcErrorCode::Aborted => "aborted",
            RpcErrorCode::OutOfRange => "out_of_range",
            RpcErrorCode::Unimplemented => "unimplemented",
            RpcErrorCode::Internal => "internal",
            RpcErrorCode::Unavailable => "unavailable",
            RpcErrorCode::DataLoss => "data_loss",
            RpcErrorCode::Unauthenticated => "unauthenticated",
        }
    }

    /// Returns the compact canonical wire integer (`1..=16`).
    pub const fn wire_number(&self) -> u8 {
        match self {
            RpcErrorCode::Cancelled => 1,
            RpcErrorCode::Unknown => 2,
            RpcErrorCode::InvalidArgument => 3,
            RpcErrorCode::DeadlineExceeded => 4,
            RpcErrorCode::NotFound => 5,
            RpcErrorCode::AlreadyExists => 6,
            RpcErrorCode::PermissionDenied => 7,
            RpcErrorCode::ResourceExhausted => 8,
            RpcErrorCode::FailedPrecondition => 9,
            RpcErrorCode::Aborted => 10,
            RpcErrorCode::OutOfRange => 11,
            RpcErrorCode::Unimplemented => 12,
            RpcErrorCode::Internal => 13,
            RpcErrorCode::Unavailable => 14,
            RpcErrorCode::DataLoss => 15,
            RpcErrorCode::Unauthenticated => 16,
        }
    }

    /// Maps this error code to its closest HTTP status code (used for HTTP/1.1
    /// unary responses).
    pub const fn http_status(&self) -> u16 {
        match self {
            RpcErrorCode::Cancelled => 499,
            RpcErrorCode::Unknown => 500,
            RpcErrorCode::InvalidArgument => 400,
            RpcErrorCode::DeadlineExceeded => 504,
            RpcErrorCode::NotFound => 404,
            RpcErrorCode::AlreadyExists => 409,
            RpcErrorCode::PermissionDenied => 403,
            RpcErrorCode::ResourceExhausted => 429,
            RpcErrorCode::FailedPrecondition => 400,
            RpcErrorCode::Aborted => 409,
            RpcErrorCode::OutOfRange => 400,
            RpcErrorCode::Unimplemented => 501,
            RpcErrorCode::Internal => 500,
            RpcErrorCode::Unavailable => 503,
            RpcErrorCode::DataLoss => 500,
            RpcErrorCode::Unauthenticated => 401,
        }
    }

    /// Parses a canonical string code (case-insensitive, e.g. `"not_found"`)
    /// into an [`RpcErrorCode`], or `None` if unrecognized.
    pub fn from_code_str(raw: &str) -> Option<Self> {
        let normalized = raw.trim().to_ascii_lowercase();
        match normalized.as_str() {
            "cancelled" => Some(RpcErrorCode::Cancelled),
            "unknown" => Some(RpcErrorCode::Unknown),
            "invalid_argument" => Some(RpcErrorCode::InvalidArgument),
            "deadline_exceeded" => Some(RpcErrorCode::DeadlineExceeded),
            "not_found" => Some(RpcErrorCode::NotFound),
            "already_exists" => Some(RpcErrorCode::AlreadyExists),
            "permission_denied" => Some(RpcErrorCode::PermissionDenied),
            "resource_exhausted" => Some(RpcErrorCode::ResourceExhausted),
            "failed_precondition" => Some(RpcErrorCode::FailedPrecondition),
            "aborted" => Some(RpcErrorCode::Aborted),
            "out_of_range" => Some(RpcErrorCode::OutOfRange),
            "unimplemented" => Some(RpcErrorCode::Unimplemented),
            "internal" => Some(RpcErrorCode::Internal),
            "unavailable" => Some(RpcErrorCode::Unavailable),
            "data_loss" => Some(RpcErrorCode::DataLoss),
            "unauthenticated" => Some(RpcErrorCode::Unauthenticated),
            _ => None,
        }
    }

    /// Maps a canonical wire integer (`1..=16`) to an [`RpcErrorCode`], or `None`
    /// if outside `1..=16`.
    pub const fn from_wire_number(num: i64) -> Option<Self> {
        match num {
            1 => Some(RpcErrorCode::Cancelled),
            2 => Some(RpcErrorCode::Unknown),
            3 => Some(RpcErrorCode::InvalidArgument),
            4 => Some(RpcErrorCode::DeadlineExceeded),
            5 => Some(RpcErrorCode::NotFound),
            6 => Some(RpcErrorCode::AlreadyExists),
            7 => Some(RpcErrorCode::PermissionDenied),
            8 => Some(RpcErrorCode::ResourceExhausted),
            9 => Some(RpcErrorCode::FailedPrecondition),
            10 => Some(RpcErrorCode::Aborted),
            11 => Some(RpcErrorCode::OutOfRange),
            12 => Some(RpcErrorCode::Unimplemented),
            13 => Some(RpcErrorCode::Internal),
            14 => Some(RpcErrorCode::Unavailable),
            15 => Some(RpcErrorCode::DataLoss),
            16 => Some(RpcErrorCode::Unauthenticated),
            _ => None,
        }
    }

    /// Maps a non-2xx HTTP status code (e.g. from an HTTP/1.1 service or proxy)
    /// to an [`RpcErrorCode`].
    pub const fn from_http_status(http_status: u16) -> Self {
        match http_status {
            400 | 422 => RpcErrorCode::InvalidArgument,
            401 => RpcErrorCode::Unauthenticated,
            403 => RpcErrorCode::PermissionDenied,
            404 => RpcErrorCode::NotFound,
            408 | 504 => RpcErrorCode::DeadlineExceeded,
            409 => RpcErrorCode::AlreadyExists,
            412 => RpcErrorCode::FailedPrecondition,
            416 => RpcErrorCode::OutOfRange,
            429 => RpcErrorCode::ResourceExhausted,
            499 => RpcErrorCode::Cancelled,
            501 => RpcErrorCode::Unimplemented,
            502 | 503 => RpcErrorCode::Unavailable,
            400..=499 => RpcErrorCode::FailedPrecondition,
            _ => RpcErrorCode::Internal,
        }
    }
}

impl std::fmt::Display for RpcErrorCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Serialized error detail entry attached to an [`RpcError`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackedErrorDetail {
    /// Stable cross-language Skir type identifier, e.g.
    /// `"record:errors.skir:QuotaFailure"` or `"primitive:string"`.
    pub type_id: String,
    /// Encoded payload bytes of the detail value (UTF-8 dense JSON or Skir binary).
    pub payload: Vec<u8>,
}

/// Structured error returned by SkirRPC method handlers on the server and
/// surfaced to callers on the client.
///
/// Supports all 16 canonical [`RpcErrorCode`] status codes, response/trailing
/// [`Headers`], and zero or more typed Skir detail payloads via
/// [`with_detail`][Self::with_detail], [`get_detail`][Self::get_detail], and
/// [`get_details`][Self::get_details].
#[derive(Debug, Clone, thiserror::Error)]
#[error("rpc error ({code}): {message}")]
pub struct RpcError {
    /// Canonical SkirRPC error status code.
    pub code: RpcErrorCode,
    /// Associated HTTP status code (e.g. `404`, `500`, or `0` for legacy
    /// `ServiceClient` network failures).
    pub status_code: u16,
    /// Human-readable description of the error.
    pub message: String,
    /// Response headers or trailing metadata attached to this error.
    pub headers: Headers,
    details: Vec<PackedErrorDetail>,
}

impl RpcError {
    /// Creates a new [`RpcError`] with the given canonical `code` and `message`.
    ///
    /// Initializes `status_code` to `code.http_status()`.
    pub fn new(code: RpcErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            status_code: code.http_status(),
            message: message.into(),
            headers: Headers::new(),
            details: Vec::new(),
        }
    }

    /// Creates a new [`RpcError`] whose message defaults to `code.as_str()`.
    pub fn from_code(code: RpcErrorCode) -> Self {
        Self::new(code, code.as_str())
    }

    /// Replaces the [`Headers`] attached to this error and returns `self`.
    pub fn with_headers(mut self, headers: impl Into<Headers>) -> Self {
        self.headers = headers.into();
        self
    }

    /// Overrides the numeric HTTP `status_code` on this error and returns `self`.
    pub fn with_status_code(mut self, status_code: u16) -> Self {
        self.status_code = status_code;
        self
    }

    /// Attaches a typed Skir detail payload to this error and returns `self`.
    ///
    /// Details are serialized as compact UTF-8 dense JSON for cross-language
    /// wire compatibility across `skir-rpc` implementations.
    pub fn with_detail<T: 'static>(mut self, serializer: &Serializer<T>, value: &T) -> Self {
        let type_id = get_serializer_type_id(serializer);
        let payload = serializer.to_json(value, JsonFlavor::Dense).into_bytes();
        self.details.push(PackedErrorDetail { type_id, payload });
        self
    }

    /// Decodes the first attached detail matching `serializer`, or `None` if no
    /// matching detail is attached (or if decoding fails).
    pub fn get_detail<T: 'static>(&self, serializer: &Serializer<T>) -> Option<T> {
        let target_id = get_serializer_type_id(serializer);
        for entry in &self.details {
            if entry.type_id == target_id {
                if let Ok(val) = serializer.from_bytes(&entry.payload, UnrecognizedValues::Keep) {
                    return Some(val);
                }
            }
        }
        None
    }

    /// Decodes all attached details matching `serializer`.
    pub fn get_details<T: 'static>(&self, serializer: &Serializer<T>) -> Vec<T> {
        let target_id = get_serializer_type_id(serializer);
        let mut out = Vec::new();
        for entry in &self.details {
            if entry.type_id == target_id {
                if let Ok(val) = serializer.from_bytes(&entry.payload, UnrecognizedValues::Keep) {
                    out.push(val);
                }
            }
        }
        out
    }

    /// Returns the raw [`PackedErrorDetail`] list attached to this error.
    pub fn packed_details(&self) -> &[PackedErrorDetail] {
        &self.details
    }

    /// Replaces the raw [`PackedErrorDetail`] list on this error and returns `self`.
    pub fn with_packed_details(mut self, details: Vec<PackedErrorDetail>) -> Self {
        self.details = details;
        self
    }
}

/// Computes the deterministic cross-language Skir type identifier for `serializer`
/// (e.g. `"record:errors.skir:QuotaFailure"`, `"primitive:string"`,
/// `"array:{\"item\":{\"kind\":\"primitive\",\"value\":\"int32\"}}"`).
pub fn get_serializer_type_id<T: 'static>(serializer: &Serializer<T>) -> String {
    let json_str = serializer.type_descriptor().as_json();
    let Ok(root) = serde_json::from_str::<serde_json::Value>(&json_str) else {
        return "unknown".to_owned();
    };
    let Some(sig) = root.get("type").and_then(|v| v.as_object()) else {
        return "unknown".to_owned();
    };
    let Some(kind) = sig.get("kind").and_then(|v| v.as_str()) else {
        return "unknown".to_owned();
    };
    let Some(val) = sig.get("value") else {
        return "unknown".to_owned();
    };
    if let Some(val_str) = val.as_str() {
        format!("{kind}:{val_str}")
    } else {
        let compact = serde_json::to_string(val).unwrap_or_default();
        format!("{kind}:{compact}")
    }
}
