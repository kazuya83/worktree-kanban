import XCTest
@testable import KanbanCore

final class BoardStoreTests: XCTestCase {
    private func makeStore(host: ScriptedHost, token: String? = "tok", cache: BoardCache? = nil, sleeps: SleepRecorder = SleepRecorder()) -> (BoardStore, MemoryTokenStore) {
        let tokens = MemoryTokenStore(token: token)
        let store = BoardStore(
            transport: { ScriptedTransport(host: host) },
            tokens: tokens,
            cache: cache,
            sleeper: { s in await sleeps.add(s) },
            cacheDelay: 0
        )
        return (store, tokens)
    }

    private func tempCache() -> BoardCache {
        BoardCache(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("cache-\(UUID().uuidString)/board.json"))
    }

    func testReconnectDelaysFollowPolicy() {
        let p = ReconnectPolicy()
        XCTAssertEqual((0..<8).map(p.delay(forAttempt:)), [0, 2, 5, 10, 20, 30, 30, 30])
    }

    func testConnectsWithTokenThenReadsBoard() async throws {
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host)
        await store.start()
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        let connects = await host.connects
        XCTAssertEqual(connects, [.token("tok")])
        let channels = await host.channels()
        XCTAssertEqual(channels, ["board:get"])
        let board = await store.current.board
        XCTAssertEqual(board?.cards.map(\.id), ["c1"])
        let v1_0 = await store.current.lastUpdated
        XCTAssertNotNil(v1_0)
        await store.suspend()
        let v2_0 = await store.current.connection
        XCTAssertEqual(v2_0, .suspended)
    }

    func testRetriesWithWaitsUntilHostAnswers() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.fail, .fail, .fail, .fail, .fail, .fail, .fail, .ok])
        let sleeps = SleepRecorder()
        let (store, _) = makeStore(host: host, sleeps: sleeps)
        await store.start()
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        // 1回目は待たずに試し、そのあと 2・5・10・20・30・30 秒
        let waits = await sleeps.waits
        XCTAssertEqual(waits, [2, 5, 10, 20, 30, 30, 30])
        await store.suspend()
    }

    func testNetworkChangeRetriesWithoutWaiting() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.fail, .ok])
        // 待ち時間は長く（1時間）しておき、回線が変わったら待たずに試すことを確かめる
        let store = BoardStore(transport: { ScriptedTransport(host: host) }, tokens: MemoryTokenStore(token: "tok"),
                               sleeper: { s in try await Task.sleep(nanoseconds: UInt64(s) * 1_000_000_000 * 1800) })
        await store.start()
        let waiting = await eventually { await store.current.connection == .waitingToRetry(attempt: 1, seconds: 2) }
        XCTAssertTrue(waiting)
        await store.networkChanged()
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        await store.suspend()
    }

    func testReconnectReloadsBoardAndOpenTaskLogs() async throws {
        let host = ScriptedHost()
        await host.setLogs("c1", [["kind": "text", "text": "hi"]])
        let (store, _) = makeStore(host: host)
        await store.start()
        _ = await eventually { await store.current.connection == .connected }
        try await store.openCard("c1")
        let v3_0 = await store.current.openCardLogs.count
        XCTAssertEqual(v3_0, 1)

        // 届いた会話の1件は、開いているタスクのものだけ足す
        let first = await host.current
        first?.emit(.cardLog(cardId: "c1", entry: ["kind": "text", "text": "more"]))
        first?.emit(.cardLog(cardId: "other", entry: ["kind": "text", "text": "x"]))
        let appended = await eventually { await store.current.openCardLogs.count == 2 }
        XCTAssertTrue(appended)

        // 切れる → 待たずに（0秒）つなぎ直し、auth → board:get → card:logs を読み直す
        first?.drop()
        let again = await eventually {
            let made = await host.transportsMade
            let state = await store.current.connection
            return made == 2 && state == .connected
        }
        XCTAssertTrue(again)
        let channels = await host.channels()
        XCTAssertEqual(channels, ["board:get", "card:logs", "board:get", "card:logs"])
        let v4_0 = await host.connects
        XCTAssertEqual(v4_0, [.token("tok"), .token("tok")])
        let v5_0 = await store.current.openCardLogs.count
        XCTAssertEqual(v5_0, 1, "読み直した会話で置き換える")
        await store.suspend()
    }

    func testBadTokenStopsAndAsksForPairing() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.badToken])
        let (store, tokens) = makeStore(host: host)
        await store.start()
        let stopped = await eventually {
            if case .needsPairing = await store.current.connection { return true }
            return false
        }
        XCTAssertTrue(stopped)
        let v6_0 = await tokens.loadToken()
        XCTAssertNil(v6_0)
        try await Task.sleep(nanoseconds: 50_000_000)
        let v7_0 = await host.connects.count
        XCTAssertEqual(v7_0, 1, "自動の再接続はしない")

        // 6桁のコードでペアリングすると、トークンを保存してつながる
        try await store.pair(code: "123456")
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        let v8_0 = await tokens.loadToken()
        XCTAssertEqual(v8_0, "tok-new")
        let v9_0 = await host.connects.last
        XCTAssertEqual(v9_0, .pairingCode("123456"))
        await store.suspend()
    }

    func testErrorNeedingAPersonStopsRetryingUntilResumed() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.fail, .needsPerson])
        let (store, _) = makeStore(host: host)
        await store.start()
        let stopped = await eventually { await store.current.connection == .stopped(message: "key not registered") }
        XCTAssertTrue(stopped, "公開鍵が未登録などは、理由を出して止める")
        let v1 = await store.current.lastError
        XCTAssertEqual(v1, "key not registered")
        try await Task.sleep(nanoseconds: 50_000_000)
        let v2 = await host.connects.count
        XCTAssertEqual(v2, 2, "止めたあとは自動で試さない")

        // 前面に戻ったら（PC で鍵を登録してきたら）もう一度試し、つながったら理由を消す
        await store.resume()
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        let v3 = await store.current.lastError
        XCTAssertNil(v3)
        await store.suspend()
    }

    func testRetryNowRestartsAStoppedConnection() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.needsPerson])
        let (store, _) = makeStore(host: host)
        await store.start()
        let stopped = await eventually { if case .stopped = await store.current.connection { return true } else { return false } }
        XCTAssertTrue(stopped)
        await store.retryNow()
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        await store.suspend()
    }

    func testReconnectNowDropsTheOldConnectionAndReloads() async throws {
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host)
        await store.start()
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        await store.reconnectNow()
        let again = await eventually {
            let made = await host.transportsMade
            let state = await store.current.connection
            return made == 2 && state == .connected
        }
        XCTAssertTrue(again, "回線が変わったら、前の接続を捨ててすぐつなぎ直す")
        let gets = await host.channels().filter { $0 == "board:get" }.count
        XCTAssertEqual(gets, 2)
        await store.suspend()
    }

    func testNoTokenNeedsPairing() async {
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host, token: nil)
        await store.start()
        let ok = await eventually { await store.current.connection == .needsPairing(message: "") }
        XCTAssertTrue(ok)
        let v10_0 = await host.connects.count
        XCTAssertEqual(v10_0, 0)
    }

    func testOperationCutBeforeReplyIsNotResentAndBoardIsReloaded() async throws {
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host)
        await store.start()
        _ = await eventually { await store.current.connection == .connected }
        await host.setDropOn("card:merge")
        do {
            try await store.merge(cardId: "c1", target: "main", push: true)
            XCTFail("切れたら失敗にする")
        } catch let e as StoreError {
            XCTAssertEqual(e, .outcomeUnknown(channel: "card:merge"))
        }
        let v11_0 = await store.current.notice
        XCTAssertEqual(v11_0, .outcomeUnknown(channel: "card:merge"))
        let reloaded = await eventually {
            let made = await host.transportsMade
            let state = await store.current.connection
            return made == 2 && state == .connected
        }
        XCTAssertTrue(reloaded)
        let channels = await host.channels()
        XCTAssertEqual(channels.filter { $0 == "card:merge" }.count, 1, "再送しない")
        XCTAssertEqual(channels.last, "board:get")
        await store.clearNotice()
        let v12_0 = await store.current.notice
        XCTAssertNil(v12_0)
        await store.suspend()
    }

    func testOperationsWhileDisconnectedFail() async {
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host)
        do {
            try await store.startCard("c1")
            XCTFail()
        } catch {
            XCTAssertEqual(error as? TransportError, .notConnected)
        }
        let v13_0 = await store.current.canOperate
        XCTAssertFalse(v13_0)
    }

    func testTypedOperationsSendTheTableArguments() async throws {
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host)
        await store.start()
        _ = await eventually { await store.current.connection == .connected }

        try await store.switchRepo(path: "/r/b")
        try await store.startCard("c1")
        try await store.stopCard("c1")
        try await store.resumeCard("c1")
        try await store.completeCard("c1")
        let newId = try await store.createCard(NewTask(title: "T", prompt: "P", autoStart: true, agent: "codex", skill: "s", readOnly: false))
        try await store.send(cardId: "c1", message: "more", skill: nil)
        try await store.btw(cardId: "c1", text: "fyi")
        try await store.answerPermission(cardId: "c1", reqId: "r1", decision: .deny, message: "no")
        try await store.answerQuestion(cardId: "c1", reqId: "q1", answers: ["Q?": "A"])
        try await store.answerQuestion(cardId: "c1", reqId: "q2", answers: nil)
        try await store.approvePlan(cardId: "c1")
        try await store.revisePlan(cardId: "c1", feedback: "fix")
        try await store.cancelPlan(cardId: "c1")
        try await store.merge(cardId: "c1", target: "main", push: false)
        _ = try await store.prDraft(cardId: "c1", base: "main")
        try await store.createPullRequest(cardId: "c1", base: "main", title: "t", body: "b")
        try await store.updatePullRequest(cardId: "c2")
        try await store.markNotificationsRead(ids: ["n1"])
        try await store.clearNotifications()
        _ = try await store.diff(cardId: "c1")

        XCTAssertEqual(newId, "new-id")
        let a = { (ch: String) async in await host.args(ch).first ?? nil }
        await XCTAssertEqualAsync(await a("repo:switchTab"), ["path": "/r/b"])
        await XCTAssertEqualAsync(await a("card:start"), "c1")
        await XCTAssertEqualAsync(await a("card:create"), ["title": "T", "prompt": "P", "autoStart": true, "agent": "codex", "skill": "s", "readOnly": false])
        await XCTAssertEqualAsync(await a("card:send"), ["id": "c1", "message": "more", "skill": .null])
        await XCTAssertEqualAsync(await a("card:btw"), ["id": "c1", "text": "fyi"])
        await XCTAssertEqualAsync(await a("card:permission"), ["id": "c1", "reqId": "r1", "decision": "deny", "message": "no"])
        let answers = await host.args("card:answer")
        XCTAssertEqual(answers.first ?? nil, ["id": "c1", "reqId": "q1", "answers": ["Q?": "A"]])
        XCTAssertEqual(answers.last ?? nil, ["id": "c1", "reqId": "q2"], "answers を省くと「答えずに続ける」")
        await XCTAssertEqualAsync(await a("plan:approve"), ["id": "c1"])
        await XCTAssertEqualAsync(await a("plan:revise"), ["id": "c1", "feedback": "fix"])
        await XCTAssertEqualAsync(await a("plan:cancel"), "c1")
        await XCTAssertEqualAsync(await a("card:merge"), ["id": "c1", "target": "main", "push": false, "keep": false])
        await XCTAssertEqualAsync(await a("card:prDraft"), ["id": "c1", "base": "main"])
        await XCTAssertEqualAsync(await a("card:pr"), ["id": "c1", "base": "main", "title": "t", "body": "b"])
        let prs = await host.args("card:pr")
        XCTAssertEqual(prs.last ?? nil, ["id": "c2", "updateOnly": true], "PR の更新はマージ先・題名・本文を送らず、ホストが PR のものを使う")
        await XCTAssertEqualAsync(await a("notifications:read"), ["ids": ["n1"]])
        await XCTAssertEqualAsync(await a("notifications:clear"), [:])
        await XCTAssertEqualAsync(await a("card:diff"), "c1")
        await store.suspend()
    }

    func testLastBoardIsSavedWithFileProtectionAndShownAfterRestart() async throws {
        let cache = tempCache()
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host, cache: cache)
        await store.start()
        _ = await eventually { await store.current.connection == .connected }
        let saved = await eventually { cache.load() != nil }
        XCTAssertTrue(saved)
        await store.suspend()
        #if os(iOS)
        XCTAssertEqual(cache.protection(), .complete)
        #endif
        let values = try cache.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        // 次に起動したときは、つながる前から前回のボードと最終更新の時刻を出す
        let (again, _) = makeStore(host: ScriptedHost(), token: nil, cache: cache)
        let snap = await again.current
        XCTAssertEqual(snap.board?.cards.map(\.id), ["c1"])
        XCTAssertNotNil(snap.lastUpdated)
        XCTAssertFalse(snap.canOperate)

        await again.forget()
        XCTAssertNil(cache.load())
    }

    func testUpdatesStreamDeliversSnapshots() async throws {
        let host = ScriptedHost()
        let (store, _) = makeStore(host: host)
        let stream = await store.updates()
        var it = stream.makeAsyncIterator()
        // 最初に今の状態が届く（新しいものだけを残す流れなので、start の前に読む）
        let first = await it.next()
        XCTAssertEqual(first?.connection, .idle)
        await store.start()
        var seen: [ConnectionState] = [first?.connection ?? .idle]
        while let s = await it.next() {
            seen.append(s.connection)
            if s.connection == .connected { break }
        }
        XCTAssertEqual(seen.last, .connected)
        await store.suspend()
    }
}

func XCTAssertEqualAsync<T: Equatable>(_ a: T, _ b: T, file: StaticString = #filePath, line: UInt = #line) async {
    XCTAssertEqual(a, b, file: file, line: line)
}

extension BoardStoreTests {
    // MARK: - ペアリングの途中で止める

    /// ペアリングの接続を待たせ、待っている間に stop を呼び、そのあと接続を進める
    private func pairInterrupted(by stop: @escaping (BoardStore) async -> Void) async throws -> (BoardStore, MemoryTokenStore, ScriptedHost, Error?) {
        let host = ScriptedHost()
        await host.setOutcomes([.hold])
        let (store, tokens) = makeStore(host: host, token: nil)
        let pairing = Task { try await store.pair(code: "123456") }
        let holding = await eventually { await host.isHolding }
        XCTAssertTrue(holding)
        await stop(store)
        await host.release()
        var thrown: Error?
        do { try await pairing.value } catch { thrown = error }
        try await Task.sleep(nanoseconds: 50_000_000)
        return (store, tokens, host, thrown)
    }

    func testSuspendDuringPairingDiscardsTheResult() async throws {
        let (store, tokens, host, thrown) = try await pairInterrupted { await $0.suspend() }
        XCTAssertTrue(thrown is CancellationError, "途中で止めたペアリングは CancellationError で終わる")
        let token = await tokens.loadToken()
        XCTAssertNil(token, "止めたあとに届いたトークンは保存しない")
        let connection = await store.current.connection
        XCTAssertEqual(connection, .suspended)
        let made = await host.transportsMade
        XCTAssertEqual(made, 1, "止めたあとに、つなぎ直さない")
        let channels = await host.channels()
        XCTAssertEqual(channels, [], "止めたあとに board:get を送らない")
    }

    func testForgetDuringPairingDiscardsTheResult() async throws {
        let (store, tokens, host, thrown) = try await pairInterrupted { await $0.forget() }
        XCTAssertTrue(thrown is CancellationError)
        let token = await tokens.loadToken()
        XCTAssertNil(token, "忘れた接続先のトークンを残さない")
        let connection = await store.current.connection
        XCTAssertEqual(connection, .needsPairing(message: ""))
        let made = await host.transportsMade
        XCTAssertEqual(made, 1)
        let channels = await host.channels()
        XCTAssertEqual(channels, [])
    }

    func testNewPairingReplacesTheOldOne() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.hold, .ok])
        let (store, tokens) = makeStore(host: host, token: nil)
        let first = Task { try await store.pair(code: "111111") }
        let holding = await eventually { await host.isHolding }
        XCTAssertTrue(holding)
        try await store.pair(code: "222222")
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        await host.release()
        var thrown: Error?
        do { try await first.value } catch { thrown = error }
        XCTAssertTrue(thrown is CancellationError, "古いペアリングの結果は捨てる")
        try await Task.sleep(nanoseconds: 50_000_000)
        let connection = await store.current.connection
        XCTAssertEqual(connection, .connected, "古いペアリングが、新しい接続を壊さない")
        let token = await tokens.loadToken()
        XCTAssertEqual(token, "tok-new")
        let gets = await host.channels().filter { $0 == "board:get" }.count
        XCTAssertEqual(gets, 1, "つなぎ直しは新しいペアリングの1回だけ")
        await store.suspend()
    }
}

// MARK: - 会話を読んでいる途中に届いた発言

extension BoardStoreTests {
    private func entry(_ text: String) -> JSONValue { ["kind": "text", "text": .string(text)] }

    func testLogsArrivingWhileOpeningATaskAreKept() async throws {
        let host = ScriptedHost()
        await host.setLogs("c1", [entry("a"), entry("b")])
        // 履歴（a, b）を返す前に、b（履歴にもある）と c（まだ無い）が届く
        await host.setLogEventsDuringFetch([entry("b"), entry("c")])
        let (store, _) = makeStore(host: host)
        await store.start()
        _ = await eventually { await store.current.connection == .connected }
        try await store.openCard("c1")
        let logs = await store.current.openCardLogs
        XCTAssertEqual(logs, [entry("a"), entry("b"), entry("c")], "読んでいる間に届いた発言を消さず、重ねもしない")
        await store.suspend()
    }

    func testLogsArrivingWhileReloadingAfterReconnectAreKept() async throws {
        let host = ScriptedHost()
        await host.setLogs("c1", [entry("a")])
        let (store, _) = makeStore(host: host)
        await store.start()
        _ = await eventually { await store.current.connection == .connected }
        try await store.openCard("c1")

        // 切れている間に b が履歴に入り、つなぎ直して読み直している途中に c が届く
        await host.setLogs("c1", [entry("a"), entry("b")])
        await host.setLogEventsDuringFetch([entry("c")])
        let first = await host.current
        first?.drop()
        let again = await eventually {
            let made = await host.transportsMade
            let state = await store.current.connection
            return made == 2 && state == .connected
        }
        XCTAssertTrue(again)
        let logs = await store.current.openCardLogs
        XCTAssertEqual(logs, [entry("a"), entry("b"), entry("c")], "つなぎ直しで読み直しても、その間に届いた発言を消さない")

        // 読み終えたあとに届いた発言は、そのまま後ろに足す
        let second = await host.current
        second?.emit(.cardLog(cardId: "c1", entry: entry("d")))
        let appended = await eventually { await store.current.openCardLogs.count == 4 }
        XCTAssertTrue(appended)
        await store.suspend()
    }

    func testLogsForAnotherTaskWhileLoadingAreIgnored() async throws {
        let host = ScriptedHost()
        await host.setLogs("c1", [entry("a")])
        let (store, _) = makeStore(host: host)
        await store.start()
        _ = await eventually { await store.current.connection == .connected }
        let t = await host.current
        // c1 を読んでいる途中に、別のタスクの発言が届いても混ぜない
        await host.setLogEventsDuringFetch([])
        t?.emit(.cardLog(cardId: "other", entry: entry("x")))
        try await store.openCard("c1")
        let logs = await store.current.openCardLogs
        XCTAssertEqual(logs, [entry("a")])
        await store.suspend()
    }

    func testMergeLogsSkipsEntriesAlreadyInHistory() {
        let a = entry("a"), b = entry("b"), c = entry("c")
        XCTAssertEqual(BoardStore.mergeLogs(history: [a, b], arrived: []), [a, b])
        XCTAssertEqual(BoardStore.mergeLogs(history: [a, b], arrived: [b, c]), [a, b, c])
        XCTAssertEqual(BoardStore.mergeLogs(history: [a], arrived: [c, c]), [a, c], "同じ発言が2回届いても1回だけ足す")
        XCTAssertEqual(BoardStore.mergeLogs(history: [], arrived: [a]), [a])
    }
}

// MARK: - ペアリング中に戻ってきたとき

extension BoardStoreTests {
    func testResumingDuringPairingDoesNotStartASecondConnection() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.hold])
        // トークンが残っている（前のペアが生きている）ときも、ペアリング中は別の接続を始めない
        let (store, tokens) = makeStore(host: host, token: "old-token")
        let pairing = Task { try await store.pair(code: "123456") }
        let holding = await eventually { await host.isHolding }
        XCTAssertTrue(holding)

        // 非アクティブから戻った・「もう一度つなぐ」・回線が変わった
        await store.resume()
        await store.retryNow()
        await store.start()
        await store.networkChanged()
        await store.reconnectNow()
        try await Task.sleep(nanoseconds: 100_000_000)
        let madeWhilePairing = await host.transportsMade
        XCTAssertEqual(madeWhilePairing, 1, "ペアリング中は、別の接続を作らない")

        await host.release()
        try await pairing.value
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok)
        try await Task.sleep(nanoseconds: 100_000_000)
        let made = await host.transportsMade
        XCTAssertEqual(made, 1, "接続はペアリングの1本だけ")
        let connects = await host.connects
        XCTAssertEqual(connects, [.pairingCode("123456")], "古いトークンでつなぎに行かない")
        let gets = await host.channels().filter { $0 == "board:get" }.count
        XCTAssertEqual(gets, 1)
        let token = await tokens.loadToken()
        XCTAssertEqual(token, "tok-new")

        // ペアリングが終わったあとは、ふつうに resume できる（つながっているので何もしない）
        await store.resume()
        try await Task.sleep(nanoseconds: 50_000_000)
        let after = await host.transportsMade
        XCTAssertEqual(after, 1)
        await store.suspend()
    }

    func testResumeAfterPairingWasCancelledStartsNormally() async throws {
        let host = ScriptedHost()
        await host.setOutcomes([.hold, .ok])
        let (store, _) = makeStore(host: host, token: "tok")
        let pairing = Task { try await store.pair(code: "123456") }
        _ = await eventually { await host.isHolding }
        // 背面に回ってペアリングを止めたあと、前面に戻れば、保存したトークンでふつうにつなぐ
        await store.suspend()
        await host.release()
        _ = try? await pairing.value
        await store.resume()
        let ok = await eventually { await store.current.connection == .connected }
        XCTAssertTrue(ok, "止めたペアリングが、そのあとの接続を妨げない")
        let made = await host.transportsMade
        XCTAssertEqual(made, 2)
        await store.suspend()
    }
}
