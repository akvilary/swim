// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Swim",
    platforms: [.macOS(.v13)],
    dependencies: [
        // Processes: the Swift project's own cross-platform library (Linux
        // and macOS) — every child of the editor starts through it.
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", from: "1.0.3"),
        // The path type, `FilePath`: the tree's path conventions are computed
        // by it (SwimCore's one dependency), and it is what the process
        // library's paths are on Linux — the SDK provides it on macOS.
        .package(url: "https://github.com/apple/swift-system", from: "1.9.1"),
    ],
    targets: [
        // Pure modules shared by the app and the tests — their one
        // dependency is Swift System's path type.
        .target(
            name: "SwimCore",
            dependencies: [
                .product(name: "SystemPackage", package: "swift-system",
                         condition: .when(platforms: [.linux])),
            ],
            path: "Sources/SwimCore"
        ),
        .executableTarget(
            name: "Swim",
            dependencies: [
                "SwimCore",
                .product(name: "Subprocess", package: "swift-subprocess"),
                .product(name: "SystemPackage", package: "swift-system",
                         condition: .when(platforms: [.linux])),
            ],
            path: "Sources/Swim"
        ),
        .testTarget(
            name: "SwimCoreTests",
            dependencies: [
                "SwimCore",
                .product(name: "SystemPackage", package: "swift-system",
                         condition: .when(platforms: [.linux])),
            ],
            path: "Tests/SwimCoreTests"
        ),
        // The app module's window-level wiring: the jump/reveal
        // doctrines through the real EditorWindow (headless — the
        // tests never touch the terminal; Application-level glue and
        // the terminal itself are driven by the pty matrix under
        // scripts/verify/). The executable's entry point is
        // main.swift, the shape SwiftPM needs to build a testable
        // variant of an executable target.
        .testTarget(
            name: "SwimTests",
            dependencies: ["Swim"],
            path: "Tests/SwimTests"
        ),
    ]
)
