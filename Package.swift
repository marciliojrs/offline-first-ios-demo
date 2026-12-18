// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OfflineFirstExample",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "OfflineFirstExample", targets: ["OfflineFirstExample"])],
    targets: [
        .target(name: "OfflineFirstExample"),
        .testTarget(name: "OfflineFirstExampleTests", dependencies: ["OfflineFirstExample"])
    ]
)
