const core = @import("serializer.zig");
const enum_adapter = @import("enum_adapter.zig");
const headers = @import("headers.zig");
const keyed_array = @import("keyed_array.zig");
const method = @import("method.zig");
const recursive = @import("recursive.zig");
const rpc_error = @import("rpc_error.zig");
const serializers = @import("serializers.zig");
const service = @import("service.zig");
const service_client = @import("service_client.zig");
const simple_rpc_client = @import("simple_rpc_client.zig");
const struct_adapter = @import("struct_adapter.zig");
const timestamp = @import("timestamp.zig");
const type_descriptor = @import("type_descriptor.zig");
const unrecognized = @import("unrecognized.zig");

/// Runtime entry-point module used by generated Zig code.
///
/// Import this module to access serializers, method descriptors, `Headers`,
/// `RpcError` / `RpcErrorCode`, embedded HTTP/1.1 `Service`, `SimpleRpcClient`,
/// and schema `TypeDescriptor` helpers from one place.

// Core runtime types & method descriptors
pub const AnyMethod = method.AnyMethod;
pub const BidiStreamingMethod = method.BidiStreamingMethod;
pub const KeyedArray = keyed_array.KeyedArray;
pub const Method = method.Method;
pub const Recursive = recursive.Recursive;
pub const RequestStreamingMethod = method.RequestStreamingMethod;
pub const ResponseStreamingMethod = method.ResponseStreamingMethod;
pub const SerializeFormat = core.SerializeFormat;
pub const Serializer = core.Serializer;
pub const StreamingFlags = method.StreamingFlags;
pub const Timestamp = timestamp.Timestamp;
pub const isMethodType = method.isMethodType;
pub const methodStreamingFlags = method.methodStreamingFlags;
pub const _UnrecognizedFields = unrecognized.UnrecognizedFields;
pub const _UnrecognizedVariant = unrecognized.UnrecognizedVariant;

// Serializer factories
pub const arraySerializer = serializers.arraySerializer;
pub const boolSerializer = serializers.boolSerializer;
pub const bytesSerializer = serializers.bytesSerializer;
pub const float32Serializer = serializers.float32Serializer;
pub const float64Serializer = serializers.float64Serializer;
pub const hash64Serializer = serializers.hash64Serializer;
pub const int32Serializer = serializers.int32Serializer;
pub const int64Serializer = serializers.int64Serializer;
pub const keyedArraySerializer = serializers.keyedArraySerializer;
pub const optionalSerializer = serializers.optionalSerializer;
pub const pointerSerializer = serializers.pointerSerializer;
pub const recursiveSerializer = serializers.recursiveSerializer;
pub const stringSerializer = serializers.stringSerializer;
pub const timestampSerializer = serializers.timestampSerializer;

// RPC headers, error model, service, and unary clients
pub const CancelToken = simple_rpc_client.CancelToken;
pub const Headers = headers.Headers;
pub const HttpErrorCode = service.HttpErrorCode;
pub const MethodErrorInfo = service.MethodErrorInfo;
pub const MethodResult = service.MethodResult;
pub const OnHeadersCallback = simple_rpc_client.OnHeadersCallback;
pub const PackedErrorDetail = rpc_error.PackedErrorDetail;
pub const RawResponse = service.RawResponse;
pub const RpcError = rpc_error.RpcError;
pub const RpcErrorCode = rpc_error.RpcErrorCode;
pub const RpcResult = rpc_error.RpcResult;
pub const Service = service.Service;
pub const ServiceClient = service_client.ServiceClient;
pub const ServiceError = service.ServiceError;
pub const SimpleRpcClient = simple_rpc_client.SimpleRpcClient;
pub const SimpleRpcClientOptions = simple_rpc_client.SimpleRpcClient.Options;
pub const decodeErrorDetailsBase64 = rpc_error.decodeErrorDetailsBase64;
pub const decodeErrorDetailsWire = rpc_error.decodeErrorDetailsWire;
pub const encodeErrorDetailsBase64 = rpc_error.encodeErrorDetailsBase64;
pub const encodeErrorDetailsWire = rpc_error.encodeErrorDetailsWire;
pub const formatTimeoutHeader = simple_rpc_client.formatTimeoutHeader;
pub const getPercentDecodedQueryFromUrl = service.getPercentDecodedQueryFromUrl;
pub const getSerializerTypeId = rpc_error.getSerializerTypeId;
pub const getTypeDescriptorTypeId = rpc_error.getTypeDescriptorTypeId;
pub const httpStatusText = service.httpStatusText;
pub const percentDecodeQuery = service.percentDecodeQuery;
pub const percentEncodeComponent = simple_rpc_client.percentEncodeComponent;
pub const statusLine = service.statusLine;
pub const studioHtml = service.studioHtml;

// Type descriptors
pub const ArrayDescriptor = type_descriptor.ArrayDescriptor;
pub const EnumConstantVariant = type_descriptor.EnumConstantVariant;
pub const EnumDescriptor = type_descriptor.EnumDescriptor;
pub const EnumVariant = type_descriptor.EnumVariant;
pub const EnumWrapperVariant = type_descriptor.EnumWrapperVariant;
pub const PrimitiveType = type_descriptor.PrimitiveType;
pub const StructDescriptor = type_descriptor.StructDescriptor;
pub const StructField = type_descriptor.StructField;
pub const TypeDescriptor = type_descriptor.TypeDescriptor;
pub const typeDescriptorFromJson = type_descriptor.typeDescriptorFromJson;
pub const typeDescriptorToJson = type_descriptor.typeDescriptorToJson;

// Internal hooks (generated/runtime internals)
pub const _EnumAdapter = enum_adapter.EnumAdapter;
pub const _SerializerVTable = core._SerializerVTable;
pub const _StructAdapter = struct_adapter.StructAdapter;
pub const _enumSerializerFromStatic = enum_adapter._enumSerializerFromStatic;
pub const _serializerFromAdapter = core._serializerFromAdapter;
pub const _structSerializerFromStatic = struct_adapter._structSerializerFromStatic;

// Include tests from all modules so `zig build test` discovers them.
test {
    _ = @import("depth.zig");
    _ = @import("headers.zig");
    _ = @import("keyed_array.zig");
    _ = @import("method.zig");
    _ = @import("rpc_error.zig");
    _ = @import("service.zig");
    _ = @import("service_client.zig");
    _ = @import("simple_rpc_client.zig");
    _ = @import("type_descriptor.zig");
}
