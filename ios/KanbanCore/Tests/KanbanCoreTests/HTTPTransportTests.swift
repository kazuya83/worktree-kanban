import Foundation
import XCTest
@testable import KanbanCore

// Cloudflare 経由の通信（HTTPTransport）を、Node で立てた本物の MobileServer（src/mobile-server.js）とつないで確かめる。
// トンネルは使わず 127.0.0.1 につなぐ（ios/scripts/mobile-server-harness.js）。node が無いマシンでは飛ばす。

#if os(macOS)
/// 子プロセスの標準出力を1行ずつ受け取る
private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []

    init(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.lock.withLock {
                self.buffer.append(d)
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    self.lines.append(String(decoding: self.buffer[self.buffer.startIndex..<nl], as: UTF8.self))
                    self.buffer = Data(self.buffer[self.buffer.index(after: nl)...])
                }
            }
        }
    }

    func next(timeout: TimeInterval = 15) async throws -> String {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let l: String = lock.withLock({ lines.isEmpty ? nil : lines.removeFirst() }) { return l }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "Lines", code: 1, userInfo: [NSLocalizedDescriptionKey: "子プロセスから返事がありません"])
    }
}

/// Node で立てた本物の MobileServer
private final class NodeMobileServer: @unchecked Sendable {
    let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let lines: Lines
    private(set) var port = 0
    private(set) var pairCode = ""

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private init() throws {
        lines = Lines(stdout.fileHandleForReading)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", repoRoot.appendingPathComponent("ios/scripts/mobile-server-harness.js").path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin"
        process.environment = env
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    static func start() async throws -> NodeMobileServer {
        let s: NodeMobileServer
        do { s = try NodeMobileServer() } catch { throw XCTSkip("node を起動できません: \(error)") }
        let first: String
        do { first = try await s.lines.next() } catch {
            s.stop()
            throw XCTSkip("node で MobileServer を立てられません")
        }
        let v = try JSONValue(json: first)
        s.port = v["port"]?.intValue ?? 0
        s.pairCode = v["pairCode"]?.stringValue ?? ""
        return s
    }

    func newCode() async throws -> String {
        try send("code")
        pairCode = try JSONValue(json: try await lines.next())["pairCode"]?.stringValue ?? ""
        return pairCode
    }

    /// つないだ端末を全部消す（トークンが無効になる）
    func clearDevices() async throws {
        try send("clear")
        _ = try await lines.next()
    }

    private func send(_ cmd: String) throws {
        try stdin.fileHandleForWriting.write(contentsOf: Data((cmd + "\n").utf8))
    }

    func stop() {
        try? stdin.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
}

/// テストの間、1つの Node を使い回す（node の起動に数秒かかるため）。呼ぶたびに新しいコードを出しておく
private actor SharedMobileServer {
    static let instance = SharedMobileServer()
    private var server: NodeMobileServer?

    func get() async throws -> NodeMobileServer {
        if let s = server, s.process.isRunning {
            _ = try await s.newCode()
            return s
        }
        let s = try await NodeMobileServer.start()
        server = s
        return s
    }
}

#endif

final class HTTPTransportTests: XCTestCase {
    // MARK: - QR コードのリンク

    func testPairLinkReadsTheQRCodeURL() throws {
        let link = try XCTUnwrap(MobilePairLink(string: "https://Abc-Def.trycloudflare.com/#pair=K7QH4M2X"))
        XCTAssertEqual(link.baseURL.absoluteString, "https://abc-def.trycloudflare.com")
        XCTAssertEqual(link.code, "K7QH4M2X")
        // 名前付きトンネル（ポート・パス・ほかの # の値つき）
        let named = try XCTUnwrap(MobilePairLink(string: "  https://kanban.example.com:8443/some/path?x=1#a=b&pair=AB%20CD  "))
        XCTAssertEqual(named.baseURL.absoluteString, "https://kanban.example.com:8443")
        XCTAssertEqual(named.code, "AB CD")
        XCTAssertNil(named.pcId, "前の版の PC の QR には目印が無い")
        // PC の目印（pc=）
        let withPc = try XCTUnwrap(MobilePairLink(string: "https://abc.trycloudflare.com/#pair=K7QH4M2X&pc=0b6f%2D11"))
        XCTAssertEqual(withPc.code, "K7QH4M2X")
        XCTAssertEqual(withPc.pcId, "0b6f-11")
        XCTAssertNil(MobilePairLink(string: "https://abc.trycloudflare.com/#pair=K7QH4M2X&pc=")?.pcId, "空の目印は無いものとして読む")
    }

    func testPairLinkRejectsOtherQRCodes() {
        XCTAssertNil(MobilePairLink(string: "http://abc.trycloudflare.com/#pair=K7QH4M2X"), "https でないものは読まない")
        XCTAssertNil(MobilePairLink(string: "https://abc.trycloudflare.com/"), "コードの無い URL")
        XCTAssertNil(MobilePairLink(string: "https://abc.trycloudflare.com/#pair="))
        XCTAssertNil(MobilePairLink(string: "WIFI:S:home;T:WPA;P:secret;;"), "ほかの QR コード")
        XCTAssertNil(MobilePairLink(string: ""))
    }

    #if os(macOS)
    // MARK: - 本物の MobileServer とつなぐ

    func testPairsReadsTheBoardAndKnowsWhichOperationsAreAllowed() async throws {
        let server = try await SharedMobileServer.instance.get()
        let t = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        defer { Task { await t.close() } }
        let session = try await t.connect(.pairingCode(server.pairCode))
        XCTAssertFalse((session.token ?? "").isEmpty, "ペアリングでトークンをもらう")
        XCTAssertEqual(session.pcId, "harness-pc", "PC の目印を受け取る（同じ PC の接続先をまとめるのに使う）")
        let channels = try XCTUnwrap(session.channels)
        XCTAssertTrue(channels.contains("board:get"))
        XCTAssertTrue(channels.contains("card:permission"))
        XCTAssertTrue(channels.contains("card:merge"), "Cloudflare 経由でもマージできる")
        XCTAssertTrue(channels.contains("card:pr"))
        XCTAssertTrue(channels.contains("card:complete"))
        XCTAssertFalse(channels.contains("card:discard"), "タスクの破棄は PC で行う")

        let board = try await t.invoke("board:get", nil)
        XCTAssertEqual(board["cards"]?.arrayValue?.count, 2)
        XCTAssertEqual(board["cards"]?.arrayValue?[1]["title"]?.stringValue, "決済の不具合を直す🙂", "日本語と絵文字がそのまま届く")
        XCTAssertNil(board["settings"]?["remotePairTokens"], "秘密の設定はホストが外して送る")
    }

    func testEventsArriveByPolling() async throws {
        let server = try await SharedMobileServer.instance.get()
        let t = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        _ = try await t.connect(.pairingCode(server.pairCode))
        // 最初のポーリング（いまの番号を受け取る）が済むのを少し待つ
        try await Task.sleep(nanoseconds: 300_000_000)
        let collected = Task { () -> [BoardEvent] in
            var out: [BoardEvent] = []
            for await ev in t.events {
                out.append(ev)
                if out.count == 2 { break }
            }
            return out
        }
        _ = try await t.invoke("card:start", "c1")
        let evs = try await withTimeout(10) { await collected.value }
        XCTAssertEqual(evs.count, 2)
        guard case .boardChanged(let b) = evs[0] else { return XCTFail("1つ目は board:changed") }
        XCTAssertGreaterThanOrEqual(b["rev"]?.intValue ?? 0, 2, "card:start のあとの新しいボード")
        guard case .cardLog(let id, let entry) = evs[1] else { return XCTFail("2つ目は card:log") }
        XCTAssertEqual(id, "c1")
        XCTAssertEqual(entry["text"]?.stringValue, "始めました。次は「テスト」を書きます")
        await t.close()
    }

    func testOperationsTheHostRefusesComeBackAsErrors() async throws {
        let server = try await SharedMobileServer.instance.get()
        let t = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        defer { Task { await t.close() } }
        _ = try await t.connect(.pairingCode(server.pairCode))
        let merged = try await t.invoke("card:merge", ["id": "c2", "target": "main", "push": false, "keep": false])
        XCTAssertEqual(merged["merged"]?.boolValue, true, "マージはホストまで届く")
        let pr = try await t.invoke("card:pr", ["id": "c2", "base": "main", "title": "t", "body": "b"])
        XCTAssertEqual(pr["url"]?.stringValue, "https://github.com/demo/shop-app/pull/7")
        do {
            _ = try await t.invoke("card:discard", "c2")
            XCTFail("破棄が通った")
        } catch let e as TransportError {
            guard case .remote = e else { return XCTFail("remote のはず: \(e)") }
        }
        do {
            _ = try await t.invoke("card:stop", "c1")
            XCTFail("止められた")
        } catch let e as TransportError {
            XCTAssertEqual(e, .remote("実行中ではないので止められません"), "ホストの言葉で返す")
        }
    }

    func testWrongCodeFailsPairing() async throws {
        let server = try await SharedMobileServer.instance.get()
        let t = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        defer { Task { await t.close() } }
        do {
            _ = try await t.connect(.pairingCode("WRONG000"))
            XCTFail("違うコードでつながった")
        } catch let e as TransportError {
            guard case .pairingFailed = e else { return XCTFail("pairingFailed のはず: \(e)") }
        }
    }

    func testTokenWorksUntilThePCRemovesTheDevice() async throws {
        let server = try await SharedMobileServer.instance.get()
        let first = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        let paired = try await first.connect(.pairingCode(server.pairCode))
        let token = try XCTUnwrap(paired.token)
        await first.close()

        // 2回目からはトークンでつながる
        let again = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        let s = try await again.connect(.token(token))
        XCTAssertNil(s.token)
        XCTAssertNotNil(s.channels)
        await again.close()

        // PC で端末を消したら BAD_TOKEN（自動の再接続をやめて、ペアリングに戻す）
        try await server.clearDevices()
        let revoked = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        defer { Task { await revoked.close() } }
        do {
            _ = try await revoked.connect(.token(token))
            XCTFail("消した端末のトークンでつながった")
        } catch let e as TransportError {
            guard case .badToken = e else { return XCTFail("badToken のはず: \(e)") }
        }
    }

    func testClosingEndsEventsAndRefusesOperations() async throws {
        let server = try await SharedMobileServer.instance.get()
        let t = HTTPTransport(baseURL: server.baseURL, pollTimeout: 10)
        _ = try await t.connect(.pairingCode(server.pairCode))
        let ended = Task { for await _ in t.events {}; return true }
        await t.close()
        let done = try await withTimeout(5) { await ended.value }
        XCTAssertTrue(done, "閉じたらイベントが終わる（BoardStore がつなぎ直す）")
        do {
            _ = try await t.invoke("board:get", nil)
            XCTFail("閉じたあとに送れた")
        } catch let e as TransportError {
            XCTAssertEqual(e, .notConnected)
        }
    }

    func testGalleryCanBeReadOverCloudflare() async throws {
        let server = try await SharedMobileServer.instance.get()
        let store = BoardStore(transport: HTTPTransport.factory(baseURL: server.baseURL), tokens: MemoryTokenStore(), sleeper: { _ in })
        try await store.pair(code: server.pairCode)
        _ = await eventually(timeout: 10) { await store.current.connection == .connected }
        let snap = await store.current
        XCTAssertTrue(snap.allows("gallery:list"), "成果物のギャラリーはスマホ用の API でも見られる")
        XCTAssertTrue(snap.allows("gallery:read"))
        XCTAssertFalse(snap.allows("gallery:reveal"), "PC の Finder を開く操作は入れない")
        let list = try await store.galleryList(cardId: "c2")
        XCTAssertEqual(list.items.map(\.name), ["shot.png", "demo.mp4"], "新しい順")
        XCTAssertNil(list.items[1].size, "大きさが分からないものは nil")
        let png = try await store.galleryRead(id: list.items[0].id)
        XCTAssertEqual(png.mediaType, "image/png")
        XCTAssertEqual(png.data?.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]), "base64 を読んで PNG の中身になる")
        let video = try await store.galleryRead(id: list.items[1].id)
        XCTAssertTrue(video.tooBig, "大きすぎるものは中身なしで届く")
        XCTAssertNil(video.data)
        await store.suspend()
    }

    func testBoardStoreKnowsMergeIsAvailableOverCloudflare() async throws {
        let server = try await SharedMobileServer.instance.get()
        let store = BoardStore(transport: HTTPTransport.factory(baseURL: server.baseURL), tokens: MemoryTokenStore(), sleeper: { _ in })
        try await store.pair(code: server.pairCode)
        let ok = await eventually(timeout: 10) { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        let snap = await store.current
        XCTAssertEqual(snap.board?.cards.count, 2)
        XCTAssertTrue(snap.allows("card:permission"))
        XCTAssertTrue(snap.allows("card:merge"), "画面はマージ・PR・完了のボタンを出す")
        XCTAssertTrue(snap.allows("card:pr"))
        XCTAssertTrue(snap.allows("card:complete"))
        XCTAssertFalse(snap.allows("card:discard"))
        await store.suspend()
    }
    #endif
}

/// 時間内に終わらなければ失敗にする
private func withTimeout<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { g in
        g.addTask { await op() }
        g.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }
        guard let first = try await g.next(), let v = first else {
            g.cancelAll()
            throw NSError(domain: "timeout", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(seconds) 秒で終わりませんでした"])
        }
        g.cancelAll()
        return v
    }
}
