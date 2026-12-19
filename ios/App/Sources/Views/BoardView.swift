import SwiftUI
import KanbanCore

/// ボード: 上にリポジトリの切り替え、その下に列。列は横スワイプで移動する
struct BoardView: View {
    @Environment(AppModel.self) private var model
    @State private var column: String = ""
    @State private var creating = false
    @State private var switchTo: RepoTab?
    @State private var openedLaunchSheet = false

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.boardPath) {
            VStack(spacing: 0) {
                if let board = model.board, board.repoTabs.count > 1 {
                    repoBar(board)
                }
                if let layout = model.layout {
                    columnBar(layout)
                    TabView(selection: $column) {
                        ForEach(layout.columns) { col in
                            ColumnList(column: col)
                                .tag(col.key)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .background(Color(.systemGroupedBackground))
                } else {
                    ContentUnavailableView("ボードをまだ読んでいません", systemImage: "rectangle.split.3x1", description: Text("ホストにつながると、ここにタスクが並びます。"))
                        .frame(maxHeight: .infinity)
                }
            }
            .navigationTitle(model.board.map { model.repoName($0.repoPath) } ?? String(localized: "ボード"))
            .navigationBarTitleDisplayMode(.inline)
            .connectionBanner()
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        creating = true
                    } label: {
                        Label("タスクを作る", systemImage: "plus")
                    }
                    .disabled(!model.canOperate)
                    .accessibilityIdentifier("newTask")
                }
            }
            .navigationDestination(for: String.self) { id in
                TaskDetailView(cardId: id)
            }
            .sheet(isPresented: $creating) {
                NewTaskView().sheetOperationAlert()
            }
            .confirmationDialog(Text("「\(switchTo?.name ?? "")」に切り替えますか？"), isPresented: Binding(get: { switchTo != nil }, set: { if !$0 { switchTo = nil } }), titleVisibility: .visible, presenting: switchTo) { tab in
                Button("切り替える") {
                    Task { await model.switchRepo(tab.path) }
                }
                Button("キャンセル", role: .cancel) {}
            } message: { _ in
                Text("PC の画面の「今のリポジトリ」も切り替わります。あなた待ちは、切り替えなくても全部のリポジトリに答えられます。")
            }
            .onChange(of: model.layout?.columns.map(\.key) ?? [], initial: true) { _, keys in
                if !keys.contains(column) { column = preferredColumn(model.layout) ?? keys.first ?? "" }
            }
            .onChange(of: model.canOperate, initial: true) { _, ok in
                // スクリーンショット用: つながったら新しいタスクのシートを開く
                if ok, model.launch.sheet == "newTask", !openedLaunchSheet {
                    openedLaunchSheet = true
                    creating = true
                }
            }
        }
    }

    /// 最初に出す列（対応が要るカードのある列、なければ実行中）
    private func preferredColumn(_ layout: BoardLayout?) -> String? {
        guard let layout else { return nil }
        if let c = layout.columns.first(where: { col in col.cards.contains { layout.cards[$0.id]?.needsYou == true } }) { return c.key }
        return layout.columns.first(where: { $0.stage == "running" })?.key
    }

    private func repoBar(_ board: Board) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(board.repoTabs) { tab in
                    let current = tab.path == board.repoPath
                    Button {
                        if !current { switchTo = tab }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                            Text(verbatim: tab.name)
                            if tab.attention > 0 {
                                Text(verbatim: String(tab.attention))
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 5)
                                    .background(.orange, in: Capsule())
                                    .foregroundStyle(.white)
                            }
                        }
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(current ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill), in: Capsule())
                        .foregroundStyle(current ? Color.accentColor : .primary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!current && !model.canOperate)
                    .accessibilityAddTraits(current ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func columnBar(_ layout: BoardLayout) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(layout.columns) { col in
                        let on = col.key == column
                        Button {
                            withAnimation { column = col.key }
                        } label: {
                            VStack(spacing: 4) {
                                HStack(spacing: 4) {
                                    Text(verbatim: col.label)
                                    Text(verbatim: String(visibleCount(col, layout))).foregroundStyle(.secondary)
                                }
                                .font(.subheadline.weight(on ? .semibold : .regular))
                                Capsule().fill(on ? Color.accentColor : .clear).frame(height: 3)
                            }
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(col.key)
                    }
                }
                .padding(.horizontal, 8)
            }
            .onChange(of: column) { _, k in withAnimation { proxy.scrollTo(k, anchor: .center) } }
        }
        .padding(.top, 4)
        .background(.bar)
    }

    private func visibleCount(_ col: BoardLayout.Column, _ layout: BoardLayout) -> Int {
        col.cards.filter { layout.cards[$0.id]?.hidden != true }.count
    }
}

/// 1つの列のカード
struct ColumnList: View {
    @Environment(AppModel.self) private var model
    let column: BoardLayout.Column

    var body: some View {
        let cards = column.cards.compactMap { p -> Card? in
            guard model.info(p.id)?.hidden != true else { return nil }
            return model.card(p.id)
        }
        List {
            if !column.description.isEmpty {
                Text(verbatim: column.description).font(.caption).foregroundStyle(.secondary).listRowBackground(Color.clear)
            }
            if cards.isEmpty {
                Text("この列にタスクはありません").foregroundStyle(.secondary).listRowBackground(Color.clear)
            }
            ForEach(cards) { card in
                NavigationLink(value: card.id) {
                    CardRow(card: card, info: model.info(card.id))
                }
                .swipeActions(edge: .trailing) {
                    if card.status == .todo {
                        Button {
                            Task { await model.run("start:\(card.id)") { try await $0.startCard(card.id) } }
                        } label: {
                            Label("始める", systemImage: "play.fill")
                        }
                        .tint(.green)
                        .disabled(!model.canOperate)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}

/// ボードのカードの1行
struct CardRow: View {
    let card: Card
    let info: BoardLayout.CardInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if card.unread {
                    Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                }
                Text(verbatim: card.title.isEmpty ? card.prompt : card.title)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                if let b = info?.badge, !b.text.isEmpty {
                    StatusBadge(badge: b)
                }
                Text(verbatim: card.agent).font(.caption).foregroundStyle(.secondary)
                if !card.branch.isEmpty {
                    Text(verbatim: card.branch).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// 状態のバッジ（色は board-model.js のバッジの種類で分ける）
struct StatusBadge: View {
    let badge: BoardLayout.Badge

    var body: some View {
        Text(verbatim: badge.text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch badge.kind {
        case "waiting", "question", "awaiting", "spec": return .orange
        case "running", "queued": return .blue
        case "review": return .purple
        case "done": return .green
        case "failed", "conflict", "interrupted": return .red
        default: return .secondary
        }
    }
}
