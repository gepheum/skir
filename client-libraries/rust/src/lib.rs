// These lints fire on intentional API design choices in this library:
// - `wrong_self_convention`: `from_*` methods on serializer adapters take `&self`
//   because they're instance methods on a stateful adapter, not free constructors.
// - `too_many_arguments`: internal codec functions have many parameters by design.
// - `type_complexity`: some serializer types are inherently verbose.
#![allow(clippy::wrong_self_convention)]
#![allow(clippy::too_many_arguments)]
#![allow(clippy::type_complexity)]

mod depth;
pub mod enum_adapter;
pub mod headers;
pub mod keyed_vec;
pub mod method;
pub mod reflection;
pub mod rpc_error;
pub mod serializer;
pub mod serializers;
pub mod service;
pub mod service_client;
pub mod struct_adapter;
pub mod unrecognized;

// =============================================================================
// Re-exports
// =============================================================================

// headers
pub use headers::Headers;

// keyed_vec
pub use keyed_vec::KeyedVec;
pub use keyed_vec::KeyedVecSpec;

// serializer
pub use serializer::DeserializeError;
pub use serializer::DeserializeOptions;
pub use serializer::JsonFlavor;
pub use serializer::Serializer;
pub use serializer::UnrecognizedValues;

// method
pub use method::AnyMethod;
pub use method::BidiStreamingMethod;
pub use method::Method;
pub use method::RequestStreamingMethod;
pub use method::ResponseStreamingMethod;

// reflection (exposed for tests and runtime inspection)
pub use reflection::TypeDescriptor;

// rpc_error
pub use rpc_error::get_serializer_type_id;
pub use rpc_error::PackedErrorDetail;
pub use rpc_error::RpcError;
pub use rpc_error::RpcErrorCode;

// unrecognized
pub use unrecognized::UnrecognizedFields;
pub use unrecognized::UnrecognizedVariant;

// service
pub use service::HttpErrorCode;
pub use service::MethodErrorInfo;
pub use service::RawResponse;
pub use service::Service;
pub use service::ServiceBuilder;
#[allow(deprecated)]
pub use service::ServiceError;

// service_client
#[allow(deprecated)]
pub use service_client::ServiceClient;
pub use service_client::SimpleCallOptions;
pub use service_client::SimpleRpcClient;
pub use service_client::SimpleRpcClientOptions;

/// Items from the `internal` modules of sub-modules, re-exported as a single
/// top-level `internal` module.
pub mod internal {
    // keyed_vec::internal
    pub use super::keyed_vec::internal::BorrowLookup;
    pub use super::keyed_vec::internal::CopyLookup;
    pub use super::keyed_vec::internal::Lookup;

    // enum_adapter::internal
    pub use super::serializers::internal::option_box_serializer;
    pub use super::serializers::internal::recursive_serializer;

    // struct_adapter::internal
    pub use super::struct_adapter::internal::struct_serializer_from_static;
    pub use super::struct_adapter::internal::StructAdapter;

    // enum_adapter::internal
    pub use super::enum_adapter::internal::enum_serializer_from_static;
    pub use super::enum_adapter::internal::EnumAdapter;
}
