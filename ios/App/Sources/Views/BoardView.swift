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

/// 1つの列のカード。PC 版のボードと同じく、1枚ずつ離れたカードとして並べる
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
                Text(verbatim: column.description).font(.caption).foregroundStyle(.secondary)
                    .cardListRow(top: 10)
            }
            if cards.isEmpty {
                Text("この列にタスクはありません").foregroundStyle(.secondary)
                    .cardListRow(top: 10)
            }
            ForEach(cards) { card in
                // List の NavigationLink は右に「>」が出てカードらしく見えないので、ボタンで詳細を開く
                Button {
                    model.boardPath.append(card.id)
                } label: {
                    CardRow(card: card, info: model.info(card.id))
                }
                .buttonStyle(CardPressStyle())
                .cardListRow()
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
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contentMargins(.vertical, 6, for: .scrollContent)
    }
}

private extension View {
    /// List の行の区切り・背景を消して、カードのあいだにすき間をあける
    func cardListRow(top: CGFloat = 5) -> some View {
        listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: top, leading: 14, bottom: 5, trailing: 14))
    }
}

/// 押したときに少し縮めて、カードを押したことが分かるようにする
private struct CardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// ボードのカード。PC 版（renderer/styles.css の .card）に合わせて、
/// 上に状態のバッジ、まん中にタイトル、下にブランチなどを置き、左端の色の帯で状態を見せる
struct CardRow: View {
    let card: Card
    let info: BoardLayout.CardInfo?
    @Environment(\.colorScheme) private var scheme

    private var needsYou: Bool { info?.needsYou == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let b = info?.badge, !b.text.isEmpty {
                    StatusBadge(badge: b)
                }
                if card.unread {
                    Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                        .accessibilityLabel(Text("未読"))
                }
                Spacer(minLength: 0)
                if card.status == .running, card.startedAt > 0 {
                    Text(Date(timeIntervalSince1970: card.startedAt / 1000), style: .timer)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text(verbatim: card.title.isEmpty ? card.prompt : card.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                if !card.branch.isEmpty {
                    Label {
                        Text(verbatim: card.branch.hasPrefix("agent/") ? String(card.branch.dropFirst(6)) : card.branch)
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } icon: {
                        Image(systemName: "arrow.triangle.branch")
                    }
                    .labelStyle(CompactLabelStyle())
                }
                if !card.agent.isEmpty {
                    Text(verbatim: card.agent).lineLimit(1)
                }
                Spacer(minLength: 0)
                if card.costUsd > 0 {
                    Text(verbatim: String(format: "$%.2f", card.costUsd)).monospacedDigit()
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
        .padding(.leading, 13)
        .padding(.trailing, 11)
        .background(Color(.secondarySystemGroupedBackground))
        // 左端の色の帯（PC 版の border-left: 3px solid var(--st)）
        .overlay(alignment: .leading) {
            Rectangle().fill(stripe).frame(width: 3)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(border, lineWidth: needsYou ? 1.5 : 1)
        }
        // 状態の光（PC 版の --card-glow）と、ふだんの影
        .shadow(color: glow, radius: glow == .clear ? 0 : 6)
        .shadow(color: .black.opacity(scheme == .dark ? 0.5 : 0.08), radius: 3, y: 1)
        .opacity(card.status == .done ? 0.8 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    /// 左端の帯の色（PC 版の --st）。対応が要るカードはオレンジでそろえる
    private var stripe: Color {
        if needsYou { return .orange }
        switch card.status {
        case .running, .queued: return .blue
        case .review: return .purple
        case .failed: return .red
        case .done: return .green
        default: return Color(.systemGray3)
        }
    }

    /// 縁の色。PC 版と同じく、あなた待ち・実行中・レビュー・失敗は状態の色を混ぜる
    private var border: Color {
        if needsYou { return .orange.opacity(0.6) }
        switch card.status {
        case .running: return .blue.opacity(0.3)
        case .review: return .purple.opacity(0.25)
        case .failed: return .red.opacity(0.3)
        default: return Color(.separator).opacity(scheme == .dark ? 0.9 : 0.5)
        }
    }

    private var glow: Color {
        if needsYou { return .orange.opacity(0.35) }
        switch card.status {
        case .running: return .blue.opacity(0.22)
        case .failed: return .red.opacity(0.2)
        default: return .clear
        }
    }
}

/// アイコンと文字を詰めて並べる（メタ情報の行用）
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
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
