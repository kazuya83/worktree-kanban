import SwiftUI
import KanbanCore

// マージ・PR の作成・タスクの作成のシート。
// マージと PR は、確認画面と Face ID を通してから送る（このアプリからホストの PC を操作できるため）。

// MARK: - マージ

struct MergeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let card: Card
    @State private var target = ""
    @State private var push = false
    @State private var keep = false
    @State private var confirming = false

    private var key: String { "merge:\(card.id)" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("ブランチ") { Text(verbatim: card.branch).font(.callout.monospaced()) }
                    TextField("マージ先", text: $target)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                } header: {
                    Text("マージ先")
                }
                Section {
                    Toggle("マージしたら push する", isOn: $push)
                    Toggle("作業用のフォルダを残す", isOn: $keep)
                } footer: {
                    Text("push するかは、このリポジトリの設定として PC にも覚えられ、次に PC でマージするときの初期値になります。")
                }
            }
            .navigationTitle("マージ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("マージ…") { confirming = true }
                        .disabled(target.trimmingCharacters(in: .whitespaces).isEmpty || !model.canOperate || model.isBusy(key))
                }
            }
            .confirmationDialog("マージしますか？", isPresented: $confirming, titleVisibility: .visible) {
                Button("マージする（Face ID）") { merge() }
                Button("キャンセル", role: .cancel) {}
            } message: {
                push ? Text("「\(card.branch)」を「\(target)」にマージして push します。") : Text("「\(card.branch)」を「\(target)」にマージします（push はしません）。")
            }
            .overlay { if model.isBusy(key) { ProgressView().controlSize(.large) } }
        }
        .onAppear {
            if target.isEmpty { target = card.baseBranch.isEmpty ? "main" : card.baseBranch }
            push = model.board?.settings["pushAfterMerge"]?.boolValue ?? false
        }
    }

    private func merge() {
        let id = card.id
        let t = target.trimmingCharacters(in: .whitespaces)
        let p = push
        let k = keep
        Task {
            let ok = await model.runAuthenticated(key, reason: String(localized: "タスクをマージします")) {
                try await $0.merge(cardId: id, target: t, push: p, keep: k)
            }
            if ok { dismiss() }
        }
    }
}

// MARK: - PR

/// card:prDraft で下書きを読み、題名と本文を直してから card:pr で作る
struct PRSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let card: Card
    @State private var base = ""
    @State private var title = ""
    @State private var bodyText = ""
    @State private var loadingDraft = false
    @State private var confirming = false

    private var key: String { "pr:\(card.id)" }

    var body: some View {
        NavigationStack {
            Form {
                Section("マージ先") {
                    HStack {
                        TextField("main", text: $base)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                        Button("下書きを読み直す") { Task { await loadDraft() } }
                            .font(.footnote)
                            .disabled(loadingDraft || !model.canOperate)
                    }
                }
                Section("題名") {
                    TextField("題名", text: $title, axis: .vertical)
                        .lineLimit(1...3)
                }
                Section("本文") {
                    TextEditor(text: $bodyText)
                        .font(.callout.monospaced())
                        .frame(minHeight: 220)
                }
            }
            .overlay { if loadingDraft || model.isBusy(key) { ProgressView().controlSize(.large) } }
            .navigationTitle("PR を作る")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("作る…") { confirming = true }
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || loadingDraft || !model.canOperate || model.isBusy(key))
                }
            }
            .confirmationDialog("PR を作りますか？", isPresented: $confirming, titleVisibility: .visible) {
                Button("PR を作る（Face ID）") { create() }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("「\(card.branch)」を push して、「\(base)」への PR を作ります。")
            }
        }
        .task {
            if base.isEmpty { base = card.baseBranch.isEmpty ? "main" : card.baseBranch }
            await loadDraft()
        }
    }

    private func loadDraft() async {
        loadingDraft = true
        defer { loadingDraft = false }
        let id = card.id
        let b = base
        guard let d = await model.fetch({ try await $0.prDraft(cardId: id, base: b) }) else { return }
        title = d.title
        bodyText = d.body
        if !d.base.isEmpty { base = d.base }
    }

    private func create() {
        let id = card.id
        let b = base.trimmingCharacters(in: .whitespaces)
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = bodyText
        Task {
            let ok = await model.runAuthenticated(key, reason: String(localized: "PR を作ります")) {
                try await $0.createPullRequest(cardId: id, base: b, title: t, body: body)
            }
            if ok { dismiss() }
        }
    }
}

// MARK: - タスクの作成

struct NewTaskView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var prompt = ""
    @State private var agent = ""
    @State private var skill = ""
    @State private var skills: [String] = []
    @State private var autoStart = true
    @State private var readOnly = false
    @State private var choices: AgentChoices?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("題名（省くと指示から付けます）", text: $title)
                    TextField("指示", text: $prompt, axis: .vertical)
                        .lineLimit(5...12)
                        .accessibilityIdentifier("prompt")
                } footer: {
                    Text("音声で入れるときは、キーボードのマイクを使ってください。")
                }
                Section {
                    if let choices {
                        Picker("エージェント", selection: $agent) {
                            ForEach(choices.groups, id: \.label) { g in
                                Section {
                                    ForEach(g.options) { o in
                                        Text(verbatim: o.label).tag(o.value)
                                            .selectionDisabled(o.disabled)
                                    }
                                } header: {
                                    Text(verbatim: g.label)
                                }
                            }
                        }
                    }
                    if skills.isEmpty {
                        TextField("スキル（任意）", text: $skill)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        Picker("スキル", selection: $skill) {
                            Text("なし").tag("")
                            ForEach(skills, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                    }
                }
                Section {
                    Toggle("すぐ始める", isOn: $autoStart)
                    Toggle("調べるだけ（ファイルを変えない）", isOn: $readOnly)
                } footer: {
                    if let b = model.board {
                        Text("「\(model.repoName(b.repoPath))」に作ります。")
                    }
                }
            }
            .navigationTitle("新しいタスク")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("作る") { create() }
                        .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.canOperate || model.isBusy("create"))
                }
            }
        }
        .task {
            if let s = model.board?.settings, let c = try? model.rules?.agentChoices(settings: s) {
                choices = c
                if agent.isEmpty { agent = c.value }
            }
            await loadSkills()
        }
        .onChange(of: agent) { _, _ in Task { await loadSkills() } }
    }

    /// スキルの一覧（ホストが skills:list に答えないときは、名前を手で入れる）
    private func loadSkills() async {
        let a = agent
        let list = await model.fetchQuietly { try await $0.perform("skills:list", a.isEmpty ? nil : ["agent": .string(a)]) }
        skills = (list?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }
        if !skill.isEmpty, !skills.isEmpty, !skills.contains(skill) { skill = "" }
    }

    private func create() {
        let task = NewTask(
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            autoStart: autoStart,
            agent: agent.isEmpty ? nil : agent,
            skill: skill.isEmpty ? nil : skill,
            readOnly: readOnly
        )
        Task {
            if await model.run("create", { try await $0.createCard(task) }) { dismiss() }
        }
    }
}
