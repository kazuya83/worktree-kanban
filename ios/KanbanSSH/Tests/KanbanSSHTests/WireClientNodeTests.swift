import Foundation
import KanbanCore
import XCTest
@testable import KanbanSSH

/// SSHTransport の JSON の部分（WireClient）を、Node で立てた本物の RemoteHost（src/remote.js）につないで確かめる。
/// SSH は通さず、ふつうの TCP でつなぐ（SSH を通すテストは SSHTransportTests）
final class WireClientNodeTests: XCTestCase {
    var host: NodeHost!

    override func setUp() async throws {
        host = try await SharedNodeHost.instance.get()
    }


    private func open(port: Int? = nil) async throws -> (WireClient, AsyncStream<BoardEvent>) {
        let ch = try await TCPByteChannel.open(port: port ?? host.port)
        let (events, sink) = AsyncStream<BoardEvent>.makeStream()
        let w = WireClient(channel: ch, events: sink)
        w.start()
        return (w, events)
    }

    private func pair() async throws -> String {
        let (w, _) = try await open()
        defer { Task { await w.close() } }
        let s = try await w.authenticate(.pairingCode(host.pairCode))
        return try XCTUnwrap(s.token)
    }

    // MARK: - ペアリング

    func testPairingReturnsTokenAndTheTokenWorksNextTime() async throws {
        let (w, _) = try await open()
        let session = try await w.authenticate(.pairingCode(host.pairCode))
        let token = try XCTUnwrap(session.token)
        XCTAssertEqual(token.count, 48)
        XCTAssertEqual(session.port, host.port)
        XCTAssertEqual(session.pcId, "harness-pc", "PC の目印を受け取る（同じ PC の接続先をまとめるのに使う）")
        // ペアリングした接続は、そのまま操作できる
        let board = try await w.invoke("board:get", nil)
        XCTAssertEqual(board["cards"]?[0]?["title"]?.stringValue, "ログイン画面を作る")
        // ホストの秘密（トークン）はボードに載らない
        XCTAssertNil(board["settings"]?["remotePairTokens"])
        await w.close()

        // 2回目からはトークンで入る
        let (w2, _) = try await open()
        let s2 = try await w2.authenticate(.token(token))
        XCTAssertNil(s2.token)
        XCTAssertEqual(s2.pcId, "harness-pc", "トークンで入ったときも PC の目印を受け取る")
        let b2 = try await w2.invoke("board:get", nil)
        XCTAssertEqual(b2["cards"]?.arrayValue?.count, 2)
        await w2.close()
    }

    func testWrongPairingCodeIsPairingFailed() async throws {
        let (w, _) = try await open()
        let wrong = host.pairCode == "000000" ? "111111" : "000000"
        await assertThrows({ try await w.authenticate(.pairingCode(wrong)) }) { e in
            guard case TransportError.pairingFailed(let m) = e else { return false }
            // エラー文はホストの言葉。入れたコードは載らない
            return !m.contains(wrong) && !m.isEmpty
        }
        await w.close()
    }

    func testPairingCodeCanOnlyBeUsedOnce() async throws {
        let code = host.pairCode
        _ = try await pair()
        let (w, _) = try await open()
        await assertThrows({ try await w.authenticate(.pairingCode(code)) }) { e in
            if case TransportError.pairingFailed = e { return true }
            return false
        }
        await w.close()
    }

    // MARK: - 無効なトークン

    func testInvalidTokenIsBadToken() async throws {
        let (w, _) = try await open()
        await assertThrows({ try await w.authenticate(.token("not-a-real-token")) }) { e in
            if case TransportError.badToken = e { return true }
            return false
        }
        await w.close()
    }

    func testTokenBecomesBadAfterHostClearsPairs() async throws {
        let token = try await pair()
        try await host.clearPairs()
        let (w, _) = try await open()
        await assertThrows({ try await w.authenticate(.token(token)) }) { e in
            if case TransportError.badToken = e { return true }
            return false
        }
        await w.close()
    }

    // MARK: - id での対応付けとイベント

    func testRepliesAreMatchedByIdAndEventsInterleave() async throws {
        let token = try await pair()
        let (w, events) = try await open()
        _ = try await w.authenticate(.token(token))
        let log = EventLog()
        let collecting = log.collect(events)

        // card:diff は 0.3 秒かかる。あとから送った card:start の返事が先に届く
        async let diff = w.invoke("card:diff", ["id": "c1"])
        try await Task.sleep(nanoseconds: 50_000_000)
        let started = try await w.invoke("card:start", ["id": "c1"])
        XCTAssertEqual(started["started"]?.boolValue, true)
        let diffResult = try await diff
        XCTAssertEqual(diffResult["diff"]?.stringValue, "diff --git a/こんにちは.txt b/こんにちは.txt")

        // 返事の前に届いたイベント（terminal:* は読み捨てる）
        let ok = await eventually { await log.events.count >= 2 }
        XCTAssertTrue(ok)
        let got = await log.events
        XCTAssertEqual(got.count, 2)
        guard case .boardChanged(let b) = got[0] else { return XCTFail("board:changed が来ていない") }
        XCTAssertEqual(b["rev"]?.intValue, 2)
        guard case .cardLog(let id, let entry) = got[1] else { return XCTFail("card:log が来ていない") }
        XCTAssertEqual(id, "c1")
        XCTAssertEqual(entry["text"]?.stringValue, "始めました。次は「テスト」を書きます")

        await w.close()
        await collecting.value
        let finished = await log.finished
        XCTAssertTrue(finished, "閉じたらイベントが終わる")
    }

    func testHostErrorIsReturnedAsRemote() async throws {
        let token = try await pair()
        let (w, _) = try await open()
        _ = try await w.authenticate(.token(token))
        await assertThrows({ try await w.invoke("card:stop", ["id": "c1"]) }) { e in
            e as? TransportError == .remote("このタスクは動いていません")
        }
        // 失敗のあとも同じ接続で続けられる
        let b = try await w.invoke("board:get", nil)
        XCTAssertNotNil(b["cards"])
        await w.close()
    }

    // MARK: - 途中の切断

    func testDisconnectBeforeReplyIsConnectionLostAndEventsEnd() async throws {
        let token = try await pair()
        let (w, events) = try await open()
        _ = try await w.authenticate(.token(token))
        let log = EventLog()
        let collecting = log.collect(events)

        // card:merge は返事をせずに接続を切る（再送はしない）
        await assertThrows({ try await w.invoke("card:merge", ["id": "c1", "target": "main"]) }) { e in
            e as? TransportError == .connectionLost
        }
        await collecting.value
        let finished = await log.finished
        XCTAssertTrue(finished, "切れたらイベントが終わる")
        // 切れたあとの操作は送らない
        await assertThrows({ try await w.invoke("board:get", nil) }) { e in
            e as? TransportError == .connectionLost
        }
        await w.close()
    }

    // MARK: - 日本語が途中で切れた受信

    func testJapaneseSplitInTheMiddleOfCharactersArrivesIntact() async throws {
        // まっすぐの答え
        let token = try await pair()
        let (direct, _) = try await open()
        _ = try await direct.authenticate(.token(token))
        let expectedBoard = try await direct.invoke("board:get", nil)
        let expectedLogs = try await direct.invoke("card:logs", .string("c1"))
        await direct.close()

        // 中継が 1〜7 バイトずつに切って送る（3バイトの日本語・4バイトの絵文字の途中で切れる）
        let (w, events) = try await open(port: host.choppyPort)
        _ = try await w.authenticate(.token(token))
        let log = EventLog()
        let collecting = log.collect(events)
        let board = try await w.invoke("board:get", nil)
        XCTAssertEqual(board, expectedBoard)
        XCTAssertEqual(board["cards"]?[1]?["title"]?.stringValue, "決済の不具合を直す🙂")
        XCTAssertGreaterThan(board["cards"]?[0]?["prompt"]?.stringValue?.utf8.count ?? 0, 10_000)
        let logs = try await w.invoke("card:logs", .string("c1"))
        XCTAssertEqual(logs, expectedLogs)
        // イベントも切れずに届く
        _ = try await w.invoke("card:start", ["id": "c1"])
        let ok = await eventually { await log.events.count >= 2 }
        XCTAssertTrue(ok)
        await w.close()
        await collecting.value
    }

    func testPairingThroughChoppyRelay() async throws {
        let (w, _) = try await open(port: host.choppyPort)
        let s = try await w.authenticate(.pairingCode(host.pairCode))
        XCTAssertNotNil(s.token)
        await w.close()
    }

    // MARK: - BoardStore と組み合わせる

    func testBoardStorePairsThenStopsReconnectingOnBadToken() async throws {
        let tokens = MemoryTokenStore()
        let port = host.port
        let store = BoardStore(transport: { TCPTransport(port: port) }, tokens: tokens, sleeper: { _ in try await Task.sleep(nanoseconds: 20_000_000) })
        try await store.pair(code: host.pairCode)
        let connected = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(connected)
        let title = await store.current.board?.cards.first?.title
        XCTAssertEqual(title, "ログイン画面を作る")
        let saved = await tokens.loadToken()
        XCTAssertNotNil(saved)

        // PC でペアを破棄 → 接続が切れ、つなぎ直すと BAD_TOKEN → 自動の再接続をやめ、コードの入力に戻す
        try await host.clearPairs()
        let needsPairing = await eventually {
            if case .needsPairing = await store.current.connection { return true }
            return false
        }
        XCTAssertTrue(needsPairing)
        let cleared = await tokens.loadToken()
        XCTAssertNil(cleared)
        // 前のボードは残す（最終更新つきで出す）
        let kept = await store.current.board
        XCTAssertNotNil(kept)
        await store.suspend()
    }
}

/// Node を使わずに確かめる、行の層の決まり
final class WireClientUnitTests: XCTestCase {
    func testAuthTimesOutWhenHostNeverReplies() async throws {
        let ch = ScriptedByteChannel()
        let (_, sink) = AsyncStream<BoardEvent>.makeStream()
        let w = WireClient(channel: ch, events: sink)
        w.start()
        await assertThrows({ try await w.authenticate(.token("t"), timeout: 0.2) }) { e in
            e as? TransportError == .timeout
        }
        await w.close()
    }

    func testEverySplitPointOfAJapaneseLineIsReassembled() async throws {
        let line = Data(#"{"type":"event","channel":"card:log","payload":{"id":"c1","entry":{"text":"日本語🙂の会話"}}}"#.utf8) + Data([0x0A])
        for cut in 1..<line.count {
            let ch = ScriptedByteChannel()
            let (events, sink) = AsyncStream<BoardEvent>.makeStream()
            let w = WireClient(channel: ch, events: sink)
            w.start()
            ch.feed.yield(line.prefix(cut))
            ch.feed.yield(line.dropFirst(cut))
            ch.feed.finish()
            var got: [BoardEvent] = []
            for await e in events { got.append(e) }
            XCTAssertEqual(got, [.cardLog(cardId: "c1", entry: ["text": "日本語🙂の会話"])], "cut=\(cut)")
            await w.close()
        }
    }

    func testRequestsAreWrittenAsOneJSONLineEach() async throws {
        let ch = ScriptedByteChannel()
        let (_, sink) = AsyncStream<BoardEvent>.makeStream()
        let w = WireClient(channel: ch, events: sink)
        w.start()
        let t = Task { try await w.authenticate(.pairingCode("123456"), timeout: 5) }
        let sent = await eventually { ch.written.count == 1 }
        XCTAssertTrue(sent)
        let first = try XCTUnwrap(ch.written.first)
        XCTAssertEqual(first.last, 0x0A)
        XCTAssertEqual(first.filter { $0 == 0x0A }.count, 1)
        let v = try JSONValue(json: first.dropLast())
        XCTAssertEqual(v["type"]?.stringValue, "pair")
        let id = try XCTUnwrap(v["id"]?.intValue)
        ch.feed.yield(Data(#"{"id":\#(id),"type":"result","ok":true,"data":{"token":"tok","port":17831}}"#.utf8) + Data([0x0A]))
        let s = try await t.value
        XCTAssertEqual(s, Session(token: "tok", port: 17831))
        await w.close()
    }
}
