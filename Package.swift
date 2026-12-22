// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "agent-list",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0")],
    targets: [
        .target(name: "AgentList", dependencies: [.product(name: "Crypto", package: "swift-crypto")]),
        .executableTarget(name: "agent-list", dependencies: ["AgentList"]),
        .testTarget(name: "AgentListTests", dependencies: ["AgentList"]),
    ]
)
