// swift-tools-version: 6.0
//
// KedgeKit: the Swift side of the engine boundary. No AppKit/SwiftUI here, so
// this package builds and tests on macOS and Linux.
//
//   KedgeEngineC  C module for engine/include/kedge_engine.h, links libKedgeEngine
//   KedgeCore     Swift API: DatabaseSession (actor), Snapshot model, commands
//
// Build the engine first: scripts/build-engine.sh (-> build/engine/current).
import PackageDescription
import Foundation

let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let engineDir = repoRoot.appendingPathComponent("build/engine/current").path

let package = Package(
    name: "KedgeKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "KedgeCore", targets: ["KedgeCore"]),
    ],
    targets: [
        .systemLibrary(name: "KedgeEngineC", path: "Sources/KedgeEngineC"),
        .target(
            name: "KedgeCore",
            dependencies: ["KedgeEngineC"],
            swiftSettings: [.unsafeFlags(["-warnings-as-errors"])],
            linkerSettings: [.unsafeFlags(["-L\(engineDir)"])]
        ),
        .testTarget(
            name: "KedgeCoreTests",
            dependencies: ["KedgeCore"],
            swiftSettings: [.unsafeFlags(["-warnings-as-errors"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", engineDir])]
        ),
    ]
)
