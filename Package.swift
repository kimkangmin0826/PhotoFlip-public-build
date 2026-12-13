// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PhotoFlipCore",
    products: [.library(name: "PhotoFlipCore", targets: ["PhotoFlipCore"])],
    targets: [
        .target(name: "PhotoFlipCore", path: "PhotoFlip/Models"),
        .testTarget(name: "PhotoFlipCoreTests", dependencies: ["PhotoFlipCore"], path: "Tests/Core")
    ]
)
