import SwiftUI
import KanbanCore

// アプリの入口。画面（4つのタブ・タスクの詳細など）は「SwiftUI の画面」のサブタスクで作る。
// ここでは土台（KanbanCore）がアプリの中で動くことを確かめるため、デモのボードを列ごとに出すだけにしておく。
@main
struct WorktreeKanbanApp: App {
    var body: some Scene {
        WindowGroup {
            CoreCheckView()
        }
    }
}

/// デモのボードを、同梱した JS（BoardRules）で列に振り分けて出す仮の画面
struct CoreCheckView: View {
    @State private var columns: [BoardLayout.Column] = []
    @State private var titles: [String: String] = [:]
    @State private var badges: [String: String] = [:]
    @State private var message = ""

    var body: some View {
        NavigationStack {
            List {
                if !message.isEmpty {
                    Text(message).foregroundStyle(.secondary)
                }
                ForEach(columns) { col in
                    Section("\(col.label) (\(col.cards.count))") {
                        ForEach(col.cards, id: \.id) { c in
                            HStack {
                                Text(titles[c.id] ?? c.id)
                                Spacer()
                                Text(badges[c.id] ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Worktree Kanban")
        }
        .task { await load() }
    }

    private func load() async {
        do {
            let rules = try BoardRules.bundled()
            try rules.setLanguage(CoreText.languageCode)
            let host = DemoHost()
            let board = try decodeBoard(await host.board())
            let layout = try rules.layout(board: board)
            columns = layout.columns
            titles = Dictionary(uniqueKeysWithValues: board.cards.map { ($0.id, $0.title) })
            badges = layout.cards.mapValues(\.badge.text)
        } catch {
            message = error.localizedDescription
        }
    }

    private func decodeBoard(_ raw: JSONValue) throws -> Board {
        guard let b = Board(raw) else { throw TransportError.remote("board") }
        return b
    }
}
