// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "skir-swift-example",
    platforms: [
        .macOS(.v13),
    ],
    dependencies: [
        .package(url: "https://github.com/gepheum/skir-swift-client.git", from: "1.0.12"),
        .package(url: "https://github.com/gepheum/skir-swift-rpc.git", from: "0.1.1"),
        .package(url: "https://github.com/vapor/vapor", from: "4.115.0"),
    ],
    targets: [
        // Shared module containing the Skir-generated types and method descriptors.
        .target(
            name: "MyLib",
            dependencies: [
                .product(name: "SkirClient", package: "skir-swift-client"),
            ],
            path: "Sources/skirout"
        ),
        // Shared standalone RpcServer setup used by StandaloneServer and RpcTests.
        .target(
            name: "UserRpcServer",
            dependencies: [
                "MyLib",
                .product(name: "SkirRpc", package: "skir-swift-rpc"),
            ],
            path: "Sources/UserRpcServer"
        ),
        // Showcases how to read and write generated data types.
        .executableTarget(
            name: "Snippets",
            dependencies: ["MyLib"],
            path: "Sources/Snippets"
        ),
        // Starts an embedded HTTP/1.1 SkirRPC Service on Vapor (http://localhost:8787/myapi).
        .executableTarget(
            name: "StartService",
            dependencies: [
                "MyLib",
                .product(name: "Vapor", package: "vapor"),
            ],
            path: "Sources/StartService"
        ),
        // Starts a standalone HTTP/2 + HTTP/1.1 RpcServer on http://127.0.0.1:8787/myapi.
        .executableTarget(
            name: "StandaloneServer",
            dependencies: [
                "UserRpcServer",
                .product(name: "SkirRpc", package: "skir-swift-rpc"),
            ],
            path: "Sources/StandaloneServer"
        ),
        // Zero-dependency HTTP/1.1 unary client (SimpleRpcClient).
        .executableTarget(
            name: "SimpleClient",
            dependencies: ["MyLib"],
            path: "Sources/SimpleClient"
        ),
        // Full-featured HTTP/2 streaming client (StreamingRpcClient).
        .executableTarget(
            name: "StreamingClient",
            dependencies: [
                "MyLib",
                .product(name: "SkirRpc", package: "skir-swift-rpc"),
            ],
            path: "Sources/StreamingClient"
        ),
        // End-to-end tests covering Service, RpcServer, SimpleRpcClient, and StreamingRpcClient.
        .testTarget(
            name: "RpcTests",
            dependencies: [
                "MyLib",
                "UserRpcServer",
                .product(name: "SkirClient", package: "skir-swift-client"),
                .product(name: "SkirRpc", package: "skir-swift-rpc"),
            ],
            path: "Tests/RpcTests"
        ),
    ]
)
