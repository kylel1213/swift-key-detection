// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KeyDetection",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "KeyDetection", targets: ["KeyDetection"]),
    ],
    targets: [
        .target(name: "KeyDetection"),
    ]
)
