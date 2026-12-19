// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "SwapGuard", platforms: [.macOS(.v13)],
    products: [.executable(name: "SwapGuard", targets: ["SwapGuard"])],
    targets: [
        .target(name: "Probe"),
        .executableTarget(name: "SwapGuard", dependencies: ["Probe"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "GuardCoreTests", dependencies: ["SwapGuard"])
    ]
)
