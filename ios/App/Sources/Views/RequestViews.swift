import SwiftUI
import KanbanCore

// エージェントが人を待っているもの（承認・質問・仕様の確認・計画）に答える部品。
// 「あなた待ち」とタスクの詳細の両方で使う。

// MARK: - 承認

struct PermissionPanel: View {
    @Environment(AppModel.self) private var model
    let cardId: String
    let reqId: String
    let toolName: String
    let summary: String
    let detail: String
    /// 入力の全文が届いていない（「常に許可」を押せなくする）
    let detailCut: Bool

    @State private var showDetail = false
    @State private var confirmAlways = false
    @State private var denying = false
    @State private var reason = ""

    private var key: String { "perm:\(reqId)" }
    private var disabled: Bool { !model.canOperate || model.isBusy(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("承認").font(.caption.bold()).foregroundStyle(.orange)
                Text(verbatim: toolName).font(.subheadline.bold().monospaced())
            }
            if !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(showDetail ? nil : 4)
            }
            if !detail.isEmpty {
                DisclosureGroup(isExpanded: $showDetail) {
                    ScrollView(.horizontal) {
                        Text(verbatim: Self.pretty(detail))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                } label: {
                    Text("入力の全文").font(.footnote)
                }
            }
            if detailCut {
                Label("全文はPCで確認", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("detailCutNotice")
            }
            ButtonRow {
                Button {
                    Task { await model.run(key) { try await $0.answerPermission(cardId: cardId, reqId: reqId, decision: .allow) } }
                } label: {
                    Text("許可").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("allow")

                Button {
                    confirmAlways = true
                } label: {
                    Text("常に許可").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(detailCut)
                .accessibilityIdentifier("alwaysAllow")

                Button(role: .destructive) {
                    reason = ""
                    denying = true
                } label: {
                    Text("拒否…").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(disabled)
            .controlSize(.regular)
        }
        .confirmationDialog("「\(toolName)」を常に許可しますか？", isPresented: $confirmAlways, titleVisibility: .visible) {
            Button("常に許可する（Face ID）") {
                Task {
                    await model.runAuthenticated(key, reason: String(localized: "ツールを常に許可します")) {
                        try await $0.answerPermission(cardId: cardId, reqId: reqId, decision: .always)
                    }
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このリポジトリでは、次からこのツールを聞かずに使います。")
        }
        .sheet(isPresented: $denying) {
            ReasonSheet(title: "拒否する理由", placeholder: "例: テストは手元で動かすので不要です", sendLabel: "拒否する", optional: true) { text in
                await model.run(key) { try await $0.answerPermission(cardId: cardId, reqId: reqId, decision: .deny, message: text) }
            }
            .sheetOperationAlert()
        }
    }

    /// 入力が JSON なら読みやすく並べる
    static func pretty(_ s: String) -> String {
        guard let data = s.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data),
              let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: out, encoding: .utf8) else { return s }
        return text
    }
}

// MARK: - 質問・仕様の確認

/// 選択肢と自由入力の答え（質問文がキー）
struct QuestionForm: View {
    let questions: [Question]
    @Binding var answers: [String: String]
    @State private var picked: [String: Set<String>] = [:]
    @State private var free: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(questions, id: \.question) { q in
                VStack(alignment: .leading, spacing: 6) {
                    if !q.header.isEmpty {
                        Text(verbatim: q.header).font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    Text(verbatim: q.question).font(.subheadline.weight(.semibold))
                    ForEach(q.options, id: \.label) { o in
                        let on = picked[q.question, default: []].contains(o.label)
                        Button {
                            toggle(q, o.label)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: on ? (q.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle") : (q.multiSelect ? "square" : "circle"))
                                    .foregroundStyle(on ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: o.label).foregroundStyle(.primary)
                                    if !o.description.isEmpty {
                                        Text(verbatim: o.description).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    TextField("自由に書く", text: Binding(get: { free[q.question, default: ""] }, set: { free[q.question] = $0; sync(q) }), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                }
            }
        }
    }

    private func toggle(_ q: Question, _ label: String) {
        var s = picked[q.question, default: []]
        if q.multiSelect {
            if s.contains(label) { s.remove(label) } else { s.insert(label) }
        } else {
            s = s.contains(label) ? [] : [label]
        }
        picked[q.question] = s
        sync(q)
    }

    private func sync(_ q: Question) {
        var parts = q.options.map(\.label).filter { picked[q.question, default: []].contains($0) }
        let f = free[q.question, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        if !f.isEmpty { parts.append(f) }
        answers[q.question] = parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}

/// エージェントの質問（AskUserQuestion）
struct QuestionPanel: View {
    @Environment(AppModel.self) private var model
    let cardId: String
    let reqId: String
    let questions: [Question]
    @State private var answers: [String: String] = [:]

    private var key: String { "q:\(reqId)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.bubble.fill").foregroundStyle(.blue)
                Text("質問").font(.caption.bold()).foregroundStyle(.blue)
            }
            QuestionForm(questions: questions, answers: $answers)
            ButtonRow {
                Button {
                    Task { await model.run(key) { [answers] in try await $0.answerQuestion(cardId: cardId, reqId: reqId, answers: answers) } }
                } label: {
                    Text("答える").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(answers.isEmpty)
                Button {
                    Task { await model.run(key) { try await $0.answerQuestion(cardId: cardId, reqId: reqId, answers: nil) } }
                } label: {
                    Text("答えずに続ける").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(!model.canOperate || model.isBusy(key))
        }
    }
}

/// 仕様の確認（エージェントが作る前に聞いてきた質問。答えは card:send で送る）
struct SpecPanel: View {
    @Environment(AppModel.self) private var model
    let cardId: String
    let questions: [Question]
    @State private var answers: [String: String] = [:]
    @State private var note = ""

    private var key: String { "spec:\(cardId)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.clipboard.fill").foregroundStyle(.purple)
                Text("仕様の確認").font(.caption.bold()).foregroundStyle(.purple)
            }
            QuestionForm(questions: questions, answers: $answers)
            TextField("補足（任意）", text: $note, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
            Text("答えなかった質問は「おまかせ」として送ります。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ButtonRow {
                Button {
                    send(auto: false)
                } label: {
                    Text("答えて進める").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    send(auto: true)
                } label: {
                    Text("おまかせで進める").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(!model.canOperate || model.isBusy(key))
        }
    }

    private func send(auto: Bool) {
        guard let rules = model.rules,
              let message = try? rules.specAnswerMessage(questions: questions, answers: answers, note: note.trimmingCharacters(in: .whitespacesAndNewlines), auto: auto) else { return }
        Task { await model.run(key) { try await $0.send(cardId: cardId, message: message) } }
    }
}

// MARK: - 計画

struct PlanPanel: View {
    @Environment(AppModel.self) private var model
    let card: Card
    @State private var revising = false
    @State private var confirmCancel = false

    private var key: String { "plan:\(card.id)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "map.fill").foregroundStyle(.teal)
                Text("計画の確認").font(.caption.bold()).foregroundStyle(.teal)
                if let r = card.planGate?.round, r > 0 {
                    Text("\(String(r + 1)) 回目").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let reason = card.planGate?.reason, !reason.isEmpty {
                Text(verbatim: reason).font(.footnote).foregroundStyle(.secondary)
            }
            MarkdownText(card.planGate?.text ?? "")
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            ButtonRow {
                Button {
                    Task { await model.run(key) { try await $0.approvePlan(cardId: card.id) } }
                } label: {
                    Text("OK").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button {
                    revising = true
                } label: {
                    Text("直してほしい点").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button(role: .destructive) {
                    confirmCancel = true
                } label: {
                    Text("やめる").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(!model.canOperate || model.isBusy(key))
        }
        .sheet(isPresented: $revising) {
            ReasonSheet(title: "直してほしい点", placeholder: "例: 2 と 3 の順番を入れ替えて", sendLabel: "送る", optional: false) { text in
                await model.run(key) { try await $0.revisePlan(cardId: card.id, feedback: text) }
            }
            .sheetOperationAlert()
        }
        .confirmationDialog("計画をやめますか？", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("やめる", role: .destructive) {
                Task { await model.run(key) { try await $0.cancelPlan(cardId: card.id) } }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }
}

// MARK: - 共通

/// 1行の文を書いて送るシート（拒否の理由・計画の直してほしい点）
struct ReasonSheet: View {
    let title: LocalizedStringKey
    let placeholder: LocalizedStringKey
    let sendLabel: LocalizedStringKey
    /// 空でも送れる
    let optional: Bool
    let onSend: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var sending = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                TextField(placeholder, text: $text, axis: .vertical)
                    .lineLimit(3...10)
                    .focused($focused)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sendLabel) {
                        sending = true
                        Task {
                            let ok = await onSend(text.trimmingCharacters(in: .whitespacesAndNewlines))
                            sending = false
                            if ok { dismiss() }
                        }
                    }
                    .disabled(sending || (!optional && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
    }
}

/// Markdown を、段落と改行を残して出す（見出しの行は太字にする）
struct MarkdownText: View {
    let source: String
    init(_ source: String) { self.source = source }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(Self.blocks(source).enumerated()), id: \.offset) { _, b in
                if b.heading {
                    Text(Self.inline(b.text)).font(.headline)
                } else {
                    Text(Self.inline(b.text))
                }
            }
        }
        .textSelection(.enabled)
    }

    /// 見出しの行と、それ以外のまとまりに分ける
    static func blocks(_ s: String) -> [(heading: Bool, text: String)] {
        var out: [(heading: Bool, text: String)] = []
        var buf: [String] = []
        func flush() {
            if !buf.isEmpty { out.append((false, buf.joined(separator: "\n"))); buf = [] }
        }
        for line in s.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("#"), let r = t.firstIndex(where: { $0 != "#" }), t[r] == " " {
                flush()
                out.append((true, String(t[r...]).trimmingCharacters(in: .whitespaces)))
            } else {
                buf.append(line)
            }
        }
        flush()
        return out
    }

    static func inline(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s)
    }
}

/// ボタンを同じ幅で横に並べる。文字が長くて入らないとき（英語など）は縦に並べる
struct ButtonRow<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ButtonRowLayout { content() }
            .lineLimit(1)
    }
}

struct ButtonRowLayout: Layout {
    var spacing: CGFloat = 8

    private func fitsInRow(_ width: CGFloat, _ subviews: Subviews) -> Bool {
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return widest * CGFloat(subviews.count) + spacing * CGFloat(max(subviews.count - 1, 0)) <= width
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let width = proposal.width ?? ideal.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(ideal.count - 1, 0))
        if fitsInRow(width, subviews) {
            return CGSize(width: width, height: ideal.map(\.height).max() ?? 0)
        }
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, +) + spacing * CGFloat(max(heights.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        if fitsInRow(bounds.width, subviews) {
            let w = (bounds.width - spacing * CGFloat(subviews.count - 1)) / CGFloat(subviews.count)
            for (k, v) in subviews.enumerated() {
                v.place(at: CGPoint(x: bounds.minX + CGFloat(k) * (w + spacing), y: bounds.minY), proposal: ProposedViewSize(width: w, height: bounds.height))
            }
        } else {
            var y = bounds.minY
            for v in subviews {
                let h = v.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
                v.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: h))
                y += h + spacing
            }
        }
    }
}
