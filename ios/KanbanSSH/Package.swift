// swift-tools-version: 5.9
// SSH tunnel and key storage for the Worktree Kanban iOS app (SSHTransport, Vault).
import PackageDescription

let package = Package(
    name: "KanbanSSH",
    defaultLocalization: "ja",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "KanbanSSH", targets: ["KanbanSSH"]),
    ],
    dependencies: [
        .package(path: "../KanbanCore"),
        .package(url: "https://github.com/apple/swift-nio-ssh.git", from: "0.15.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.20.0"),
    ],
    targets: [
        .target(
            name: "KanbanSSH",
            dependencies: [
                "KanbanCore",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
            ]
        ),
        .testTarget(
            name: "KanbanSSHTests",
            dependencies: [
                "KanbanSSH",
                "KanbanCore",
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
            ]
        ),
    ]
)
