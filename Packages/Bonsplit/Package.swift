// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Bonsplit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "Bonsplit", targets: ["Bonsplit"]),
    ],
    targets: [
        .target(name: "Bonsplit", dependencies: [], path: "Sources/Bonsplit"),
        .testTarget(name: "BonsplitTests", dependencies: ["Bonsplit"]),
    ],
    swiftLanguageModes: [.v5]
)
