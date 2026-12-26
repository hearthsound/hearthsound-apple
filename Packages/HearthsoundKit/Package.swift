// swift-tools-version: 6.4
// SPDX-License-Identifier: MPL-2.0
// HearthsoundKit: models, transport, APIs, playback, screens and design for the app.
import PackageDescription

let package = Package(
    name: "HearthsoundKit",
    platforms: [.iOS(.v27), .macOS(.v27), .tvOS(.v27), .watchOS(.v27)],
    products: [
        .library(
            name: "HearthsoundKit",
            targets: [
                "HSModel", "HSTransport", "HSNativeAPI", "HSRestAPI", "HSEvents", "HSStore", "HSPlayback",
                "HSForms", "HSScreens", "HSCarModel", "HSAudioEngine", "HSSystem", "HSDesign", "HSUI",
            ]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator", exact: "1.14.4"),
        .package(url: "https://github.com/apple/swift-openapi-runtime", exact: "1.13.4"),
        .package(url: "https://github.com/apple/swift-http-types", exact: "1.9.0"),
    ],
    targets: [
        .target(name: "HSModel"),
        .target(name: "HSTransport", dependencies: ["HSModel"]),
        .target(
            name: "HSNativeAPI",
            dependencies: [
                "HSTransport",
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
        ),
        .target(name: "HSRestAPI", dependencies: ["HSTransport"]),
        .target(name: "HSEvents", dependencies: ["HSTransport"]),
        .target(name: "HSStore", dependencies: ["HSModel"]),
        .target(name: "HSPlayback", dependencies: ["HSEvents", "HSStore", "HSRestAPI", "HSNativeAPI"]),
        .target(name: "HSForms"),
        .target(name: "HSScreens", dependencies: ["HSPlayback", "HSForms"]),
        .target(name: "HSCarModel", dependencies: ["HSScreens"]),
        .target(name: "HSAudioEngine", dependencies: ["HSPlayback"]),
        .target(name: "HSSystem", dependencies: ["HSPlayback"]),
        .target(name: "HSDesign", resources: [.process("Resources")]),
        .target(name: "HSUI", dependencies: ["HSScreens", "HSDesign"]),

        .testTarget(name: "HSNativeAPITests", dependencies: ["HSNativeAPI"]),
    ]
)
