// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "SwiftFulcrum",
    platforms: [
        .macOS("27.3"),
        .iOS("27.3"),
        .watchOS("27.3"),
        .tvOS("27.3"),
        .visionOS("27.3")
    ],
    products: [
        .library(
            name: "SwiftFulcrum",
            targets: ["SwiftFulcrum"]),
    ],
    dependencies: [
        .package(url: "https://github.com/58opals/OpalDiagnostics.git", revision: "4b7fd12e2e1b7c7f4a558b87158015acb341103e")
    ],
    targets: [
        .target(
            name: "SwiftFulcrum",
            dependencies: [
                .product(name: "OpalDiagnostics", package: "OpalDiagnostics")
            ],
            resources: [
                .process("Network/WebSocket/servers.mainnet.json"),
                .process("Network/WebSocket/servers.testnet.json"),
                .process("Network/WebSocket/servers.chipnet.json")
            ]
        ),
        .target(
            name: "SwiftFulcrumTestSupport",
            dependencies: ["SwiftFulcrum"],
            path: "Tests/SwiftFulcrumTestSupport"
        ),
        .testTarget(
            name: "SwiftFulcrumLocalTests",
            dependencies: [
                "SwiftFulcrum",
                "SwiftFulcrumTestSupport",
                .product(name: "OpalDiagnostics", package: "OpalDiagnostics")
            ],
            path: "Tests/SwiftFulcrumLocalTests"
        ),
        .testTarget(
            name: "SwiftFulcrumNetworkTests",
            dependencies: ["SwiftFulcrum", "SwiftFulcrumTestSupport"],
            path: "Tests/SwiftFulcrumNetworkTests"
        )
    ]
)
