import SwiftUI
import KanbanCore

/// あなた待ち: 全リポジトリの承認・質問・仕様の確認（board.inbox）と、計画の確認を古い順に並べ、その場で答える。
/// リポジトリを切り替えずに答えられる（PC の画面は変わらない）。
struct InboxView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.inboxPath) {
            Group {
                if model.board == nil {
                    ContentUnavailableView("ボードをまだ読んでいません", systemImage: "tray", description: Text("ホストにつながると、ここに承認や質問が並びます。"))
                } else if model.inboxEntries.isEmpty {
                    ContentUnavailableView("待っているものはありません", systemImage: "checkmark.circle", description: Text("エージェントが承認や質問をすると、ここに出ます。"))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(model.inboxEntries) { entry in
                                InboxCard(entry: entry)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
            .navigationTitle("あなた待ち")
            .connectionBanner()
            .navigationDestination(for: String.self) { id in
                TaskDetailView(cardId: id)
            }
        }
    }
}

/// あなた待ちの1件（どのリポジトリのどのタスクか ＋ 答える部品）
struct InboxCard: View {
    @Environment(AppModel.self) private var model
    let entry: InboxEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            switch entry {
            case .request(let item):
                switch item.kind {
                case .permission:
                    PermissionPanel(cardId: item.card.id, reqId: item.reqId, toolName: item.toolName, summary: item.summary, detail: item.detail, detailCut: model.isDetailCut(item))
                case .question:
                    QuestionPanel(cardId: item.card.id, reqId: item.reqId, questions: item.questions)
                case .spec:
                    SpecPanel(cardId: item.card.id, questions: item.questions)
                case .other:
                    Text("この種類はアプリでは答えられません。PC で確認してください。").font(.footnote).foregroundStyle(.secondary)
                }
            case .plan(let card):
                PlanPanel(card: card)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var header: some View {
        let (title, repo, agent) = info
        let inCurrentRepo = model.card(entry.cardId) != nil
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Label { Text(verbatim: model.repoName(repo)) } icon: { Image(systemName: "folder") }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !agent.isEmpty {
                        Text(verbatim: agent).font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }
                Text(verbatim: title.isEmpty ? String(localized: "（題名なし）") : title)
                    .font(.headline)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if inCurrentRepo {
                NavigationLink(value: entry.cardId) {
                    Image(systemName: "chevron.right.circle")
                        .font(.title3)
                        .accessibilityLabel(Text("タスクを開く"))
                }
            }
            Text(Date(timeIntervalSince1970: entry.at / 1000), format: .relative(presentation: .named))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .opacity(entry.at > 0 ? 1 : 0)
        }
    }

    private var info: (String, String, String) {
        switch entry {
        case .request(let i): return (i.card.title, i.card.repoPath, i.card.agent)
        case .plan(let c): return (c.title, c.repoPath, c.agent)
        }
    }
}
