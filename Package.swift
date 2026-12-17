// swift-tools-version:6.2
import PackageDescription

// The app's updater, macOS only; scripts/appcast.sh writes its feed. Left out of the manifest elsewhere, since SwiftPM
// would still fetch its macOS binary, and fails to unpack it in some Linux containers.
#if os(macOS)
let sparkle: [Package.Dependency] = [
    .package(url: "https://github.com/sparkle-project/Sparkle", .upToNextMinor(from: "2.10.0")),
]
let sparkleProduct: [Target.Dependency] = [.product(name: "Sparkle", package: "Sparkle")]
#else
let sparkle: [Package.Dependency] = []
let sparkleProduct: [Target.Dependency] = []
#endif

let package = Package(
    name: "Proxmacs",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.80.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.30.0"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.35.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.10.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird-websocket.git", from: "2.2.0"),
        .package(url: "https://github.com/facebook/zstd.git", from: "1.5.7"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
        // CryptoKit's API on Linux (macOS uses CryptoKit itself).
        .package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"6.0.0"),
    ] + sparkle,
    targets: [
        .target(
            name: "CShims",
            path: "Sources/CShims",
            linkerSettings: [.linkedLibrary("z"), .linkedLibrary("util", .when(platforms: [.linux]))]
        ),
        .executableTarget(
            name: "Proxmacs",
            dependencies: [
                "CShims",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTLS", package: "hummingbird"),
                .product(name: "HummingbirdWebSocket", package: "hummingbird-websocket"),
                .product(name: "libzstd", package: "zstd"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
                .product(name: "_CryptoExtras", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ] + sparkleProduct,
            path: "Sources/Proxmacs",
            // Served from disk (copied into the .app by scripts/build-app.sh), not via Bundle.module.
            linkerSettings: [.linkedFramework("NetFS", .when(platforms: [.macOS]))]
        ),
        .testTarget(
            name: "ProxmacsTests",
            dependencies: [
                "Proxmacs",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "Tests/ProxmacsTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
