// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TrioAlgorithmValidator",
    platforms: [.macOS(.v14)],
    dependencies: [
        // The algorithm's shadow package lives in a subdirectory, not at the
        // Trio checkout root, so that Xcode still prefers Trio.xcworkspace.
        .package(path: "Trio/AlgorithmPackage")
    ],
    targets: [
        .executableTarget(
            name: "oref-validator",
            // Package identity for a path dependency is the last path
            // component, so this is "AlgorithmPackage" even though the
            // product it vends is still named "Trio".
            dependencies: [.product(name: "Trio", package: "AlgorithmPackage")],
            path: "Sources/oref-validator"
        )
    ]
)
