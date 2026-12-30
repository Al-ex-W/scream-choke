// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "scream-choke",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ScreamChokeCore", targets: ["ScreamChokeCore"]),
        .executable(name: "scream-choke", targets: ["ScreamChoke"])
    ],
    targets: [
        .target(
            name: "CBridge",
            path: "Sources/CBridge",
            publicHeadersPath: "include",
            cSettings: [
                .define("ORT_NO_EXCEPTIONS")
            ]
        ),
        .target(
            name: "ScreamChokeCore",
            dependencies: ["CBridge"],
            path: "Sources/ScreamChokeCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "ScreamChoke",
            dependencies: ["ScreamChokeCore"],
            path: "Sources/ScreamChoke",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ScreamChokeTests",
            dependencies: ["ScreamChokeCore", "ScreamChoke"],
            path: "Tests/ScreamChokeTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
