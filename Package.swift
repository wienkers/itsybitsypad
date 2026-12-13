// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Notepad",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "Packages/Bonsplit"),
    ],
    targets: [
        .target(
            name: "NotepadCore",
            dependencies: [
                .product(name: "Bonsplit", package: "Bonsplit"),
            ],
            path: "Sources",
            exclude: ["Info.plist", "notepad.entitlements", "notepad-direct.entitlements"],
            resources: [.process("Resources")],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Sources/Info.plist"])
            ]
        ),
        .executableTarget(
            name: "Notepad",
            dependencies: ["NotepadCore"],
            path: "Executable"
        ),
        .testTarget(
            name: "NotepadTests",
            dependencies: ["NotepadCore"],
            path: "Tests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
