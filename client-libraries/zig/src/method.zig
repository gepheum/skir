const std = @import("std");
const serializer = @import("serializer.zig");

/// Streaming cardinality flags of a SkirRPC method descriptor.
pub const StreamingFlags = struct {
    request_stream: bool,
    response_stream: bool,
};

/// Signature of a unary (non-streaming) SkirRPC method (`Request -> Response`).
///
/// Supported by both `Service` / `SimpleRpcClient` (`skir_client`) and
/// `RpcServer` / `StreamingRpcClient` (`skir_rpc`).
pub fn Method(comptime Request: type, comptime Response: type) type {
    return struct {
        pub const Req = Request;
        pub const Resp = Response;
        pub const request_stream = false;
        pub const response_stream = false;

        /// The method name as declared in the `.skir` file.
        name: []const u8,
        /// The stable numeric identifier of the method.
        number: i32,
        /// The documentation comment from the `.skir` file. May be empty.
        doc: []const u8 = "",
        /// Serializer for request values.
        request_serializer: serializer.Serializer(Request),
        /// Serializer for response values.
        response_serializer: serializer.Serializer(Response),
    };
}

/// Identifies a response-streaming procedure (`Request -> stream Response`).
///
/// Supported by `RpcServer` and `StreamingRpcClient` in `skir_rpc`.
pub fn ResponseStreamingMethod(comptime Request: type, comptime Response: type) type {
    return struct {
        pub const Req = Request;
        pub const Resp = Response;
        pub const request_stream = false;
        pub const response_stream = true;

        /// The method name as declared in the `.skir` file.
        name: []const u8,
        /// The stable numeric identifier of the method.
        number: i32,
        /// The documentation comment from the `.skir` file. May be empty.
        doc: []const u8 = "",
        /// Serializer for request values.
        request_serializer: serializer.Serializer(Request),
        /// Serializer for individual response stream items.
        response_serializer: serializer.Serializer(Response),
    };
}

/// Identifies a request-streaming procedure (`stream Request -> Response`).
///
/// Supported by `RpcServer` and `StreamingRpcClient` in `skir_rpc`.
pub fn RequestStreamingMethod(comptime Request: type, comptime Response: type) type {
    return struct {
        pub const Req = Request;
        pub const Resp = Response;
        pub const request_stream = true;
        pub const response_stream = false;

        /// The method name as declared in the `.skir` file.
        name: []const u8,
        /// The stable numeric identifier of the method.
        number: i32,
        /// The documentation comment from the `.skir` file. May be empty.
        doc: []const u8 = "",
        /// Serializer for individual request stream items.
        request_serializer: serializer.Serializer(Request),
        /// Serializer for response values.
        response_serializer: serializer.Serializer(Response),
    };
}

/// Identifies a bidirectional-streaming procedure (`stream Request -> stream Response`).
///
/// Supported by `RpcServer` and `StreamingRpcClient` in `skir_rpc`.
pub fn BidiStreamingMethod(comptime Request: type, comptime Response: type) type {
    return struct {
        pub const Req = Request;
        pub const Resp = Response;
        pub const request_stream = true;
        pub const response_stream = true;

        /// The method name as declared in the `.skir` file.
        name: []const u8,
        /// The stable numeric identifier of the method.
        number: i32,
        /// The documentation comment from the `.skir` file. May be empty.
        doc: []const u8 = "",
        /// Serializer for individual request stream items.
        request_serializer: serializer.Serializer(Request),
        /// Serializer for individual response stream items.
        response_serializer: serializer.Serializer(Response),
    };
}

/// Type-erased runtime view of any unary or streaming SkirRPC method descriptor.
///
/// Passed to dynamic header providers, server call contexts, and interceptors.
pub const AnyMethod = struct {
    name: []const u8,
    number: i32,
    doc: []const u8 = "",
    request_stream: bool = false,
    response_stream: bool = false,

    /// Constructs an `AnyMethod` from any typed method descriptor value.
    pub fn from(method: anytype) AnyMethod {
        const M = @TypeOf(method);
        comptime {
            if (!isMethodType(M)) {
                @compileError("Expected a SkirRPC method descriptor (Method, ResponseStreamingMethod, RequestStreamingMethod, or BidiStreamingMethod)");
            }
        }
        const flags = comptime methodStreamingFlags(M);
        return .{
            .name = method.name,
            .number = method.number,
            .doc = method.doc,
            .request_stream = flags.request_stream,
            .response_stream = flags.response_stream,
        };
    }
};

/// Returns `true` at comptime if `T` is one of the 4 SkirRPC method descriptor types.
pub fn isMethodType(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct") return false;
    return @hasDecl(T, "Req") and
        @hasDecl(T, "Resp") and
        @hasField(T, "name") and
        @hasField(T, "number") and
        @hasField(T, "doc") and
        @hasField(T, "request_serializer") and
        @hasField(T, "response_serializer");
}

/// Returns the `(request_stream, response_stream)` flags for a method descriptor type `M` at comptime.
pub fn methodStreamingFlags(comptime M: type) StreamingFlags {
    comptime {
        if (!isMethodType(M)) {
            @compileError("Expected a SkirRPC method descriptor type");
        }
    }
    const req_s: bool = if (@hasDecl(M, "request_stream")) M.request_stream else false;
    const resp_s: bool = if (@hasDecl(M, "response_stream")) M.response_stream else false;
    return .{
        .request_stream = req_s,
        .response_stream = resp_s,
    };
}

test "method descriptor types and comptime traits" {
    const serializers = @import("serializers.zig");
    const Unary = Method(i32, []const u8);
    const ServerStream = ResponseStreamingMethod(i32, []const u8);
    const ClientStream = RequestStreamingMethod(i32, []const u8);
    const Bidi = BidiStreamingMethod(i32, []const u8);

    try std.testing.expect(comptime isMethodType(Unary));
    try std.testing.expect(comptime isMethodType(ServerStream));
    try std.testing.expect(comptime isMethodType(ClientStream));
    try std.testing.expect(comptime isMethodType(Bidi));
    try std.testing.expect(comptime !isMethodType(i32));
    try std.testing.expect(comptime !isMethodType(struct { x: i32 }));

    try std.testing.expectEqual(StreamingFlags{ .request_stream = false, .response_stream = false }, comptime methodStreamingFlags(Unary));
    try std.testing.expectEqual(StreamingFlags{ .request_stream = false, .response_stream = true }, comptime methodStreamingFlags(ServerStream));
    try std.testing.expectEqual(StreamingFlags{ .request_stream = true, .response_stream = false }, comptime methodStreamingFlags(ClientStream));
    try std.testing.expectEqual(StreamingFlags{ .request_stream = true, .response_stream = true }, comptime methodStreamingFlags(Bidi));

    const m: Bidi = .{
        .name = "Chat",
        .number = 42,
        .doc = "Full duplex chat",
        .request_serializer = serializers.int32Serializer(),
        .response_serializer = serializers.stringSerializer(),
    };
    const erased = AnyMethod.from(m);
    try std.testing.expectEqualStrings("Chat", erased.name);
    try std.testing.expectEqual(@as(i32, 42), erased.number);
    try std.testing.expectEqualStrings("Full duplex chat", erased.doc);
    try std.testing.expect(erased.request_stream);
    try std.testing.expect(erased.response_stream);
}
