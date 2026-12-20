import Foundation

// 設計書の「v1.0で使うチャンネル」の表の操作を、型の付いたメソッドにしたもの。
// 引数の名前と形はホスト（main.js の handle(...)）に合わせる。

/// 承認への答え
public enum PermissionDecision: String, Sendable, Hashable, CaseIterable {
    /// 今回だけ許可
    case allow
    /// このツールを常に許可（確認画面と Face ID を通してから送る）
    case always
    /// 拒否（理由を付けられる）
    case deny
}

/// 新しいタスク（card:create）
public struct NewTask: Sendable, Hashable {
    public var title: String
    public var prompt: String
    /// 作ったらすぐ始める
    public var autoStart: Bool
    /// エージェント（"claude"・"custom:<id>"・"relay:<id>"・"compete:<id>" など。BoardRules.agentChoices の value）
    public var agent: String?
    /// スキルの名前
    public var skill: String?
    /// ファイルを変えずに調べるだけ
    public var readOnly: Bool

    public init(title: String, prompt: String, autoStart: Bool = true, agent: String? = nil, skill: String? = nil, readOnly: Bool = false) {
        self.title = title
        self.prompt = prompt
        self.autoStart = autoStart
        self.agent = agent
        self.skill = skill
        self.readOnly = readOnly
    }

    var arg: JSONValue {
        var o: [String: JSONValue] = ["title": .string(title), "prompt": .string(prompt), "autoStart": .bool(autoStart), "readOnly": .bool(readOnly)]
        if let agent, !agent.isEmpty { o["agent"] = .string(agent) }
        o["skill"] = skill.flatMap { $0.isEmpty ? nil : JSONValue.string($0) } ?? .null
        return .object(o)
    }
}

public extension BoardStore {
    // MARK: 読む

    /// ボードを読み直す（board:get）
    @discardableResult
    func reloadBoard() async throws -> Board? {
        let raw = try await perform("board:get")
        return Board(raw)
    }

    /// 今のリポジトリを切り替える（PC の画面の「今のリポジトリ」も変わる）
    func switchRepo(path: String) async throws {
        try await perform("repo:switchTab", ["path": .string(path)])
    }

    /// 会話のログ（保存はしない）
    func logs(cardId: String) async throws -> [JSONValue] {
        try await perform("card:logs", .string(cardId)).arrayValue ?? []
    }

    /// 差分（git diff の文字列。保存はしない）
    func diff(cardId: String) async throws -> String {
        try await perform("card:diff", .string(cardId)).stringValue ?? ""
    }

    // MARK: 開始・停止・再開・完了・作成

    func startCard(_ id: String) async throws { try await perform("card:start", .string(id)) }
    func stopCard(_ id: String) async throws { try await perform("card:stop", .string(id)) }
    func resumeCard(_ id: String) async throws { try await perform("card:resume", .string(id)) }
    func completeCard(_ id: String) async throws { try await perform("card:complete", .string(id)) }

    /// タスクを作る。作ったカードの id を返す
    @discardableResult
    func createCard(_ task: NewTask) async throws -> String? {
        try await perform("card:create", task.arg).stringValue
    }

    /// expectedRepo（作る画面を開いたときのリポジトリ）に作る。card:create はホストの「今のリポジトリ」に作るので、
    /// 送る直前に今のリポジトリを確かめ、替わっていたら送らずに StoreError.repoChanged で止める。
    /// 確かめてから送るまでの間に、ほかの処理は挟まらない（actor の中で await せずに送り始める）
    @discardableResult
    func createCard(_ task: NewTask, inRepo expectedRepo: String) async throws -> String? {
        let current = self.current.board?.repoPath ?? ""
        guard current == expectedRepo else {
            throw StoreError.repoChanged(expected: expectedRepo, current: current)
        }
        return try await createCard(task)
    }

    // MARK: 話す

    /// 追加の指示（レビュー待ち・完了のタスクに）
    func send(cardId: String, message: String, skill: String? = nil) async throws {
        try await perform("card:send", ["id": .string(cardId), "message": .string(message), "skill": skill.map(JSONValue.string) ?? .null])
    }

    /// 実行中のエージェントに伝える
    func btw(cardId: String, text: String) async throws {
        try await perform("card:btw", ["id": .string(cardId), "text": .string(text)])
    }

    /// 承認に答える（拒否のときは message に理由）
    func answerPermission(cardId: String, reqId: String, decision: PermissionDecision, message: String? = nil) async throws {
        var o: [String: JSONValue] = ["id": .string(cardId), "reqId": .string(reqId), "decision": .string(decision.rawValue)]
        if let message, !message.isEmpty { o["message"] = .string(message) }
        try await perform("card:permission", .object(o))
    }

    /// 質問に答える。answers は質問文がキー。nil なら「答えずに続ける」
    func answerQuestion(cardId: String, reqId: String, answers: [String: String]?) async throws {
        var o: [String: JSONValue] = ["id": .string(cardId), "reqId": .string(reqId)]
        if let answers { o["answers"] = .object(answers.mapValues(JSONValue.string)) }
        try await perform("card:answer", .object(o))
    }

    // MARK: 計画

    /// 計画を OK する（text を渡すと、直した計画で進める）
    func approvePlan(cardId: String, text: String? = nil) async throws {
        var o: [String: JSONValue] = ["id": .string(cardId)]
        if let text { o["text"] = .string(text) }
        try await perform("plan:approve", .object(o))
    }

    /// 計画の直してほしい点を送る
    func revisePlan(cardId: String, feedback: String) async throws {
        try await perform("plan:revise", ["id": .string(cardId), "feedback": .string(feedback)])
    }

    /// 計画をやめる
    func cancelPlan(cardId: String) async throws {
        try await perform("plan:cancel", .string(cardId))
    }

    // MARK: マージ・PR（確認画面と Face ID を通してから呼ぶ）

    /// マージする。push の値はホストがリポジトリの設定として覚え、次に PC でマージするときの初期値になる
    @discardableResult
    func merge(cardId: String, target: String, push: Bool, keep: Bool = false) async throws -> JSONValue {
        try await perform("card:merge", ["id": .string(cardId), "target": .string(target), "push": .bool(push), "keep": .bool(keep)])
    }

    /// PR の題名と本文の下書き
    func prDraft(cardId: String, base: String? = nil) async throws -> PRDraft {
        var o: [String: JSONValue] = ["id": .string(cardId)]
        if let base, !base.isEmpty { o["base"] = .string(base) }
        let v = try await perform("card:prDraft", .object(o))
        return (try? v.decode(PRDraft.self)) ?? PRDraft(title: "", body: "", base: base ?? "")
    }

    /// PR を作る
    @discardableResult
    func createPullRequest(cardId: String, base: String, title: String, body: String) async throws -> JSONValue {
        try await perform("card:pr", ["id": .string(cardId), "base": .string(base), "title": .string(title), "body": .string(body)])
    }

    /// 開いている PR を更新する（ブランチを push する）。マージ先・題名・本文は送らず、ホストが PR のものを使う。
    /// updateOnly: 確認しているあいだに PR が閉じられたら、新しい PR を作らずにホストが止める
    @discardableResult
    func updatePullRequest(cardId: String) async throws -> JSONValue {
        try await perform("card:pr", ["id": .string(cardId), "updateOnly": true])
    }

    // MARK: 通知

    /// 既読にする（ids を省くと今のリポジトリの全部）
    func markNotificationsRead(ids: [String]? = nil) async throws {
        try await perform("notifications:read", ids.map { ["ids": .array($0.map(JSONValue.string))] } ?? .object([:]))
    }

    /// 消す（ids を省くと今のリポジトリの全部）
    func clearNotifications(ids: [String]? = nil) async throws {
        try await perform("notifications:clear", ids.map { ["ids": .array($0.map(JSONValue.string))] } ?? .object([:]))
    }
}
