// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NanoFlow",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "NanoFlowCore", targets: ["NanoFlowCore"]),
        .executable(name: "NanoFlow", targets: ["NanoFlow"])
    ],
    targets: [
        // Apache-2.0 Whisper Notes Core ML Swift runtime with native Cohere clean/verbatim prompt support
        // (compiled in Swift 5 mode as required; vendor/nano-runtime stays unmodified for prepare.py)
        .target(
            name: "NanoRuntime",
            path: "Sources/NanoRuntime",
            sources: [
                "Runtime.swift",
                "Sources"
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "NanoFlowCore",
            path: "Sources/NanoFlowCore"
        ),
        .executableTarget(
            name: "NanoFlow",
            dependencies: [
                "NanoFlowCore",
                "NanoRuntime"
            ],
            path: "Sources/NanoFlow"
        ),
        .testTarget(
            name: "NanoFlowTests",
            dependencies: ["NanoFlowCore"],
            path: "Tests/NanoFlowTests"
        )
    ]
)
