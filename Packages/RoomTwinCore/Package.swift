// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RoomTwinCore",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(
            name: "RoomTwinCore",
            targets: ["RoomTwinCore"]
        ),
        .executable(
            name: "RoomTwinCLI",
            targets: ["RoomTwinCLI"]
        ),
    ],
    targets: [
        .target(
            name: "RoomTwinGeometryCxx",
            path: "Sources/RoomTwinGeometryCxx",
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("include"),
                .unsafeFlags(["-std=gnu++20"]),
            ]
        ),
        .target(
            name: "RoomTwinCore",
            dependencies: ["RoomTwinGeometryCxx"],
            path: "Sources/RoomTwinCore",
            resources: [
                .process("Metal/Resources")
            ],
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .executableTarget(
            name: "RoomTwinCLI",
            dependencies: ["RoomTwinCore"],
            path: "Sources/RoomTwinCLI",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .testTarget(
            name: "RoomTwinCoreTests",
            dependencies: ["RoomTwinCore"],
            path: "Tests/RoomTwinCoreTests",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
    ],
    cxxLanguageStandard: .gnucxx20
)
