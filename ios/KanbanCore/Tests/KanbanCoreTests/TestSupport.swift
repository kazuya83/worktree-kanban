import Foundation
import XCTest
@testable import KanbanCore

/// リポジトリの一番上（このファイルの場所から求める。シミュレーターでも Mac のファイルを読める）
let repoRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent() // KanbanCoreTests
    .deletingLastPathComponent() // Tests
    .deletingLastPathComponent() // KanbanCore
    .deletingLastPathComponent() // ios
    .deletingLastPathComponent()

/// テストで使う JS のフォルダ。アプリと同じく、ビルドのときのコピー（ios/scripts/copy-board-rules.sh）でそろえる
func boardRulesDirectory() throws -> URL {
    // copy-board-rules.sh でコピーしたフォルダを渡されたら、それを使う（スクリプトの出力を確かめる）
    if let given = ProcessInfo.processInfo.environment["BOARD_RULES_DIR"], !given.isEmpty {
        return URL(fileURLWithPath: given, isDirectory: true)
    }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BoardRules-test-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    if FileManager.default.fileExists(atPath: dir.appendingPathComponent("chat-model.js").path) { return dir }
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("locales"), withIntermediateDirectories: true)
    // copy-board-rules.sh と同じものを同じ並びに置く（シェルはシミュレーターで動かせないので、ここで同じことをする）
    let files: [(String, String)] = [
        ("renderer/i18n.js", "i18n.js"),
        ("renderer/board-columns.js", "board-columns.js"),
        ("renderer/diff-parse.js", "diff-parse.js"),
        ("mobile/assets/board-model.js", "board-model.js"),
        ("mobile/assets/chat-model.js", "chat-model.js"),
    ]
    for (src, dst) in files {
        try FileManager.default.copyItem(at: repoRoot.appendingPathComponent(src), to: dir.appendingPathComponent(dst))
    }
    let locales = repoRoot.appendingPathComponent("renderer/locales")
    for f in try FileManager.default.contentsOfDirectory(atPath: locales.path) where f.hasSuffix(".js") {
        try FileManager.default.copyItem(at: locales.appendingPathComponent(f), to: dir.appendingPathComponent("locales/\(f)"))
    }
    return dir
}

func fixture(_ name: String) throws -> Data {
    guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures") else {
        throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixtures/\(name) がありません"])
    }
    return try Data(contentsOf: url)
}

/// 条件がそろうまで待つ（actor の状態を見る）
func eventually(timeout: Double = 3, _ check: @escaping () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await check() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await check()
}

// MARK: - 決まった動きをする通信（BoardStore のテスト用）

/// 作り物のホスト。接続ごとの結果を決めておき、届いた要求を記録する
actor ScriptedHost {
    enum ConnectOutcome { case ok, fail, badToken, needsPerson
        /// release() が呼ばれるまで待ってから ok で返す（ペアリングの途中で止めるテスト用）
        case hold }
    var connectOutcomes: [ConnectOutcome] = []
    var connects: [Credential] = []
    var invokes: [(channel: String, arg: JSONValue?)] = []
    var boards: [JSONValue] = []
    var logs: [String: [JSONValue]] = [:]
    /// この channel の返事を返す前に接続を切る
    var dropOn: String?
    var current: ScriptedTransport?
    var transportsMade = 0

    private var held: [CheckedContinuation<Void, Never>] = []
    /// .hold で待っている接続がある
    var isHolding: Bool { !held.isEmpty }

    func setOutcomes(_ o: [ConnectOutcome]) { connectOutcomes = o }

    func hold() async {
        await withCheckedContinuation { held.append($0) }
    }

    /// .hold で待っている接続を進める
    func release() {
        let h = held
        held = []
        h.forEach { $0.resume() }
    }
    func setDropOn(_ c: String?) { dropOn = c }
    func setLogs(_ id: String, _ l: [JSONValue]) { logs[id] = l }

    /// 次の card:logs に答える前に送る card:log（会話を読んでいる途中に届いた発言）
    var logEventsDuringFetch: [JSONValue] = []
    func setLogEventsDuringFetch(_ l: [JSONValue]) { logEventsDuringFetch = l }
    func takeLogEventsDuringFetch() -> [JSONValue] {
        defer { logEventsDuringFetch = [] }
        return logEventsDuringFetch
    }

    func nextOutcome(_ c: Credential) -> ConnectOutcome {
        connects.append(c)
        return connectOutcomes.isEmpty ? .ok : connectOutcomes.removeFirst()
    }

    func made(_ t: ScriptedTransport) {
        current = t
        transportsMade += 1
    }

    func record(_ channel: String, _ arg: JSONValue?) -> (drop: Bool, reply: JSONValue) {
        invokes.append((channel, arg))
        if dropOn == channel {
            dropOn = nil
            return (true, .null)
        }
        switch channel {
        case "board:get":
            let b: JSONValue = ["settings": ["repoPath": "/r"], "cards": [["id": .string("c\(boards.count + 1)"), "status": "todo"]], "n": .number(Double(boards.count))]
            boards.append(b)
            return (false, b)
        case "card:logs":
            return (false, .array(logs[arg?.stringValue ?? ""] ?? []))
        case "card:create":
            return (false, "new-id")
        default:
            return (false, .null)
        }
    }

    func channels() -> [String] { invokes.map(\.channel) }
    func args(_ channel: String) -> [JSONValue?] { invokes.filter { $0.channel == channel }.map(\.arg) }
}

final class ScriptedTransport: BoardTransport, @unchecked Sendable {
    let host: ScriptedHost
    let events: AsyncStream<BoardEvent>
    let cont: AsyncStream<BoardEvent>.Continuation
    private let lock = NSLock()
    private var isClosed = false

    init(host: ScriptedHost) {
        self.host = host
        (events, cont) = AsyncStream<BoardEvent>.makeStream()
    }

    func connect(_ credential: Credential) async throws -> Session {
        await host.made(self)
        switch await host.nextOutcome(credential) {
        case .hold:
            await host.hold()
            if case .pairingCode = credential { return Session(token: "tok-new", port: 17831) }
            return Session()
        case .ok:
            if case .pairingCode = credential { return Session(token: "tok-new", port: 17831) }
            return Session()
        case .fail: throw TransportError.connectFailed("no route")
        case .badToken: throw TransportError.badToken("bad token")
        case .needsPerson: throw NeedsPersonError()
        }
    }

    func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue {
        if lock.withLock({ isClosed }) { throw TransportError.connectionLost }
        let r = await host.record(channel, arg)
        if r.drop {
            drop()
            throw TransportError.connectionLost
        }
        if channel == "card:logs", let id = arg?.stringValue {
            let during = await host.takeLogEventsDuringFetch()
            if !during.isEmpty {
                for e in during { emit(.cardLog(cardId: id, entry: e)) }
                // イベントが BoardStore に届いてから、返事（読む前の履歴）を返す
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return r.reply
    }

    func emit(_ ev: BoardEvent) { cont.yield(ev) }

    /// 接続が切れた（イベントが終わる）
    func drop() {
        lock.withLock { isClosed = true }
        cont.finish()
    }

    func close() async { drop() }
}

/// 待っても直らない失敗（公開鍵が未登録など）
struct NeedsPersonError: UserActionRequiredError, LocalizedError {
    var requiresUserAction: Bool { true }
    var errorDescription: String? { "key not registered" }
}

/// 待ち時間を記録して、すぐ返す
actor SleepRecorder {
    var waits: [Int] = []
    func add(_ s: Int) { waits.append(s) }
}
