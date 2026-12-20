import Foundation

/// PC なしで全画面を触れるデモ（App Store の審査・初めての人の試用）。
/// 作り物のボードと会話・差分・承認・質問・計画・仕様の確認を持ち、操作するとホストと同じように board:changed・card:log を出す。
/// 状態は DemoHost が持つので、つなぎ直しても（BoardStore が DemoTransport を作り直しても）続きから触れる。
public final class DemoTransport: BoardTransport, @unchecked Sendable {
    public let host: DemoHost
    public let events: AsyncStream<BoardEvent>
    private let continuation: AsyncStream<BoardEvent>.Continuation
    private let lock = NSLock()
    private var listenerId: UUID?
    private var closed = false

    public init(host: DemoHost) {
        self.host = host
        (events, continuation) = AsyncStream<BoardEvent>.makeStream()
    }

    /// BoardStore に渡す作り方（同じ DemoHost を使い回す）
    public static func factory(host: DemoHost) -> BoardStore.TransportFactory {
        { DemoTransport(host: host) }
    }

    public func connect(_ credential: Credential) async throws -> Session {
        if isClosed { throw TransportError.notConnected }
        let cont = continuation
        let id = await host.addListener { ev in cont.yield(ev) }
        lock.withLock { listenerId = id }
        switch credential {
        case .pairingCode(let code):
            guard code.count == 6, code.allSatisfy(\.isNumber) else {
                throw TransportError.pairingFailed(CoreText.pick(ja: "ペアリングコードが違うか、期限切れです", en: "The pairing code is wrong or has expired"))
            }
            return Session(token: DemoHost.token, port: 17831)
        case .token:
            return Session(token: nil, port: 17831)
        }
    }

    public func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue {
        if isClosed { throw TransportError.notConnected }
        return try await host.invoke(channel, arg)
    }

    public func close() async {
        let id: UUID? = lock.withLock {
            closed = true
            defer { listenerId = nil }
            return listenerId
        }
        if let id { await host.removeListener(id) }
        continuation.finish()
    }

    private var isClosed: Bool { lock.withLock { closed } }
}

/// デモのホスト（作り物のボードを持ち、操作に応える）
public actor DemoHost {
    public static let token = "demo-token"

    /// エージェントが返事をするまでの秒数（テストでは 0）
    private let replyDelay: Double
    private let ja: Bool
    private var repoPath: String
    private let repos: [String]
    private var cards: [JSONValue]
    private var logs: [String: [JSONValue]]
    private var diffs: [String: String]
    private var notifications: [JSONValue]
    private var listeners: [UUID: @Sendable (BoardEvent) -> Void] = [:]
    private var seq = 0
    private var clock: Double

    /// language: "ja" か "en"。replyDelay: エージェントが返事をするまでの秒数
    public init(language: String = CoreText.languageCode, replyDelay: Double = 2.0, now: Date = Date()) {
        self.ja = language == "ja"
        self.replyDelay = replyDelay
        let base = "/Users/demo/work"
        repos = ["\(base)/shop-app", "\(base)/blog"]
        repoPath = repos[0]
        clock = (now.timeIntervalSince1970 * 1000).rounded()
        cards = []
        logs = [:]
        diffs = [:]
        notifications = []
        let seed = DemoSeed(ja: ja, repos: repos, now: clock)
        cards = seed.cards
        logs = seed.logs
        diffs = seed.diffs
        notifications = seed.notifications
    }

    private func L(_ j: String, _ e: String) -> String { ja ? j : e }

    // MARK: - 聞き手

    func addListener(_ f: @escaping @Sendable (BoardEvent) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = f
        return id
    }

    func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }

    private func emit(_ ev: BoardEvent) {
        for f in listeners.values { f(ev) }
    }

    private func changed() {
        emit(.boardChanged(board()))
    }

    // MARK: - ボード

    /// ホストの board:get と同じ形
    public func board() -> JSONValue {
        let mine = cards.filter { $0["repoPath"]?.stringValue == repoPath }
        let tabs: [JSONValue] = repos.map { p in
            let cs = cards.filter { $0["repoPath"]?.stringValue == p }
            let status = { (c: JSONValue) in c["status"]?.stringValue ?? "" }
            return [
                "path": .string(p),
                "running": .number(Double(cs.filter { ["running", "queued"].contains(status($0)) }.count)),
                "attention": .number(Double(cs.filter { ($0["questions"]?.arrayValue?.isEmpty == false) || ($0["permissions"]?.arrayValue?.isEmpty == false) }.count)),
                "review": .number(Double(cs.filter { ["review", "failed"].contains(status($0)) && $0["kind"]?.stringValue != "chat" }.count)),
            ]
        }
        let running = cards.filter { $0["status"]?.stringValue == "running" }.count
        // 今のリポジトリ以外のタブのカード（ホストと同じく重い項目を外す。renderer/all-board-model.js の slimCard）
        let heavy: Set<String> = ["prompt", "lastText", "lastPromptSent", "sessions", "btw", "activity"]
        let others: [JSONValue] = cards.filter { c in
            let p = c["repoPath"]?.stringValue ?? ""
            return p != repoPath && repos.contains(p)
        }.map { c in
            guard var o = c.objectValue else { return c }
            for k in heavy { o.removeValue(forKey: k) }
            return .object(o)
        }
        return [
            "settings": [
                "repoPath": .string(repoPath),
                "repoTabs": .array(repos.map(JSONValue.string)),
                "enabledAgents": ["claude", "codex"],
                "defaultAgent": "claude",
            ],
            "repoTabs": .array(tabs),
            "cards": .array(mine),
            "tabCards": .array(others),
            "notifications": .array(notifications.filter { $0["repoPath"]?.stringValue == repoPath }),
            "inbox": .array(inbox()),
            "boardColumns": ["config": .null, "exists": false],
            "runningAll": .number(Double(running)),
        ]
    }

    /// デモのギャラリー（ダークモードのタスクにだけ成果物がある）
    struct DemoGalleryFile {
        var src: String, key: String, name: String, path: String, kind: String, mediaType: String, at: Double, data: String?
    }

    static func galleryFiles(for cardId: String, ja: Bool = true) -> [DemoGalleryFile] {
        guard cardId == "demo-dark" else { return [] }
        let t = 1_766_100_000_000.0
        return [
            DemoGalleryFile(src: "file", key: "docs/dark-preview.gif", name: "dark-preview.gif", path: "docs/dark-preview.gif", kind: "gif", mediaType: "image/gif", at: t, data: DemoMedia.testGIF),
            DemoGalleryFile(src: "vc", key: "0", name: ja ? "画面の比較: /settings" : "Screen comparison: /settings", path: "/settings", kind: "screen", mediaType: "image/png", at: t - 60_000, data: DemoMedia.gradientPNG),
            DemoGalleryFile(src: "file", key: "docs/color-bars.png", name: "color-bars.png", path: "docs/color-bars.png", kind: "image", mediaType: "image/png", at: t - 120_000, data: DemoMedia.barsPNG),
            DemoGalleryFile(src: "file", key: "docs/demo.mp4", name: "demo.mp4", path: "docs/demo.mp4", kind: "video", mediaType: "video/mp4", at: t - 180_000, data: nil),
        ]
    }

    /// 全リポジトリの承認・質問・仕様の確認（src/inbox.js の collect と同じ形。古い順）
    private func inbox() -> [JSONValue] {
        var out: [(Double, JSONValue)] = []
        for c in cards {
            guard let id = c["id"]?.stringValue else { continue }
            let info: JSONValue = ["id": .string(id), "title": c["title"] ?? "", "repoPath": c["repoPath"] ?? "", "agent": c["agent"] ?? "", "status": c["status"] ?? ""]
            for r in c["permissions"]?.arrayValue ?? [] {
                let rid = r["id"]?.stringValue ?? ""
                let at = r["at"]?.doubleValue ?? 0
                out.append((at, ["kind": "permission", "key": .string("p:\(rid)"), "card": info, "reqId": .string(rid), "toolName": r["toolName"] ?? "", "summary": r["summary"] ?? "", "detail": r["detail"] ?? "", "at": .number(at)]))
            }
            for r in c["questions"]?.arrayValue ?? [] {
                let rid = r["id"]?.stringValue ?? ""
                let at = r["at"]?.doubleValue ?? 0
                out.append((at, ["kind": "question", "key": .string("q:\(rid)"), "card": info, "reqId": .string(rid), "questions": r["questions"] ?? [], "at": .number(at)]))
            }
            let st = c["status"]?.stringValue ?? ""
            if c["specState"]?.stringValue == "pending", st == "review" || st == "failed", let qs = c["specQuestions"]?.arrayValue, !qs.isEmpty {
                let at = c["finishedAt"]?.doubleValue ?? 0
                out.append((at, ["kind": "spec", "key": .string("s:\(id)"), "card": info, "questions": .array(qs), "at": .number(at)]))
            }
        }
        return out.sorted { $0.0 < $1.0 }.map(\.1)
    }

    // MARK: - 操作

    public func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue {
        let id = arg?["id"]?.stringValue ?? arg?.stringValue ?? ""
        switch channel {
        case "board:get":
            return board()
        case "repo:switchTab":
            guard let p = arg?["path"]?.stringValue, repos.contains(p) else { throw TransportError.remote(L("そのリポジトリはありません", "No such repository")) }
            repoPath = p
            changed()
            return .null
        case "card:logs":
            return .array(logs[id] ?? [])
        case "card:diff":
            _ = try must(id)
            return .string(diffs[id] ?? "")
        case "gallery:list":
            // gallery.js の list と同じ形（そのタスクの分だけ。新しい順）
            let c = try must(id)
            let title = c["title"]?.stringValue ?? ""
            let items: [JSONValue] = DemoHost.galleryFiles(for: id, ja: ja).map { f in
                ["id": .string("\(id)|\(f.src)|\(f.key)"), "cardId": .string(id), "cardTitle": .string(title), "src": .string(f.src), "key": .string(f.key),
                 "name": .string(f.name), "path": .string(f.path), "kind": .string(f.kind), "mediaType": .string(f.mediaType),
                 "at": .number(f.at), "size": f.data.map { .number(Double($0.count * 3 / 4)) } ?? .number(48_000_000)]
            }
            return ["items": .array(items), "cards": [], "truncated": false]
        case "gallery:read":
            // id は "<カード>|<src>|<key>"
            let gid = arg?.stringValue ?? ""
            let cardId = String(gid.split(separator: "|").first ?? "")
            guard let f = DemoHost.galleryFiles(for: cardId, ja: ja).first(where: { "\(cardId)|\($0.src)|\($0.key)" == gid }) else {
                throw TransportError.remote(L("ファイルが見つかりません", "File not found"))
            }
            if let data = f.data {
                return ["mediaType": .string(f.mediaType), "kind": .string(f.kind), "size": .number(Double(data.count * 3 / 4)), "data": .string(data)]
            }
            return ["mediaType": .string(f.mediaType), "kind": .string(f.kind), "size": .number(48_000_000), "tooBig": true]
        case "card:start", "card:resume":
            try update(id) { c in
                c.set("status", "running")
                c.set("interrupted", nil)
                c.set("startedAt", .number(self.now()))
            }
            log(id, ["kind": "notice", "text": .string(L("エージェントが作業を始めました", "The agent started working"))])
            changed()
            finishLater(id, reply: L("作業が終わりました。変更をレビューしてください。", "Done. Please review the changes."))
            return .null
        case "card:stop":
            try update(id) { c in
                c.set("status", "review")
                c.set("interrupted", true)
            }
            changed()
            return .null
        case "card:complete":
            try update(id) { c in
                c.set("status", "done")
                c.set("manualDone", true)
                c.set("finishedAt", .number(self.now()))
            }
            changed()
            return .null
        case "card:create":
            let title = arg?["title"]?.stringValue ?? ""
            let prompt = arg?["prompt"]?.stringValue ?? ""
            guard !(title.isEmpty && prompt.isEmpty) else { throw TransportError.remote(L("題名か指示を入れてください", "Enter a title or instructions")) }
            seq += 1
            let newId = "demo-new-\(seq)"
            let agent = arg?["agent"]?.stringValue.flatMap { ["claude", "codex"].contains($0) ? $0 : nil } ?? "claude"
            cards.append([
                "id": .string(newId), "title": .string(title.isEmpty ? String(prompt.prefix(40)) : title), "prompt": .string(prompt),
                "status": "todo", "agent": .string(agent), "repoPath": .string(repoPath), "createdAt": .number(now()),
                "branch": .string("agent/\(newId)"),
            ])
            logs[newId] = [["kind": "user", "text": .string(prompt), "t": .number(now())]]
            changed()
            if arg?["autoStart"]?.boolValue == true { _ = try await invoke("card:start", .string(newId)) }
            return .string(newId)
        case "card:send", "card:btw":
            let text = arg?["message"]?.stringValue ?? arg?["text"]?.stringValue ?? ""
            guard !text.isEmpty else { throw TransportError.remote(L("メッセージが空です", "The message is empty")) }
            _ = try must(id)
            log(id, ["kind": "user", "text": .string(text), "t": .number(now())])
            if channel == "card:send" {
                try update(id) { c in
                    c.set("status", "running")
                    c.set("awaitingReply", nil)
                    c.set("specState", nil)
                    c.set("specQuestions", nil)
                }
                changed()
                finishLater(id, reply: L("指示のとおりに直しました。", "I made the changes you asked for."))
            }
            return .null
        case "card:permission":
            let req = arg?["reqId"]?.stringValue ?? ""
            let decision = arg?["decision"]?.stringValue ?? ""
            guard ["allow", "always", "deny"].contains(decision) else { throw TransportError.remote(L("答えが分かりません", "Unknown decision")) }
            try removeRequest(id, key: "permissions", reqId: req)
            log(id, ["kind": "notice", "text": .string(decision == "deny" ? L("ツールの使用を拒否しました", "Tool use was denied") : L("ツールの使用を許可しました", "Tool use was allowed"))])
            changed()
            return .null
        case "card:answer":
            let req = arg?["reqId"]?.stringValue ?? ""
            try removeRequest(id, key: "questions", reqId: req)
            let answers = arg?["answers"]?.objectValue ?? [:]
            let text = answers.isEmpty ? L("（答えずに続ける）", "(Continue without answering)") : answers.sorted { $0.key < $1.key }.map { "\($0.key) → \($0.value.stringValue ?? "")" }.joined(separator: "\n")
            log(id, ["kind": "user", "text": .string(text), "t": .number(now())])
            changed()
            return .null
        case "plan:approve":
            try update(id) { c in
                c.set("planGate", ["state": "approved", "text": c["planGate"]?["text"] ?? "", "round": c["planGate"]?["round"] ?? 0])
                c.set("status", "running")
            }
            log(id, ["kind": "user", "text": .string(L("計画を OK しました", "Plan approved")), "t": .number(now())])
            changed()
            finishLater(id, reply: L("計画どおりに実装しました。", "Implemented as planned."))
            return .null
        case "plan:revise":
            let fb = arg?["feedback"]?.stringValue ?? ""
            try update(id) { c in
                let round = (c["planGate"]?["round"]?.intValue ?? 0) + 1
                let text = (c["planGate"]?["text"]?.stringValue ?? "") + "\n\n" + self.L("（直した点: \(fb)）", "(Revised: \(fb))")
                c.set("planGate", ["state": "pending", "text": .string(text), "round": .number(Double(round))])
            }
            log(id, ["kind": "user", "text": .string(fb), "t": .number(now())])
            changed()
            return .null
        case "plan:cancel":
            try update(id) { c in
                c.set("planGate", ["state": "cancelled", "text": c["planGate"]?["text"] ?? ""])
            }
            changed()
            return .null
        case "card:merge":
            let target = arg?["target"]?.stringValue ?? "main"
            try update(id) { c in
                c.set("status", "done")
                c.set("mergedInto", [.string(target)])
                c.set("finishedAt", .number(self.now()))
            }
            notify(id, kind: "merged", title: L("マージしました", "Merged"), body: target)
            changed()
            return ["ok": true, "target": .string(target)]
        case "card:prDraft":
            let c = try must(id)
            let title = c["title"]?.stringValue ?? ""
            return ["title": .string(title), "body": .string(L("## 変更点\n- \(title)\n\n## 確かめたこと\n- テストが通る", "## Changes\n- \(title)\n\n## Testing\n- Tests pass")), "base": .string(arg?["base"]?.stringValue ?? "main"), "ai": false]
        case "card:pr":
            // 開いている PR があれば push して更新するだけ（ホストと同じ）
            if let c = try? must(id), let open = c["prUrl"]?.stringValue, !open.isEmpty, c["prState"]?.stringValue == "OPEN" {
                return ["url": .string(open), "created": false]
            }
            if arg?["updateOnly"]?.boolValue == true {
                throw TransportError.remote(L("PR は閉じているかマージ済みなので、更新しませんでした。新しい PR を作るときは「PR を作る」を押してください", "The pull request is closed or merged, so it was not updated. Use “Create pull request” to make a new one."))
            }
            let url = "https://github.com/demo/shop-app/pull/\(42 + seq)"
            seq += 1
            try update(id) { c in
                c.set("prUrl", .string(url))
                c.set("prState", "OPEN")
            }
            notify(id, kind: "pr", title: L("PR を作りました", "Pull request created"), body: url)
            changed()
            return ["url": .string(url)]
        case "notifications:read", "notifications:clear":
            let ids = arg?["ids"]?.arrayValue?.compactMap(\.stringValue)
            let hit = { (n: JSONValue) in n["repoPath"]?.stringValue == self.repoPath && (ids == nil || ids!.contains(n["id"]?.stringValue ?? "")) }
            if channel == "notifications:read" {
                notifications = notifications.map { n in
                    guard hit(n) else { return n }
                    var m = n
                    m.set("read", true)
                    return m
                }
            } else {
                notifications.removeAll(where: hit)
            }
            changed()
            return .null
        default:
            throw TransportError.remote(L("この操作は遠隔では使えません: \(channel)", "This operation is not available remotely: \(channel)"))
        }
    }

    // MARK: - 手助け

    private func now() -> Double {
        clock += 1000
        return clock
    }

    private func index(_ id: String) -> Int? {
        cards.firstIndex { $0["id"]?.stringValue == id }
    }

    private func must(_ id: String) throws -> JSONValue {
        guard let i = index(id) else { throw TransportError.remote(L("タスクが見つかりません", "Task not found")) }
        return cards[i]
    }

    private func update(_ id: String, _ f: (inout JSONValue) -> Void) throws {
        guard let i = index(id) else { throw TransportError.remote(L("タスクが見つかりません", "Task not found")) }
        f(&cards[i])
    }

    private func removeRequest(_ id: String, key: String, reqId: String) throws {
        try update(id) { c in
            let list = c[key]?.arrayValue ?? []
            c.set(key, .array(list.filter { $0["id"]?.stringValue != reqId }))
        }
    }

    private func log(_ id: String, _ entry: JSONValue) {
        var e = entry
        if e["t"] == nil { e.set("t", .number(now())) }
        logs[id, default: []].append(e)
        emit(.cardLog(cardId: id, entry: e))
    }

    private func notify(_ id: String, kind: String, title: String, body: String) {
        seq += 1
        let card = (try? must(id)) ?? .null
        notifications.insert([
            "id": .string("demo-n\(seq)"), "t": .number(now()), "repoPath": card["repoPath"] ?? .string(repoPath), "cardId": .string(id),
            "cardTitle": card["title"] ?? "", "kind": .string(kind), "title": .string(title), "body": .string(body), "read": false,
        ], at: 0)
    }

    /// 少し待ってから、エージェントが返事をしてレビュー待ちにする
    private func finishLater(_ id: String, reply: String) {
        let delay = replyDelay
        Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            self.finish(id, reply: reply)
        }
    }

    private func finish(_ id: String, reply: String) {
        guard let i = index(id), cards[i]["status"]?.stringValue == "running" else { return }
        cards[i].set("status", "review")
        cards[i].set("finishedAt", .number(now()))
        if diffs[id] == nil { diffs[id] = DemoSeed.sampleDiff }
        log(id, ["kind": "text", "text": .string(reply), "agent": cards[i]["agent"] ?? "claude"])
        notify(id, kind: "review", title: L("レビュー待ちになりました", "Ready for review"), body: cards[i]["title"]?.stringValue ?? "")
        changed()
    }
}
