// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "RamCleanCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RamCleanCore", targets: ["RamCleanCore"]),
        // Create ML training, kept out of the app: only the RamClean Trainer helper links it.
        .library(name: "RamCleanTraining", targets: ["RamCleanTraining"]),
    ],
    targets: [
        .target(name: "RamCleanCore", path: "Sources/RamCleanCore"),
        .target(name: "RamCleanTraining", dependencies: ["RamCleanCore"], path: "Sources/RamCleanTraining"),
        // Built here for tests; the app bundles its own copy ("RamClean Trainer" in project.yml).
        .executableTarget(name: "RamCleanTrainer", dependencies: ["RamCleanCore", "RamCleanTraining"], path: "Sources/RamCleanTrainer"),
        .testTarget(name: "RamCleanCoreTests", dependencies: ["RamCleanCore", "RamCleanTraining", "RamCleanTrainer"], path: "Tests/RamCleanCoreTests",
                    resources: [.copy("Fixtures")]),
    ],
    swiftLanguageVersions: [.v5]
)
