// swift-tools-version: 6.4
// SPDX-License-Identifier: MPL-2.0
// HearthsoundKit: models, transport, APIs, playback, screens and design for the app.
import PackageDescription

let package = Package(
    name: "HearthsoundKit",
    defaultLocalization: "en",
    platforms: [.iOS(.v27), .macOS(.v27), .tvOS(.v27), .watchOS(.v27)],
    products: [
        .library(
            name: "HearthsoundKit",
            targets: [
                "HSModel", "HSTransport", "HSNativeAPI", "HSRestAPI", "HSEvents", "HSStore", "HSPlayback",
                "HSScreens", "HSCarModel", "HSAudioEngine", "HSSystem", "HSDesign", "HSUI",
            ]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator", exact: "1.14.4"),
        .package(url: "https://github.com/apple/swift-openapi-runtime", exact: "1.13.4"),
        .package(url: "https://github.com/apple/swift-http-types", exact: "1.9.0"),
        .package(url: "https://github.com/groue/GRDB.swift", exact: "7.12.1"),
    ],
    targets: [
        .target(name: "HSModel"),
        .target(name: "HSTransport", dependencies: ["HSModel"]),
        .target(
            name: "HSNativeAPI",
            dependencies: [
                "HSModel", "HSTransport",
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
        ),
        .target(name: "HSRestAPI", dependencies: ["HSModel", "HSTransport"]),
        .target(name: "HSEvents", dependencies: ["HSModel", "HSTransport"]),
        .target(
            name: "HSStore",
            dependencies: [
                "HSModel", "HSTransport",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .target(
            name: "HSPlayback",
            dependencies: ["HSModel", "HSTransport", "HSEvents", "HSStore", "HSRestAPI", "HSNativeAPI"],
            swiftSettings: [.define("ON_DEMAND")]
        ),
        .target(
            name: "HSScreens",
            dependencies: [
                "HSModel", "HSTransport", "HSStore", "HSEvents", "HSRestAPI", "HSNativeAPI", "HSPlayback",
            ]
        ),
        .target(
            name: "HSCarModel",
            dependencies: ["HSModel", "HSPlayback", "HSScreens", "HSStore"]
        ),
        .target(name: "HSAudioEngine", dependencies: ["HSModel", "HSPlayback", "HSTransport"]),
        .target(name: "HSSystem", dependencies: ["HSModel", "HSPlayback", "HSStore"]),
        .target(name: "HSDesign", resources: [.process("Resources")]),
        .target(
            name: "HSUI",
            dependencies: ["HSModel", "HSPlayback", "HSScreens", "HSCarModel", "HSDesign"],
            resources: [.process("Resources")]
        ),

        .target(
            name: "HSPreviews",
            dependencies: [
                "HSDesign", "HSEvents", "HSModel", "HSPlayback", "HSScreens", "HSStore", "HSTransport", "HSUI",
                "HSTestSupport",
            ],
            path: "Previews"
        ),
        .target(
            name: "HSTestSupport",
            dependencies: ["HSModel", "HSPlayback", "HSTransport", "HSStore"],
            path: "Tests/HSTestSupport"
        ),
        .testTarget(name: "HSModelTests", dependencies: ["HSModel"]),
        .testTarget(name: "HSTransportTests", dependencies: ["HSTransport", "HSModel", "HSTestSupport"]),
        .testTarget(
            name: "HSNativeAPITests",
            dependencies: ["HSModel", "HSNativeAPI", "HSTransport", "HSTestSupport"]
        ),
        .testTarget(
            name: "HSRestAPITests",
            dependencies: ["HSRestAPI", "HSTransport", "HSModel", "HSTestSupport"]
        ),
        .testTarget(
            name: "HSEventsTests",
            dependencies: ["HSEvents", "HSTransport", "HSModel", "HSTestSupport"]
        ),
        .testTarget(
            name: "HSStoreTests",
            dependencies: [
                "HSStore", "HSModel", "HSTransport", "HSTestSupport",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(
            name: "HSPlaybackTests",
            dependencies: [
                "HSPlayback", "HSNativeAPI", "HSModel", "HSRestAPI", "HSEvents", "HSTransport", "HSStore",
                "HSTestSupport",
            ]
        ),
        .testTarget(
            name: "HSScreensTests",
            dependencies: [
                "HSScreens", "HSPlayback", "HSModel", "HSNativeAPI", "HSRestAPI", "HSEvents", "HSTransport",
                "HSStore", "HSTestSupport",
            ]
        ),
        .testTarget(
            name: "HSCarModelTests",
            dependencies: [
                "HSCarModel", "HSModel", "HSPlayback", "HSScreens", "HSStore", "HSTestSupport",
            ]
        ),
        .testTarget(
            name: "HSAudioEngineTests",
            dependencies: ["HSAudioEngine", "HSPlayback", "HSModel", "HSTransport", "HSTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "HSContractTests",
            dependencies: ["HSModel", "HSTransport", "HSNativeAPI", "HSRestAPI", "HSEvents", "HSPlayback"]
        ),
    ]
)
