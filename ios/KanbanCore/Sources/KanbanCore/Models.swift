import Foundation

// ホストの board:get・board:changed で届くボードと、その中のカード。
// 項目は版ごとに増えるので、知らない項目は無視し、欠けた項目は初期値で補う。必須は カードの id と status だけ。
// 型に起こしていない項目も raw に残し、列の振り分け（BoardRules）にはそれを渡す。

/// カードの状態。知らない値は other に入れて、そのまま持つ
public enum CardStatus: Hashable, Sendable, Codable {
    case todo, queued, running, review, failed, done
    case other(String)

    public init(rawValue: String) {
        switch rawValue {
        case "todo": self = .todo
        case "queued": self = .queued
        case "running": self = .running
        case "review": self = .review
        case "failed": self = .failed
        case "done": self = .done
        default: self = .other(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .todo: return "todo"
        case .queued: return "queued"
        case .running: return "running"
        case .review: return "review"
        case .failed: return "failed"
        case .done: return "done"
        case .other(let s): return s
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    /// エージェントが動いている（待機を含む）
    public var isActive: Bool { self == .running || self == .queued }
}

/// 承認の依頼（エージェントがツールを使ってよいか聞いている）
public struct PermissionRequest: Hashable, Sendable, Decodable {
    public var id: String
    public var toolName: String
    public var summary: String
    public var detail: String
    /// 入力の全文を detail に載せきれなかった（「常に許可」は押せなくする）
    public var detailCut: Bool
    public var at: Double

    enum CodingKeys: String, CodingKey { case id, toolName, summary, detail, detailCut, at }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        toolName = c.lenient(String.self, .toolName, default: "")
        summary = c.lenient(String.self, .summary, default: "")
        detail = c.lenient(String.self, .detail, default: "")
        detailCut = c.lenient(Bool.self, .detailCut, default: false)
        at = c.lenient(Double.self, .at, default: 0)
    }

    public init(id: String, toolName: String, summary: String = "", detail: String = "", detailCut: Bool = false, at: Double = 0) {
        self.id = id; self.toolName = toolName; self.summary = summary; self.detail = detail; self.detailCut = detailCut; self.at = at
    }
}

/// エージェントの質問（AskUserQuestion）の1問
public struct Question: Hashable, Sendable, Decodable {
    public struct Option: Hashable, Sendable, Decodable {
        public var label: String
        public var description: String
        enum CodingKeys: String, CodingKey { case label, description }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = c.lenient(String.self, .label, default: "")
            description = c.lenient(String.self, .description, default: "")
        }
        public init(label: String, description: String = "") { self.label = label; self.description = description }
    }

    public var question: String
    public var header: String
    public var options: [Option]
    public var multiSelect: Bool

    enum CodingKeys: String, CodingKey { case question, header, options, multiSelect }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        header = c.lenient(String.self, .header, default: "")
        options = c.lossyArray(Option.self, .options)
        multiSelect = c.lenient(Bool.self, .multiSelect, default: false)
    }

    public init(question: String, header: String = "", options: [Option] = [], multiSelect: Bool = false) {
        self.question = question; self.header = header; self.options = options; self.multiSelect = multiSelect
    }
}

/// 質問の依頼（1回に複数の問いが入る）
public struct QuestionRequest: Hashable, Sendable, Decodable {
    public var id: String
    public var questions: [Question]
    public var at: Double

    enum CodingKeys: String, CodingKey { case id, questions, at }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        questions = c.lossyArray(Question.self, .questions)
        at = c.lenient(Double.self, .at, default: 0)
    }
}

/// 実装の前の計画（人の OK・直す・やめるを待つ）
public struct PlanGate: Hashable, Sendable, Decodable {
    public var state: String
    public var text: String
    public var reason: String
    public var round: Int

    enum CodingKeys: String, CodingKey { case state, text, reason, round }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = c.lenient(String.self, .state, default: "")
        text = c.lenient(String.self, .text, default: "")
        reason = c.lenient(String.self, .reason, default: "")
        round = c.lenient(Int.self, .round, default: 0)
    }
}

/// ボードのカード（タスク・会話）
public struct Card: Hashable, Sendable, Identifiable, Decodable {
    public var id: String
    public var status: CardStatus
    public var title: String
    public var prompt: String
    /// "chat" なら会話（ボードの列には出さない）
    public var kind: String
    public var agent: String
    public var repoPath: String
    public var branch: String
    public var baseBranch: String
    public var createdAt: Double
    public var startedAt: Double
    public var finishedAt: Double
    public var permissions: [PermissionRequest]
    public var questions: [QuestionRequest]
    public var planGate: PlanGate?
    public var specState: String
    public var specQuestions: [Question]
    public var awaitingReply: Bool
    public var interrupted: Bool
    public var mergedInto: [String]
    public var prUrl: String
    public var prState: String
    /// 開いている PR があるか（push すれば更新できる）。閉じた・マージ済みの PR なら、次は新しい PR を作る。
    /// 状態をまだ確かめていない（prState が空）ときは、PC の「PR を更新…」と同じく開いているとみなす
    public var hasOpenPR: Bool { !prUrl.isEmpty && prState != "CLOSED" && prState != "MERGED" }
    public var later: Bool
    public var afterDone: Bool
    public var unread: Bool
    public var costUsd: Double
    /// 届いたままの JSON（JS に渡す・型に起こしていない項目を読む）
    public var raw: JSONValue

    public var isChat: Bool { kind == "chat" }

    public init(from decoder: Decoder) throws {
        let raw = try JSONValue(from: decoder)
        let c = try decoder.container(keyedBy: AnyKey.self)
        let k = AnyKey.init(_:)
        id = try c.decode(String.self, forKey: k("id"))
        status = try c.decode(CardStatus.self, forKey: k("status"))
        title = c.lenient(String.self, k("title"), default: "")
        prompt = c.lenient(String.self, k("prompt"), default: "")
        kind = c.lenient(String.self, k("kind"), default: "")
        agent = c.lenient(String.self, k("agent"), default: "claude")
        repoPath = c.lenient(String.self, k("repoPath"), default: "")
        branch = c.lenient(String.self, k("branch"), default: "")
        baseBranch = c.lenient(String.self, k("baseBranch"), default: "")
        createdAt = c.lenient(Double.self, k("createdAt"), default: 0)
        startedAt = c.lenient(Double.self, k("startedAt"), default: 0)
        finishedAt = c.lenient(Double.self, k("finishedAt"), default: 0)
        permissions = c.lossyArray(PermissionRequest.self, k("permissions"))
        questions = c.lossyArray(QuestionRequest.self, k("questions"))
        planGate = c.lenientOptional(PlanGate.self, k("planGate"))
        specState = c.lenient(String.self, k("specState"), default: "")
        specQuestions = c.lossyArray(Question.self, k("specQuestions"))
        awaitingReply = c.lenient(Bool.self, k("awaitingReply"), default: false)
        interrupted = c.lenient(Bool.self, k("interrupted"), default: false)
        mergedInto = c.lenient([String].self, k("mergedInto"), default: [])
        prUrl = c.lenient(String.self, k("prUrl"), default: "")
        prState = c.lenient(String.self, k("prState"), default: "")
        later = (raw["later"]?.truthy) ?? false
        afterDone = (raw["afterDone"]?.truthy) ?? false
        unread = c.lenient(Bool.self, k("unread"), default: false)
        costUsd = c.lenient(Double.self, k("costUsd"), default: 0)
        self.raw = raw
    }

    /// JSON（raw）から作る。id と status が無ければ nil
    public init?(_ raw: JSONValue) {
        guard let card = try? raw.decode(Card.self) else { return nil }
        self = card
    }
}

/// 画面上部のリポジトリのタブ
public struct RepoTab: Hashable, Sendable, Decodable, Identifiable {
    public var path: String
    public var running: Int
    public var attention: Int
    public var review: Int
    public var noGit: Bool
    public var id: String { path }
    /// フォルダの名前（タブに出す）
    public var name: String { (path as NSString).lastPathComponent.isEmpty ? path : (path as NSString).lastPathComponent }

    enum CodingKeys: String, CodingKey { case path, running, attention, review, noGit }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        running = c.lenient(Int.self, .running, default: 0)
        attention = c.lenient(Int.self, .attention, default: 0)
        review = c.lenient(Int.self, .review, default: 0)
        noGit = c.lenient(Bool.self, .noGit, default: false)
    }
}

/// 通知（右上のベルに貯まるもの）
public struct BoardNotification: Hashable, Sendable, Decodable, Identifiable {
    public var id: String
    public var t: Double
    public var repoPath: String
    public var cardId: String
    public var cardTitle: String
    public var kind: String
    public var title: String
    public var body: String
    public var read: Bool

    enum CodingKeys: String, CodingKey { case id, t, repoPath, cardId, cardTitle, kind, title, body, read }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        t = c.lenient(Double.self, .t, default: 0)
        repoPath = c.lenient(String.self, .repoPath, default: "")
        cardId = c.lenient(String.self, .cardId, default: "")
        cardTitle = c.lenient(String.self, .cardTitle, default: "")
        kind = c.lenient(String.self, .kind, default: "")
        title = c.lenient(String.self, .title, default: "")
        body = c.lenient(String.self, .body, default: "")
        read = c.lenient(Bool.self, .read, default: false)
    }
}

/// 「あなた待ち」の1件（全リポジトリの承認・質問・仕様の確認。ホストの board.inbox）
public struct InboxItem: Hashable, Sendable, Decodable, Identifiable {
    public enum Kind: String, Sendable, Decodable { case permission, question, spec, other }
    public struct CardInfo: Hashable, Sendable, Decodable {
        public var id: String
        public var title: String
        public var repoPath: String
        public var agent: String
        public var status: String
        enum CodingKeys: String, CodingKey { case id, title, repoPath, agent, status }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = c.lenient(String.self, .title, default: "")
            repoPath = c.lenient(String.self, .repoPath, default: "")
            agent = c.lenient(String.self, .agent, default: "")
            status = c.lenient(String.self, .status, default: "")
        }
    }

    public var kind: Kind
    public var key: String
    public var card: CardInfo
    public var reqId: String
    public var toolName: String
    public var summary: String
    public var detail: String
    public var questions: [Question]
    public var at: Double
    public var id: String { key }

    enum CodingKeys: String, CodingKey { case kind, key, card, reqId, toolName, summary, detail, questions, at }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? c.decode(Kind.self, forKey: .kind)) ?? .other
        card = try c.decode(CardInfo.self, forKey: .card)
        reqId = c.lenient(String.self, .reqId, default: "")
        key = c.lenient(String.self, .key, default: "\(kind.rawValue):\(reqId.isEmpty ? card.id : reqId)")
        toolName = c.lenient(String.self, .toolName, default: "")
        summary = c.lenient(String.self, .summary, default: "")
        detail = c.lenient(String.self, .detail, default: "")
        questions = c.lossyArray(Question.self, .questions)
        at = c.lenient(Double.self, .at, default: 0)
    }
}

/// ボード全体（今のリポジトリのカード・タブ・通知・あなた待ち・列の設定）
public struct Board: Hashable, Sendable, Decodable {
    public var cards: [Card]
    /// 今のリポジトリ以外のタブのカード（ホストが重い項目を外して送る。renderer/all-board-model.js の slimCard）
    public var tabCards: [Card]
    public var repoTabs: [RepoTab]
    public var notifications: [BoardNotification]
    public var inbox: [InboxItem]
    /// 今のリポジトリ（settings.repoPath）
    public var repoPath: String
    /// ボードの列の設定（boardColumns.config。無ければ PC 版と同じ4つの列）
    public var columnsConfig: JSONValue?
    public var runningAll: Int
    /// ホストの設定（秘密の項目はホストが外してから送る）
    public var settings: JSONValue
    /// 届いたままの JSON（保存するときはこれを書く）
    public var raw: JSONValue

    public init(from decoder: Decoder) throws {
        let raw = try JSONValue(from: decoder)
        let c = try decoder.container(keyedBy: AnyKey.self)
        let k = AnyKey.init(_:)
        cards = c.lossyArray(Card.self, k("cards"))
        tabCards = c.lossyArray(Card.self, k("tabCards"))
        repoTabs = c.lossyArray(RepoTab.self, k("repoTabs"))
        notifications = c.lossyArray(BoardNotification.self, k("notifications"))
        inbox = c.lossyArray(InboxItem.self, k("inbox"))
        settings = raw["settings"]?.objectValue.map(JSONValue.object) ?? .object([:])
        repoPath = settings["repoPath"]?.stringValue ?? ""
        let cfg = raw["boardColumns"]?["config"]
        columnsConfig = (cfg?.isNull ?? true) ? nil : cfg
        runningAll = c.lenient(Int.self, k("runningAll"), default: 0)
        self.raw = raw
    }

    /// JSON から作る（object でなければ nil）
    public init?(_ raw: JSONValue) {
        guard raw.objectValue != nil, let b = try? raw.decode(Board.self) else { return nil }
        self = b
    }

    public func card(_ id: String) -> Card? { cards.first { $0.id == id } }

    /// 今のリポジトリか、ほかのタブのカード（「あなた待ち」から、切り替えずに開く・答えるとき）
    public func anyCard(_ id: String) -> Card? { card(id) ?? tabCards.first { $0.id == id } }

    /// 人の確認を待っている計画（全部のタブのリポジトリ。会話は除く）。
    /// 計画の承認（plan:approve など）はカードの id だけで送れるので、リポジトリを切り替えずに答えられる
    public var pendingPlans: [Card] {
        var seen = Set<String>()
        return (cards + tabCards).filter { c in
            c.planGate?.state == "pending" && !c.isChat && seen.insert(c.id).inserted
        }
    }

    /// カードの JSON の一覧（BoardRules に渡す。id と status のあるものだけ）
    public var rawCards: JSONValue { .array(cards.map(\.raw)) }

    public var unreadNotificationCount: Int { notifications.filter { !$0.read }.count }
}

/// card:prDraft の返事（PR の題名と本文の下書き）
public struct PRDraft: Hashable, Sendable, Decodable {
    public var title: String
    public var body: String
    public var base: String
    /// AI で書いたか（ひな形やルールがあったとき）
    public var ai: Bool

    enum CodingKeys: String, CodingKey { case title, body, base, ai }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = c.lenient(String.self, .title, default: "")
        body = c.lenient(String.self, .body, default: "")
        base = c.lenient(String.self, .base, default: "")
        ai = c.lenient(Bool.self, .ai, default: false)
    }

    public init(title: String, body: String, base: String, ai: Bool = false) {
        self.title = title; self.body = body; self.base = base; self.ai = ai
    }
}

/// card:merge の返事の見方（ホストの agents.merge）
public enum MergeOutcome {
    /// コンフリクトしてマージを止めたか（返事に conflict が入る。解消は PC で行う）
    public static func conflicted(_ v: JSONValue) -> Bool { v["conflict"]?.truthy ?? false }
}
