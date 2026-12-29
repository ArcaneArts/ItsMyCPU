// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ItsMyCPU",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ItsMyCPU", targets: ["ItsMyCPU"])
    ],
    targets: [
        .executableTarget(
            name: "ItsMyCPU",
            path: "Sources/ItsMyCPU"
        ),
        .testTarget(
            name: "ItsMyCPUTests",
            dependencies: ["ItsMyCPU"],
            path: "Tests/ItsMyCPUTests"
        )
    ]
)
