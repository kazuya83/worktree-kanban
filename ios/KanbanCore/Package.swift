// swift-tools-version: 5.9
// Worktree Kanban の iOS アプリの土台（通信の形・ボードの状態・デモ・既存の JS を動かす BoardRules）。
// 画面（App）と SSH 接続（SSHTransport）は、このパッケージの上に作る。
import PackageDescription

let package = Package(
    name: "KanbanCore",
    defaultLocalization: "ja",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "KanbanCore", targets: ["KanbanCore"]),
    ],
    targets: [
        .target(
            name: "KanbanCore",
            resources: [.copy("Resources/bridge.js")]
        ),
        .testTarget(
            name: "KanbanCoreTests",
            dependencies: ["KanbanCore"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
