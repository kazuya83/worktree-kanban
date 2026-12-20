import SwiftUI
import KanbanCore

/// タスクの詳細: 会話・差分・ギャラリー・概要の4つの表示と、下に入力欄（card:send、実行中は card:btw）
struct TaskDetailView: View {
    @Environment(AppModel.self) private var model
    let cardId: String

    enum Mode: String, CaseIterable, Hashable { case chat, diff, gallery, overview }
    @State private var mode: Mode = .chat

    var body: some View {
        Group {
            if let card = model.card(cardId) {
                VStack(spacing: 0) {
                    Picker("表示", selection: $mode) {
                        Text("会話").tag(Mode.chat)
                        Text("差分").tag(Mode.diff)
                        Text("ギャラリー").tag(Mode.gallery)
                        Text("概要").tag(Mode.overview)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    switch mode {
                    case .chat: ChatPane(card: card)
                    case .diff: DiffPane(card: card)
                    case .gallery: GalleryPane(card: card)
                    case .overview: OverviewPane(card: card)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    Composer(card: card)
                }
                .navigationTitle(card.title.isEmpty ? String(localized: "タスク") : card.title)
            } else {
                ContentUnavailableView("このタスクは今のボードにありません", systemImage: "questionmark.folder", description: Text("消されたか、別のリポジトリのタスクです。"))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .connectionBanner()
        .onAppear {
            model.openCard(cardId)
            if let m = model.launch.detailMode.flatMap(Mode.init(rawValue:)), model.launch.openCard == cardId { mode = m }
        }
        .onDisappear { model.closeCard(cardId) }
    }
}

// MARK: - 会話

struct ChatPane: View {
    @Environment(AppModel.self) private var model
    let card: Card

    var body: some View {
        let logs = model.logs(of: card.id)
        let items = model.chatItems(for: card, logs: logs)
        let heads = ChatItem.assistantHeads(items, defaultAgent: card.agent)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    PendingRequests(card: card)
                    if items.isEmpty {
                        Text("まだ会話はありません").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                    ForEach(items) { item in
                        ChatBubble(item: item, agent: item.agent.isEmpty ? card.agent : item.agent, showsHead: heads.contains(item.id)).id(item.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(16)
            }
            .onChange(of: items.count, initial: true) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }
}

/// このタスクが待っている承認・質問・計画・仕様の確認（会話の上に出す）
struct PendingRequests: View {
    @Environment(AppModel.self) private var model
    let card: Card

    var body: some View {
        ForEach(card.permissions, id: \.id) { p in
            box { PermissionPanel(cardId: card.id, reqId: p.id, toolName: p.toolName, summary: p.summary, detail: p.detail, detailCut: p.detailCut) }
        }
        ForEach(card.questions, id: \.id) { q in
            box { QuestionPanel(cardId: card.id, reqId: q.id, questions: q.questions) }
        }
        if card.planGate?.state == "pending" {
            box { PlanPanel(card: card) }
        }
        if card.specState == "pending", card.status == .review || card.status == .failed, !card.specQuestions.isEmpty {
            box { SpecPanel(cardId: card.id, questions: card.specQuestions) }
        }
    }

    private func box<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content()
            .padding(12)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.35)))
    }
}

struct ChatBubble: View {
    let item: ChatItem
    /// 話しているエージェント（項目に無ければタスクのエージェント）
    var agent: String = ""
    /// エージェントの発言で、アイコンと名前を出すか（同じエージェントが続くときは最初の1回だけ）
    var showsHead = true
    @State private var expanded = false

    private static let avatarSize: CGFloat = 26

    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(verbatim: item.text)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
            }
        case .assistant:
            // 左にエージェントのアイコン、右に吹き出し（続きの発言はアイコンの幅だけ空けて揃える）
            HStack(alignment: .top, spacing: 8) {
                if showsHead {
                    AgentAvatar(agent: agent, size: Self.avatarSize)
                } else {
                    Color.clear.frame(width: Self.avatarSize, height: 1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if showsHead, !agent.isEmpty {
                        Text(verbatim: AgentInfo.shortName(agent)).font(.caption2.bold()).foregroundStyle(.secondary)
                    }
                    MarkdownText(item.text)
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                }
                Spacer(minLength: 24)
            }
            .padding(.top, showsHead ? 4 : 0)
        case .tool, .shell:
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.kind == .shell ? "terminal" : "wrench.and.screwdriver")
                        Text(verbatim: item.toolName.isEmpty ? "$" : item.toolName).bold()
                        Text(verbatim: item.text).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if !item.result.isEmpty {
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        }
                    }
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                if expanded, !item.result.isEmpty {
                    Text(verbatim: item.result)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        case .notice, .other:
            Text(verbatim: item.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - 差分

struct DiffPane: View {
    @Environment(AppModel.self) private var model
    let card: Card
    @State private var files: [DiffFile]?
    @State private var loading = false

    var body: some View {
        Group {
            if let files {
                if files.isEmpty {
                    ContentUnavailableView("差分はありません", systemImage: "doc.text.magnifyingglass")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(files) { f in DiffFileView(file: f) }
                        }
                        .padding(12)
                    }
                }
            } else if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("差分を読めません", systemImage: "wifi.slash", description: Text("つながると読み込みます。差分は保存しません。"))
            }
        }
        .refreshable { await load() }
        .task(id: "\(model.canOperate)-\(card.finishedAt)-\(card.status.rawValue)") { await load() }
    }

    private func load() async {
        guard model.canOperate else { return }
        loading = true
        defer { loading = false }
        let id = card.id
        guard let text = await model.fetch({ try await $0.diff(cardId: id) }) else { return }
        files = (try? model.rules?.parseDiff(text)) ?? []
    }
}

struct DiffFileView: View {
    let file: DiffFile
    @State private var open = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption)
                    Text(verbatim: file.path).font(.caption.monospaced().bold()).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 4)
                    Text(verbatim: "+\(file.add)").font(.caption.monospaced()).foregroundStyle(.green)
                    Text(verbatim: "−\(file.del)").font(.caption.monospaced()).foregroundStyle(.red)
                }
                .padding(8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Color(.secondarySystemBackground))
            if open {
                if file.binary {
                    Text("バイナリのファイル").font(.caption).foregroundStyle(.secondary).padding(8)
                } else {
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(file.hunks.enumerated()), id: \.offset) { _, h in
                                Text(verbatim: h.header).font(.caption2.monospaced()).foregroundStyle(.secondary).padding(.vertical, 2).padding(.horizontal, 6)
                                ForEach(Array(h.lines.enumerated()), id: \.offset) { _, l in
                                    line(l)
                                }
                            }
                        }
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(.separator)))
    }

    private func line(_ l: DiffFile.Line) -> some View {
        let (mark, bg): (String, Color) = switch l.type {
        case "add": ("+", .green.opacity(0.15))
        case "del": ("-", .red.opacity(0.15))
        case "meta": ("", .clear)
        default: (" ", .clear)
        }
        return HStack(spacing: 6) {
            Text(verbatim: (l.newNo ?? l.oldNo).map(String.init) ?? "").frame(width: 32, alignment: .trailing).foregroundStyle(.secondary)
            Text(verbatim: mark + l.text)
        }
        .font(.caption2.monospaced())
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(bg)
    }
}

// MARK: - 概要と操作

struct OverviewPane: View {
    @Environment(AppModel.self) private var model
    let card: Card
    @State private var merging = false
    @State private var makingPR = false
    @State private var confirmComplete = false
    @State private var confirmUpdatePR = false
    @State private var confirmStop = false

    var body: some View {
        List {
            Section {
                if let b = model.info(card.id)?.badge, !b.text.isEmpty {
                    LabeledContent("状態") { StatusBadge(badge: b) }
                }
                LabeledContent("エージェント") { Text(verbatim: card.agent) }
                if !card.branch.isEmpty {
                    LabeledContent("ブランチ") { Text(verbatim: card.branch).font(.callout.monospaced()) }
                }
                if !card.baseBranch.isEmpty {
                    LabeledContent("マージ先") { Text(verbatim: card.baseBranch).font(.callout.monospaced()) }
                }
                if !card.mergedInto.isEmpty {
                    LabeledContent("マージ済み") { Text(verbatim: card.mergedInto.joined(separator: ", ")) }
                }
                if !card.prUrl.isEmpty, let url = URL(string: card.prUrl) {
                    LabeledContent("PR") { Link(destination: url) { Text(verbatim: card.prState.isEmpty ? card.prUrl : "\(card.prState) ↗") } }
                }
                if card.costUsd > 0 {
                    LabeledContent("費用") { Text(card.costUsd, format: .currency(code: "USD")) }
                }
            }
            if !card.prompt.isEmpty {
                Section("指示") {
                    Text(verbatim: card.prompt).textSelection(.enabled)
                }
            }
            Section("操作") {
                actions
            }
            .disabled(!model.canOperate)
        }
        .listStyle(.insetGrouped)
        .sheet(isPresented: $merging) { MergeSheet(card: card).sheetOperationAlert() }
        .sheet(isPresented: $makingPR) { PRSheet(card: card).sheetOperationAlert() }
        // 完了は確認だけで送る（Face ID はマージ・PR・「常に許可」だけ。完了は「レビュー」の列へ戻せば続けられる。ADR 0013）
        .confirmationDialog("タスクを完了にしますか？", isPresented: $confirmComplete, titleVisibility: .visible) {
            Button("完了にする") { Task { await model.run("complete:\(card.id)") { try await $0.completeCard(card.id) } } }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("マージせずに「完了」の列へ移します。")
        }
        .confirmationDialog("PR を更新しますか？", isPresented: $confirmUpdatePR, titleVisibility: .visible) {
            Button("PR を更新する（Face ID）") {
                let id = card.id
                Task { await model.runAuthenticated("pr:\(id)", reason: String(localized: "PR を更新します")) { try await $0.updatePullRequest(cardId: id) } }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("「\(card.branch)」を push して、開いている PR に追加の修正を反映します。")
        }
        .confirmationDialog("エージェントを止めますか？", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("止める", role: .destructive) { Task { await model.run("stop:\(card.id)") { try await $0.stopCard(card.id) } } }
            Button("キャンセル", role: .cancel) {}
        }
        .onAppear {
            guard model.launch.openCard == card.id else { return }
            if model.launch.sheet == "merge" { merging = true }
            if model.launch.sheet == "pr" { makingPR = true }
        }
    }

    @ViewBuilder private var actions: some View {
        let s = card.status
        if s == .todo {
            action("始める", "play.fill") { try await $0.startCard(card.id) }
        }
        if s.isActive {
            Button(role: .destructive) { confirmStop = true } label: { Label("止める", systemImage: "stop.fill") }
        }
        if (s == .review || s == .failed) && card.interrupted {
            action("再開", "playpause.fill") { try await $0.resumeCard(card.id) }
        }
        if s == .review || s == .failed {
            // Cloudflare 経由（スマホから使う）でも、新しい PC のアプリはマージ・PR・完了を受け付ける（古い PC のアプリは一覧に無いので隠す）
            if card.mergedInto.isEmpty && !card.branch.isEmpty && model.allows("card:merge") {
                Button { merging = true } label: { Label("マージ…", systemImage: "arrow.triangle.merge") }
                    .accessibilityIdentifier("merge")
            }
            // 開いている PR があれば「PR を更新」（追加の修正を push する）。閉じた・マージ済みの PR なら新しい PR を作る
            if !card.hasOpenPR && !card.branch.isEmpty && model.allows("card:pr") {
                Button { makingPR = true } label: { Label("PR を作る…", systemImage: "arrow.up.right.square") }
                    .accessibilityIdentifier("createPR")
            }
            if card.hasOpenPR && card.mergedInto.isEmpty && !card.branch.isEmpty && model.allows("card:pr") {
                Button { confirmUpdatePR = true } label: { Label("PR を更新…", systemImage: "arrow.up.circle") }
                    .accessibilityIdentifier("updatePR")
            }
            if model.allows("card:complete") {
                Button { confirmComplete = true } label: { Label("完了にする", systemImage: "checkmark.circle") }
            }
            if !model.allows("card:merge") || !model.allows("card:complete") {
                Text("PC の Worktree Kanban が古いため、QR コード（Cloudflare 経由）ではマージ・PR の作成・完了を使えません。PC のアプリを新しくするか、SSH でつないでください。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("cloudflareLimited")
            }
        }
        if s == .done {
            Text("このタスクは完了しています").foregroundStyle(.secondary)
        }
    }

    private func action(_ title: LocalizedStringKey, _ icon: String, _ op: @escaping (BoardStore) async throws -> Void) -> some View {
        Button {
            Task { await model.run("act:\(card.id)", op) }
        } label: {
            Label(title, systemImage: icon)
        }
        .disabled(model.isBusy("act:\(card.id)"))
    }
}

// MARK: - 入力欄

/// 下の入力欄。レビュー待ち・完了には追加の指示（card:send）、実行中は作業に差し込む（card:btw）
struct Composer: View {
    @Environment(AppModel.self) private var model
    let card: Card
    @State private var text = ""
    @State private var sending = false

    var body: some View {
        let mode = model.info(card.id)?.composer ?? .off
        if mode != .off {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(mode == .btw ? LocalizedStringKey("作業中のエージェントに伝える") : LocalizedStringKey("追加の指示"), text: $text, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("composer")
                Button {
                    send(mode)
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .disabled(sending || !model.canOperate || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel(Text("送る"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func send(_ mode: ComposerMode) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = card.id
        sending = true
        Task {
            let ok = await model.run("send:\(id)") { store in
                if mode == .btw {
                    try await store.btw(cardId: id, text: message)
                } else {
                    try await store.send(cardId: id, message: message)
                }
            }
            sending = false
            if ok { text = "" }
        }
    }
}
