// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RepoMonitorCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RepoMonitorCore", targets: ["RepoMonitorCore"]),
        .executable(name: "repo-monitor-cli", targets: ["repo-monitor-cli"]),
    ],
    targets: [
        .target(name: "RepoMonitorCore"),
        .executableTarget(name: "repo-monitor-cli", dependencies: ["RepoMonitorCore"]),
    ]
)
