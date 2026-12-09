// swift-tools-version: 5.9
import PackageDescription

var targets: [Target] = [
  .target(
    name: "SkirRpc",
    dependencies: [
      .product(name: "SkirClient", package: "swift"),
      .product(name: "NIOCore", package: "swift-nio"),
      .product(name: "NIOPosix", package: "swift-nio"),
      .product(name: "NIOHTTP1", package: "swift-nio"),
      .product(name: "NIOTLS", package: "swift-nio"),
      .product(name: "NIOFoundationCompat", package: "swift-nio"),
      .product(name: "NIOHTTP2", package: "swift-nio-http2"),
      .product(name: "NIOHPACK", package: "swift-nio-http2"),
      .product(name: "NIOSSL", package: "swift-nio-ssl"),
      .target(name: "CSkirZlib", condition: .when(platforms: [.linux])),
    ],
    path: "Sources/SkirRpc"
  ),
  .testTarget(
    name: "SkirRpcTests",
    dependencies: [
      "SkirRpc",
      .product(name: "SkirClient", package: "swift"),
    ],
    path: "Tests/SkirRpcTests"
  ),
]

#if os(Linux)
  targets.append(
    .systemLibrary(
      name: "CSkirZlib",
      path: "Sources/CSkirZlib",
      pkgConfig: "zlib",
      providers: [.apt(["zlib1g-dev"])]
    )
  )
#else
  targets.append(
    .systemLibrary(
      name: "CSkirZlib",
      path: "Sources/CSkirZlib"
    )
  )
#endif

let package = Package(
  name: "SkirRpc",
  platforms: [
    .macOS(.v12),
    .iOS(.v15),
    .watchOS(.v8),
    .tvOS(.v15),
  ],
  products: [
    .library(
      name: "SkirRpc",
      targets: ["SkirRpc"]
    )
  ],
  dependencies: [
    .package(path: "../swift"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.70.0"),
    .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.34.0"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
  ],
  targets: targets
)
