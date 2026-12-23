// swift-tools-version: 6.0
// Runner Keeper's logic that needs no AppKit: reading runner and service files,
// parsing launchctl, pmset and service log output, talking to GitHub's runner API
// and deciding when a runner needs restarting. Builds and tests on Linux and macOS.
import PackageDescription

let package = Package(
    name: "RunnerKeeperCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RunnerKeeperCore", targets: ["RunnerKeeperCore"]),
    ],
    targets: [
        .target(name: "RunnerKeeperCore"),
        .testTarget(name: "RunnerKeeperCoreTests", dependencies: ["RunnerKeeperCore"]),
    ]
)
