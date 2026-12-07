// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AlertmapCore",
    platforms: [.macOS(.v15)],
    products: [.library(name: "AlertmapCore", targets: ["AlertmapCore"])],
    targets: [
        .target(name: "AlertmapCore"),
        .testTarget(name: "AlertmapCoreTests", dependencies: ["AlertmapCore"]),
    ],
    swiftLanguageModes: [.v5]
)
