use super::serializer::Serializer;

/// Common metadata shared by unary and streaming RPC procedure descriptors.
///
/// Implemented by [`Method`], [`ResponseStreamingMethod`],
/// [`RequestStreamingMethod`], and [`BidiStreamingMethod`].
pub trait AnyMethod: Send + Sync {
    /// Name of the procedure as specified in the `.skir` file.
    fn name(&self) -> &str;

    /// A number which uniquely identifies this procedure.
    fn number(&self) -> i64;

    /// Documentation for this procedure, specified as doc comments in the
    /// `.skir` file. May be empty.
    fn doc(&self) -> &str;

    /// Returns `true` if the client sends a stream of request messages.
    fn request_stream(&self) -> bool;

    /// Returns `true` if the server sends a stream of response messages.
    fn response_stream(&self) -> bool;

    /// Returns the self-describing JSON [`TypeDescriptor`][super::TypeDescriptor]
    /// of the request message type.
    fn request_type_descriptor_json(&self) -> String;

    /// Returns the self-describing JSON [`TypeDescriptor`][super::TypeDescriptor]
    /// of the response message type.
    fn response_type_descriptor_json(&self) -> String;
}

/// Identifies a non-streaming (unary) procedure (`Request -> Response`) on both
/// the client side and the server side.
#[derive(Debug)]
pub struct Method<Request: 'static, Response: 'static> {
    /// Name of the procedure as specified in the `.skir` file.
    pub name: String,
    /// A number which uniquely identifies this procedure.
    pub number: i64,
    /// Serializer of request objects.
    pub request_serializer: Serializer<Request>,
    /// Serializer of response objects.
    pub response_serializer: Serializer<Response>,
    /// Documentation for this procedure, specified as doc comments in the
    /// `.skir` file. May be empty.
    pub doc: String,
}

impl<Request: 'static, Response: 'static> Method<Request, Response> {
    /// Creates a new unary [`Method`] descriptor.
    pub fn new(
        name: impl Into<String>,
        number: i64,
        request_serializer: Serializer<Request>,
        response_serializer: Serializer<Response>,
        doc: impl Into<String>,
    ) -> Self {
        Self {
            name: name.into(),
            number,
            request_serializer,
            response_serializer,
            doc: doc.into(),
        }
    }

    /// Always returns `false` for unary procedures.
    pub const fn request_stream(&self) -> bool {
        false
    }

    /// Always returns `false` for unary procedures.
    pub const fn response_stream(&self) -> bool {
        false
    }
}

impl<Request: 'static, Response: 'static> Clone for Method<Request, Response> {
    fn clone(&self) -> Self {
        Self {
            name: self.name.clone(),
            number: self.number,
            request_serializer: self.request_serializer.clone(),
            response_serializer: self.response_serializer.clone(),
            doc: self.doc.clone(),
        }
    }
}

impl<Request: 'static, Response: 'static> AnyMethod for Method<Request, Response> {
    fn name(&self) -> &str {
        &self.name
    }

    fn number(&self) -> i64 {
        self.number
    }

    fn doc(&self) -> &str {
        &self.doc
    }

    fn request_stream(&self) -> bool {
        false
    }

    fn response_stream(&self) -> bool {
        false
    }

    fn request_type_descriptor_json(&self) -> String {
        self.request_serializer.type_descriptor().as_json()
    }

    fn response_type_descriptor_json(&self) -> String {
        self.response_serializer.type_descriptor().as_json()
    }
}

/// Identifies a response-streaming procedure (`Request -> stream Response`).
///
/// Supported by SkirRPC (`skir-rpc`).
#[derive(Debug)]
pub struct ResponseStreamingMethod<Request: 'static, Response: 'static> {
    /// Name of the procedure as specified in the `.skir` file.
    pub name: String,
    /// A number which uniquely identifies this procedure.
    pub number: i64,
    /// Serializer of request objects.
    pub request_serializer: Serializer<Request>,
    /// Serializer of individual response stream items.
    pub response_serializer: Serializer<Response>,
    /// Documentation for this procedure, specified as doc comments in the
    /// `.skir` file. May be empty.
    pub doc: String,
}

impl<Request: 'static, Response: 'static> ResponseStreamingMethod<Request, Response> {
    /// Creates a new [`ResponseStreamingMethod`] descriptor.
    pub fn new(
        name: impl Into<String>,
        number: i64,
        request_serializer: Serializer<Request>,
        response_serializer: Serializer<Response>,
        doc: impl Into<String>,
    ) -> Self {
        Self {
            name: name.into(),
            number,
            request_serializer,
            response_serializer,
            doc: doc.into(),
        }
    }

    /// Always returns `false` for response-streaming procedures.
    pub const fn request_stream(&self) -> bool {
        false
    }

    /// Always returns `true` for response-streaming procedures.
    pub const fn response_stream(&self) -> bool {
        true
    }
}

impl<Request: 'static, Response: 'static> Clone for ResponseStreamingMethod<Request, Response> {
    fn clone(&self) -> Self {
        Self {
            name: self.name.clone(),
            number: self.number,
            request_serializer: self.request_serializer.clone(),
            response_serializer: self.response_serializer.clone(),
            doc: self.doc.clone(),
        }
    }
}

impl<Request: 'static, Response: 'static> AnyMethod for ResponseStreamingMethod<Request, Response> {
    fn name(&self) -> &str {
        &self.name
    }

    fn number(&self) -> i64 {
        self.number
    }

    fn doc(&self) -> &str {
        &self.doc
    }

    fn request_stream(&self) -> bool {
        false
    }

    fn response_stream(&self) -> bool {
        true
    }

    fn request_type_descriptor_json(&self) -> String {
        self.request_serializer.type_descriptor().as_json()
    }

    fn response_type_descriptor_json(&self) -> String {
        self.response_serializer.type_descriptor().as_json()
    }
}

/// Identifies a request-streaming procedure (`stream Request -> Response`).
///
/// Supported by SkirRPC (`skir-rpc`).
#[derive(Debug)]
pub struct RequestStreamingMethod<Request: 'static, Response: 'static> {
    /// Name of the procedure as specified in the `.skir` file.
    pub name: String,
    /// A number which uniquely identifies this procedure.
    pub number: i64,
    /// Serializer of individual request stream items.
    pub request_serializer: Serializer<Request>,
    /// Serializer of response objects.
    pub response_serializer: Serializer<Response>,
    /// Documentation for this procedure, specified as doc comments in the
    /// `.skir` file. May be empty.
    pub doc: String,
}

impl<Request: 'static, Response: 'static> RequestStreamingMethod<Request, Response> {
    /// Creates a new [`RequestStreamingMethod`] descriptor.
    pub fn new(
        name: impl Into<String>,
        number: i64,
        request_serializer: Serializer<Request>,
        response_serializer: Serializer<Response>,
        doc: impl Into<String>,
    ) -> Self {
        Self {
            name: name.into(),
            number,
            request_serializer,
            response_serializer,
            doc: doc.into(),
        }
    }

    /// Always returns `true` for request-streaming procedures.
    pub const fn request_stream(&self) -> bool {
        true
    }

    /// Always returns `false` for request-streaming procedures.
    pub const fn response_stream(&self) -> bool {
        false
    }
}

impl<Request: 'static, Response: 'static> Clone for RequestStreamingMethod<Request, Response> {
    fn clone(&self) -> Self {
        Self {
            name: self.name.clone(),
            number: self.number,
            request_serializer: self.request_serializer.clone(),
            response_serializer: self.response_serializer.clone(),
            doc: self.doc.clone(),
        }
    }
}

impl<Request: 'static, Response: 'static> AnyMethod for RequestStreamingMethod<Request, Response> {
    fn name(&self) -> &str {
        &self.name
    }

    fn number(&self) -> i64 {
        self.number
    }

    fn doc(&self) -> &str {
        &self.doc
    }

    fn request_stream(&self) -> bool {
        true
    }

    fn response_stream(&self) -> bool {
        false
    }

    fn request_type_descriptor_json(&self) -> String {
        self.request_serializer.type_descriptor().as_json()
    }

    fn response_type_descriptor_json(&self) -> String {
        self.response_serializer.type_descriptor().as_json()
    }
}

/// Identifies a bidirectional-streaming procedure (`stream Request -> stream Response`).
///
/// Supported by SkirRPC (`skir-rpc`).
#[derive(Debug)]
pub struct BidiStreamingMethod<Request: 'static, Response: 'static> {
    /// Name of the procedure as specified in the `.skir` file.
    pub name: String,
    /// A number which uniquely identifies this procedure.
    pub number: i64,
    /// Serializer of individual request stream items.
    pub request_serializer: Serializer<Request>,
    /// Serializer of individual response stream items.
    pub response_serializer: Serializer<Response>,
    /// Documentation for this procedure, specified as doc comments in the
    /// `.skir` file. May be empty.
    pub doc: String,
}

impl<Request: 'static, Response: 'static> BidiStreamingMethod<Request, Response> {
    /// Creates a new [`BidiStreamingMethod`] descriptor.
    pub fn new(
        name: impl Into<String>,
        number: i64,
        request_serializer: Serializer<Request>,
        response_serializer: Serializer<Response>,
        doc: impl Into<String>,
    ) -> Self {
        Self {
            name: name.into(),
            number,
            request_serializer,
            response_serializer,
            doc: doc.into(),
        }
    }

    /// Always returns `true` for bidirectional-streaming procedures.
    pub const fn request_stream(&self) -> bool {
        true
    }

    /// Always returns `true` for bidirectional-streaming procedures.
    pub const fn response_stream(&self) -> bool {
        true
    }
}

impl<Request: 'static, Response: 'static> Clone for BidiStreamingMethod<Request, Response> {
    fn clone(&self) -> Self {
        Self {
            name: self.name.clone(),
            number: self.number,
            request_serializer: self.request_serializer.clone(),
            response_serializer: self.response_serializer.clone(),
            doc: self.doc.clone(),
        }
    }
}

impl<Request: 'static, Response: 'static> AnyMethod for BidiStreamingMethod<Request, Response> {
    fn name(&self) -> &str {
        &self.name
    }

    fn number(&self) -> i64 {
        self.number
    }

    fn doc(&self) -> &str {
        &self.doc
    }

    fn request_stream(&self) -> bool {
        true
    }

    fn response_stream(&self) -> bool {
        true
    }

    fn request_type_descriptor_json(&self) -> String {
        self.request_serializer.type_descriptor().as_json()
    }

    fn response_type_descriptor_json(&self) -> String {
        self.response_serializer.type_descriptor().as_json()
    }
}
