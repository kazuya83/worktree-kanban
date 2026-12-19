import Foundation
import JavaScriptCore

/// 列の振り分け・状態のバッジ・会話と差分の整形を、PC 版と同じ JS（ビルドのときにリポジトリからコピーして同梱したもの）を
/// JavaScriptCore で動かして求める。Swift で書き直すと PC 版とずれていくので、決まりはここに持たない。
///
/// 同梱するもの（ios/scripts/copy-board-rules.sh がビルドのときにコピーする。手で複製しない）
/// - renderer/i18n.js・renderer/board-columns.js・renderer/diff-parse.js
/// - mobile/assets/board-model.js・mobile/assets/chat-model.js
/// - renderer/locales/*.js（日本語以外の言葉。日本語以外にしたときに読む）
/// つなぎの bridge.js だけは KanbanCore の中に持つ。外からコードは取り込まない。
public final class BoardRules: @unchecked Sendable {
    /// 読み込む順（あとのファイルは前のファイルの関数を使う）
    public static let scriptFiles = ["i18n.js", "board-columns.js", "diff-parse.js", "board-model.js", "chat-model.js"]
    /// 同梱するときのフォルダの名前（アプリの中の BoardRules/）
    public static let bundleFolder = "BoardRules"

    public enum RulesError: Error, LocalizedError, Equatable {
        case missingScript(String)
        case scriptFailed(String)
        case badResult(String)

        public var errorDescription: String? {
            switch self {
            case .missingScript(let f): return "BoardRules: \(f) が見つかりません（ビルドのときのコピーを確かめてください）"
            case .scriptFailed(let m): return "BoardRules: JS の実行に失敗しました: \(m)"
            case .badResult(let m): return "BoardRules: 結果を読めません: \(m)"
            }
        }
    }

    private let context: JSContext
    private let lock = NSLock()
    private let scriptsDirectory: URL
    private var localesLoaded = false

    /// scriptsDirectory: 5つの JS（と locales/）が入ったフォルダ
    public init(scriptsDirectory: URL) throws {
        self.scriptsDirectory = scriptsDirectory
        guard let ctx = JSContext() else { throw RulesError.scriptFailed("JSContext を作れません") }
        context = ctx
        ctx.name = "BoardRules"
        for name in Self.scriptFiles {
            try evaluate(file: scriptsDirectory.appendingPathComponent(name))
        }
        guard let bridge = Bundle.module.url(forResource: "bridge", withExtension: "js") else {
            throw RulesError.missingScript("bridge.js")
        }
        try evaluate(file: bridge)
    }

    /// アプリに同梱したもので作る
    public static func bundled(in bundle: Bundle = .main) throws -> BoardRules {
        guard let dir = bundle.url(forResource: bundleFolder, withExtension: nil) else {
            throw RulesError.missingScript(bundleFolder)
        }
        return try BoardRules(scriptsDirectory: dir)
    }

    private func evaluate(file url: URL) throws {
        guard let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw RulesError.missingScript(url.lastPathComponent)
        }
        context.exception = nil
        context.evaluateScript(source, withSourceURL: url)
        if let e = context.exception {
            let message = e.toString() ?? "?"
            context.exception = nil
            throw RulesError.scriptFailed("\(url.lastPathComponent): \(message)")
        }
    }

    /// KanbanBridge のメソッドを呼び、文字列の結果を返す
    private func call(_ method: String, _ args: [Any]) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        return try callLocked(method, args)
    }

    private func callLocked(_ method: String, _ args: [Any]) throws -> String {
        context.exception = nil
        guard let bridge = context.objectForKeyedSubscript("KanbanBridge"), !bridge.isUndefined else {
            throw RulesError.scriptFailed("KanbanBridge がありません")
        }
        let v = bridge.invokeMethod(method, withArguments: args)
        if let e = context.exception {
            let message = e.toString() ?? "?"
            context.exception = nil
            throw RulesError.scriptFailed("\(method): \(message)")
        }
        return v?.toString() ?? ""
    }

    private func callJSON<T: Decodable>(_ type: T.Type, _ method: String, _ args: [Any]) throws -> T {
        let s = try call(method, args)
        do {
            return try JSONDecoder().decode(T.self, from: Data(s.utf8))
        } catch {
            throw RulesError.badResult("\(method): \(error)")
        }
    }

    // MARK: - 言葉

    /// 画面の言葉を切り替える（"ja"・"en" など。PC 版の i18n と同じコード）。日本語以外は locales を読む
    @discardableResult
    public func setLanguage(_ code: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        if code != "ja" && !localesLoaded {
            let dir = scriptsDirectory.appendingPathComponent("locales", isDirectory: true)
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".js") }.sorted()
            for f in files { try evaluate(file: dir.appendingPathComponent(f)) }
            localesLoaded = true
        }
        return try callLocked("setLanguage", [code])
    }

    public func language() throws -> String { try call("getLanguage", []) }

    /// PC 版の辞書で訳す（原文の日本語がキー。{name} を vars で埋める）
    public func tr(_ key: String, _ vars: [String: String]? = nil) throws -> String {
        try call("tr", [key, vars.map { JSONValue.object($0.mapValues(JSONValue.string)).jsonString() } ?? ""])
    }

    public func stageLabel(_ stage: String) throws -> String { try call("stageLabel", [stage]) }

    // MARK: - ボード

    /// 列とカードの置き場所・バッジ（スマホ用の画面と同じ決まり）
    public func layout(cards: JSONValue, config: JSONValue?) throws -> BoardLayout {
        try callJSON(BoardLayout.self, "layout", [cards.jsonString(), config?.jsonString() ?? ""])
    }

    public func layout(board: Board) throws -> BoardLayout {
        try layout(cards: board.rawCards, config: board.columnsConfig)
    }

    /// カードごとの置き場所（board-columns.js の placeOf）
    public func places(cards: JSONValue, config: JSONValue?) throws -> [String: Placement?] {
        try callJSON([String: Placement?].self, "places", [cards.jsonString(), config?.jsonString() ?? ""])
    }

    /// layout・places の結果の JSON をそのまま返す（Node での結果と比べるテスト用）
    public func rawCall(_ method: String, _ args: [String]) throws -> String {
        try call(method, args)
    }

    // MARK: - タスクの詳細

    /// 会話の項目（.chat はチャットの表示、.log はツールも含む表示）。項目の形は mobile/assets/chat-model.js のまま
    public func chatItems(logs: [JSONValue], defaultAgent: String, mode: ChatMode = .chat) throws -> [JSONValue] {
        let s = try call("chat", [JSONValue.array(logs).jsonString(), defaultAgent, mode.rawValue])
        return (try? JSONValue(json: s).arrayValue) ?? []
    }

    public func splitTool(_ text: String) throws -> (name: String, args: String) {
        let a = try callJSON([String].self, "splitTool", [text])
        return (a.first ?? "", a.count > 1 ? a[1] : "")
    }

    /// git diff の文字列をファイルごとに分ける（フォルダの順）
    public func parseDiff(_ text: String) throws -> [DiffFile] {
        try callJSON([DiffFile].self, "parseDiff", [text])
    }

    /// 下の入力欄で何をするか
    public func composerMode(card: Card) throws -> ComposerMode {
        ComposerMode(rawValue: try call("composerMode", [card.raw.jsonString()])) ?? .off
    }

    /// タスクを作るときのエージェントの選択肢（settings は board.settings）
    public func agentChoices(settings: JSONValue) throws -> AgentChoices {
        try callJSON(AgentChoices.self, "agentChoices", [settings.jsonString()])
    }

    /// 仕様の確認フォームの答えを、エージェントに送る文章にする（card:send で送る）
    public func specAnswerMessage(questions: [Question], answers: [String: String], note: String = "", auto: Bool = false) throws -> String {
        let qs = JSONValue.array(questions.map { ["question": .string($0.question)] })
        return try call("specAnswerMessage", [qs.jsonString(), JSONValue.object(answers.mapValues(JSONValue.string)).jsonString(), note, auto])
    }
}

// MARK: - 結果の型

public enum ChatMode: String, Sendable { case chat = "final", log = "build" }

/// 下の入力欄で何をするか
public enum ComposerMode: String, Sendable, Decodable, Hashable {
    /// 実行中の作業に差し込む（card:btw）
    case btw
    /// 追加の指示（card:send）
    case send
    /// 送れない
    case off
}

/// カードのそばに出す置き場所
public struct Placement: Decodable, Sendable, Hashable {
    public var col: String
    public var lane: String
    /// 手で動かした置き場所か
    public var manual: Bool
}

/// ボードの列と、カードの置き場所・バッジ
public struct BoardLayout: Decodable, Sendable, Hashable {
    public struct Lane: Decodable, Sendable, Hashable {
        public var id: String
        public var name: String
    }

    public struct Placed: Decodable, Sendable, Hashable {
        public var id: String
        public var lane: String
    }

    public struct Column: Decodable, Sendable, Hashable, Identifiable {
        public var key: String
        public var label: String
        public var stage: String
        public var description: String
        public var lanes: [Lane]
        /// 並べる順のカード（対応が必要なものが上、あとは新しい順。サブタスクは親のすぐ下）
        public var cards: [Placed]
        public var id: String { key }
    }

    /// 状態のバッジ（kind は色分けの種類、text は出す文字）
    public struct Badge: Decodable, Sendable, Hashable {
        public var kind: String
        public var text: String
        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            kind = (try? c.decode(String.self)) ?? ""
            text = (try? c.decode(String.self)) ?? ""
        }
    }

    public struct CardInfo: Decodable, Sendable, Hashable {
        public var column: String
        public var lane: String
        public var badge: Badge
        /// あなたの対応が要るか
        public var needsYou: Bool
        public var composer: ComposerMode
        /// 親が残っているサブタスク
        public var hidden: Bool
        /// 手で動かせる段階（todo → running で開始、review ⇄ done）
        public var moves: [String]
    }

    public var columns: [Column]
    public var cards: [String: CardInfo]
}

/// 差分の1ファイル（renderer/diff-parse.js の parseDiff の形）
public struct DiffFile: Decodable, Sendable, Hashable, Identifiable {
    public struct Line: Decodable, Sendable, Hashable {
        /// add・del・ctx・meta
        public var type: String
        public var text: String
        public var oldNo: Int?
        public var newNo: Int?
    }

    public struct Row: Decodable, Sendable, Hashable {
        /// pair（左右の組）・meta
        public var type: String
        public var left: Line?
        public var right: Line?
        public var text: String?
    }

    public struct Hunk: Decodable, Sendable, Hashable {
        public var header: String
        public var context: String
        public var lines: [Line]
        public var rows: [Row]
    }

    public var path: String
    public var oldPath: String?
    public var newPath: String?
    /// added・deleted・renamed・modified など
    public var status: String
    public var binary: Bool
    public var add: Int
    public var del: Int
    public var hunks: [Hunk]
    public var id: String { path }
}

/// タスクを作るときのエージェントの選択肢
public struct AgentChoices: Decodable, Sendable, Hashable {
    public struct Option: Decodable, Sendable, Hashable, Identifiable {
        public var value: String
        public var label: String
        public var disabled: Bool
        public var id: String { value }
        enum CodingKeys: String, CodingKey { case value, label, disabled }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            value = try c.decode(String.self, forKey: .value)
            label = c.lenient(String.self, .label, default: value)
            disabled = c.lenient(Bool.self, .disabled, default: false)
        }
    }

    public struct Group: Decodable, Sendable, Hashable {
        public var label: String
        public var options: [Option]
    }

    public var groups: [Group]
    /// 最初から選んでおくもの
    public var value: String
}
