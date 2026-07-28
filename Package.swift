// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TrioAlgorithmValidator",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "Trio")
    ],
    targets: [
        .executableTarget(
            name: "oref-validator",
            dependencies: [.product(name: "Trio", package: "Trio")],
            path: "Sources/oref-validator"
        )
    ]
)
