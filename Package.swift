// swift-tools-version:6.2.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

// MARK: - Examples
//
// Compiled with the package so that the code in docs/ cannot drift:
// scripts/weave.swift copies the snippet regions of Examples/Snippets
// into docs/*.md. None of these targets is a product.

let snippetTargets = ["QuickStart", "Server", "Client", "Protocol", "Guides"]

let examples: [Target] =
    snippetTargets.map { name in
        .target(
            name: "\(name)Snippets",
            dependencies: ["MCP", .product(name: "Logging", package: "swift-log")],
            path: "Examples/Snippets/\(name)")
    } + [
        .testTarget(
            name: "SnippetTests",
            dependencies: ["MCP"] + snippetTargets.map { .target(name: "\($0)Snippets") },
            path: "Examples/Tests"
        ),
        .executableTarget(
            name: "HelloServer",
            dependencies: ["MCP"],
            path: "Examples/hello-server"
        ),
        .executableTarget(
            name: "HelloClient",
            dependencies: ["MCP", .product(name: "SystemPackage", package: "swift-system")],
            path: "Examples/hello-client"
        ),
        .executableTarget(
            name: "HTTPServerExample",
            dependencies: [
                "MCP",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            path: "Examples/http-server"
        ),
        .executableTarget(
            name: "HTTPClientExample",
            dependencies: ["MCP"],
            path: "Examples/http-client"
        ),
        .executableTarget(
            name: "FoundationModelsExample",
            dependencies: ["MCP"],
            path: "Examples/foundation-models",
            exclude: ["README.md"]
        ),
        .executableTarget(
            name: "MCPAppsExample",
            dependencies: ["MCP"],
            path: "Examples/mcp-apps"
        ),
        .executableTarget(
            name: "TasksExample",
            dependencies: ["MCP"],
            path: "Examples/tasks"
        ),
        .executableTarget(
            name: "ResourcesExample",
            dependencies: ["MCP"],
            path: "Examples/resources"
        ),
    ]

let package = Package(
    name: "mcp-swift-sdk",
    platforms: [
        .macOS("15.0"),
        .macCatalyst("18.0"),
        .iOS("18.0"),
        .watchOS("11.0"),
        .tvOS("18.0"),
        .visionOS("2.0"),
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "MCP",
            targets: ["MCP"]),
        .executable(
            name: "mcp-everything-server",
            targets: ["MCPConformanceServer"]),
        .executable(
            name: "mcp-everything-client",
            targets: ["MCPConformanceClient"]),
        .executable(
            name: "mcp-interop-client",
            targets: ["MCPInteropClient"])
    ],
    traits: [
        .trait(
            name: "HTTPClient",
            description: "Includes HTTPClientTransport, OAuth 2.1 client authorization, and ServerCard.fetch (uses URLSession / FoundationNetworking)."
        ),
        .default(enabledTraits: ["HTTPClient"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-docc-plugin", from: "1.4.0"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"6.0.0"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.0"),
    ],
    targets: [
        .target(
            name: "MCP",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Yams", package: "Yams"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        .target(
            name: "CMCPTestHelpers",
            path: "Tests/CMCPTestHelpers"
        ),
        .testTarget(
            name: "MCPTests",
            dependencies: [
                "MCP",
                "CMCPTestHelpers",
                .product(name: "SystemPackage", package: "swift-system"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .executableTarget(
            name: "MCPConformanceServer",
            dependencies: [
                "MCP",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            path: "conformance/everything-server"
        ),
        .executableTarget(
            name: "MCPConformanceClient",
            dependencies: [
                "MCP",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "conformance/everything-client"
        ),
        .executableTarget(
            name: "MCPInteropClient",
            dependencies: [
                "MCP",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "SystemPackage", package: "swift-system"),
            ],
            path: "interop/swift-client"
        ),
    ] + examples
)
