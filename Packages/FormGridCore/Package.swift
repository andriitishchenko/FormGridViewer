// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FormGridCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "FormGridCore", targets: ["FormGridCore"]),
        .library(name: "FormGridMedia", targets: ["FormGridMedia"]),
        .library(name: "FormGridAgent", targets: ["FormGridAgent"])
    ],
    targets: [
        .target(name: "FormGridCore"),
        .target(name: "FormGridMedia", dependencies: ["FormGridCore"]),
        .target(name: "FormGridAgent"),
        .testTarget(name: "FormGridCoreTests", dependencies: ["FormGridCore"]),
        .testTarget(name: "FormGridMediaTests", dependencies: ["FormGridMedia"]),
        .testTarget(name: "FormGridAgentTests", dependencies: ["FormGridAgent"])
    ]
)
