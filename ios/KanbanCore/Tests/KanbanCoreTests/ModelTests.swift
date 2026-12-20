import XCTest
@testable import KanbanCore

final class JSONValueTests: XCTestCase {
    func testRoundTripKeepsIntegersAndNesting() throws {
        let text = #"{"a":1,"b":1.5,"c":"日本語","d":[true,null,{"e":1765000000000}]}"#
        let v = try JSONValue(json: text)
        XCTAssertEqual(v["a"], 1)
        XCTAssertEqual(v["d"]?[2]?["e"]?.doubleValue, 1_765_000_000_000)
        XCTAssertEqual(v.jsonString(), text)
        XCTAssertEqual(try JSONValue(json: v.jsonData()), v)
    }

    func testBoolIsNotNumber() throws {
        let v = try JSONValue(json: #"[true, 1, 0, false]"#)
        XCTAssertEqual(v, [true, 1, 0, false])
        XCTAssertEqual(v[0]?.boolValue, true)
        XCTAssertNil(v[1]?.boolValue)
    }

    func testTruthyLikeJS() {
        XCTAssertFalse(JSONValue.null.truthy)
        XCTAssertFalse(JSONValue.string("").truthy)
        XCTAssertFalse(JSONValue.number(0).truthy)
        XCTAssertTrue(JSONValue.object([:]).truthy)
        XCTAssertTrue(JSONValue.array([]).truthy)
    }
}

final class CardDecodingTests: XCTestCase {
    func testMergeOutcomeSeesConflict() {
        XCTAssertTrue(MergeOutcome.conflicted(["conflict": ["target": "main", "files": ["a.txt"]]]), "コンフリクトで止めたら PC で解消してもらう")
        XCTAssertFalse(MergeOutcome.conflicted(["merged": true]))
        XCTAssertFalse(MergeOutcome.conflicted(["ok": true, "conflict": .null]))
    }

    func testHasOpenPRSeparatesUpdateFromNewPR() throws {
        let url = "https://github.com/o/r/pull/1"
        XCTAssertFalse(try XCTUnwrap(Card(["id": "a", "status": "review"])).hasOpenPR, "PR が無ければ作る")
        XCTAssertTrue(try XCTUnwrap(Card(["id": "a", "status": "review", "prUrl": .string(url), "prState": "OPEN"])).hasOpenPR)
        XCTAssertTrue(try XCTUnwrap(Card(["id": "a", "status": "review", "prUrl": .string(url)])).hasOpenPR, "状態をまだ確かめていなければ、PC と同じく更新")
        XCTAssertFalse(try XCTUnwrap(Card(["id": "a", "status": "review", "prUrl": .string(url), "prState": "CLOSED"])).hasOpenPR, "閉じた PR なら新しい PR を作る")
        XCTAssertFalse(try XCTUnwrap(Card(["id": "a", "status": "review", "prUrl": .string(url), "prState": "MERGED"])).hasOpenPR)
    }

    func testOnlyIdAndStatusAreRequired() throws {
        let card = try XCTUnwrap(Card(["id": "a", "status": "review"]))
        XCTAssertEqual(card.status, .review)
        XCTAssertEqual(card.title, "")
        XCTAssertEqual(card.agent, "claude")
        XCTAssertEqual(card.permissions, [])
        XCTAssertNil(card.planGate)
        XCTAssertNil(Card(["id": "a"]))
        XCTAssertNil(Card(["status": "todo"]))
    }

    func testUnknownFieldsAndWrongTypesAreIgnored() throws {
        let raw: JSONValue = [
            "id": "a", "status": "brand-new-status", "title": 42, "somethingNew": ["x": 1],
            "permissions": [["id": "p1", "toolName": "Bash", "detailCut": true], ["noId": true]],
            "questions": [["id": "q1", "questions": [["question": "Q?", "options": [["label": "A"]]], ["bad": 1]]]],
            "planGate": ["state": "pending", "text": "plan"],
            "mergedInto": "main", // 型が違う → 初期値
        ]
        let card = try XCTUnwrap(Card(raw))
        XCTAssertEqual(card.status, .other("brand-new-status"))
        XCTAssertEqual(card.title, "")
        XCTAssertEqual(card.permissions.map(\.id), ["p1"])
        XCTAssertTrue(card.permissions[0].detailCut)
        XCTAssertEqual(card.questions.first?.questions.map(\.question), ["Q?"])
        XCTAssertEqual(card.planGate?.state, "pending")
        XCTAssertEqual(card.mergedInto, [])
        // 型に起こしていない項目も raw に残る（JS に渡す）
        XCTAssertEqual(card.raw["somethingNew"]?["x"], 1)
    }

    func testBoardSkipsBrokenCardsAndReadsSettings() throws {
        let raw: JSONValue = [
            "settings": ["repoPath": "/r/a", "language": "ja"],
            "cards": [["id": "ok", "status": "todo"], ["title": "no id"], "not an object"],
            "repoTabs": [["path": "/r/a", "running": 1], ["path": "/r/b"]],
            "notifications": [["id": "n1", "title": "hi"], ["id": "n2", "read": true]],
            "inbox": [["kind": "permission", "key": "p:1", "reqId": "1", "card": ["id": "ok"]], ["kind": "brand-new", "card": ["id": "x"]]],
            "boardColumns": ["config": .null],
        ]
        let board = try XCTUnwrap(Board(raw))
        XCTAssertEqual(board.cards.map(\.id), ["ok"])
        XCTAssertEqual(board.repoPath, "/r/a")
        XCTAssertEqual(board.repoTabs.map(\.name), ["a", "b"])
        XCTAssertEqual(board.unreadNotificationCount, 1)
        XCTAssertEqual(board.inbox.map(\.kind), [.permission, .other])
        XCTAssertNil(board.columnsConfig)
        XCTAssertNil(Board("not a board"))
    }
}

final class BoardEventTests: XCTestCase {
    func testOnlyBoardChangedAndCardLogAreUsed() {
        XCTAssertEqual(BoardEvent(channel: "board:changed", payload: ["cards": []]), .boardChanged(["cards": []]))
        XCTAssertEqual(BoardEvent(channel: "card:log", payload: ["id": "a", "entry": ["kind": "text"]]), .cardLog(cardId: "a", entry: ["kind": "text"]))
        XCTAssertNil(BoardEvent(channel: "terminal:data", payload: ["id": "t", "data": "ls"]))
        XCTAssertNil(BoardEvent(channel: "terminal:exit", payload: nil))
        XCTAssertNil(BoardEvent(channel: "card:log", payload: ["entry": ["kind": "text"]]))
        XCTAssertNil(BoardEvent(channel: "board:changed", payload: nil))
    }
}

final class RemoteWireTests: XCTestCase {
    func testRequestLines() throws {
        let pair = RemoteWire.pairLine(id: 1, code: "123456")
        XCTAssertEqual(pair.last, 0x0A)
        XCTAssertEqual(try JSONValue(json: pair.dropLast()), ["id": 1, "type": "pair", "code": "123456"])
        let inv = RemoteWire.invokeLine(id: 2, channel: "card:permission", arg: ["id": "c", "reqId": "r", "decision": "allow"])
        XCTAssertEqual(try JSONValue(json: inv.dropLast())["arg"]?["decision"], "allow")
        XCTAssertNil(try JSONValue(json: RemoteWire.invokeLine(id: 3, channel: "board:get", arg: nil).dropLast())["arg"])
    }

    func testParseResultsAndEvents() {
        XCTAssertEqual(RemoteWire.parse(line: Data(#"{"id":1,"type":"result","ok":true,"data":{"token":"t"}}"#.utf8)), .result(id: 1, outcome: .success(["token": "t"])))
        XCTAssertEqual(RemoteWire.parse(line: Data(#"{"id":1,"type":"result","ok":false,"code":"BAD_TOKEN","error":"x"}"#.utf8)), .result(id: 1, outcome: .failure(.badToken("x"))))
        XCTAssertEqual(RemoteWire.parse(line: Data(#"{"id":2,"type":"result","ok":false,"error":"nope"}"#.utf8)), .result(id: 2, outcome: .failure(.remote("nope"))))
        XCTAssertEqual(RemoteWire.parse(line: Data(#"{"id":3,"type":"result","ok":true}"#.utf8)), .result(id: 3, outcome: .success(.null)))
        XCTAssertEqual(RemoteWire.parse(line: Data(#"{"type":"event","channel":"board:changed","payload":{}}"#.utf8)), .event(channel: "board:changed", payload: [:]))
        XCTAssertNil(RemoteWire.parse(line: Data("garbage".utf8)))
    }

    func testLineSplitterWaitsForSplitMultibyteCharacters() throws {
        var s = LineSplitter()
        let line = Data(#"{"type":"event","channel":"card:log","payload":{"id":"a","entry":{"text":"日本語のログ"}}}"#.utf8) + Data([0x0A])
        // 「日」の3バイトの途中で切る
        let cut = line.firstRange(of: Data("日".utf8))!.lowerBound + 1
        XCTAssertEqual(s.append(line[..<cut]), [])
        XCTAssertGreaterThan(s.pendingBytes, 0)
        let lines = s.append(line[cut...] + Data("\r\n\n{\"a\":1}\n".utf8))
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(try JSONValue(json: lines[0])["payload"]?["entry"]?["text"], "日本語のログ")
        XCTAssertEqual(s.pendingBytes, 0)
    }

    func testLineSplitterHandlesManyTinyChunksOfALongLine() throws {
        var s = LineSplitter()
        let text = String(repeating: "日本語🙂", count: 20_000)
        let payload = Data(#"{"text":"\#(text)"}"#.utf8)
        let stream = payload + Data([0x0A]) + Data(#"{"b":2}"#.utf8) + Data([0x0A, 0x0A])
        var lines: [Data] = []
        // 1〜7 バイトずつ届く（前に見た所を探し直すと、ここでとても遅くなる）
        var i = 0
        var size = 1
        let started = Date()
        while i < stream.count {
            let end = min(stream.count, i + size)
            lines += s.append(stream.subdata(in: i..<end))
            i = end
            size = size % 7 + 1
        }
        XCTAssertEqual(lines, [payload, Data(#"{"b":2}"#.utf8)])
        XCTAssertEqual(s.pendingBytes, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testPendingRepliesMatchByIdAndFailOnClose() async throws {
        let p = PendingReplies()
        let id1 = await p.allocate()
        let id2 = await p.allocate()
        XCTAssertNotEqual(id1, id2)
        async let a = p.wait(id: id1) {}
        async let b: JSONValue? = try? await p.wait(id: id2) {}
        _ = await eventually { await p.count == 2 }
        // 返事は順不同で届く
        await p.resolve(id: id1, outcome: .success("one"))
        await p.closeAll()
        let ra = try await a
        let rb = await b
        XCTAssertEqual(ra, "one")
        XCTAssertNil(rb)
        do {
            _ = try await p.wait(id: 99) {}
            XCTFail("閉じたあとは待てない")
        } catch let e as TransportError {
            XCTAssertEqual(e, .connectionLost)
        }
    }
}

final class SecretRedactionTests: XCTestCase {
    func testCredentialAndSessionDoNotPrintSecrets() {
        let code = Credential.pairingCode("482913")
        let token = Credential.token("abcdef0123456789")
        let session = Session(token: "abcdef0123456789", port: 17831)
        for text in ["\(code)", String(reflecting: code), "\(token)", String(reflecting: token), "\(session)", String(reflecting: session), "\([token])"] {
            XCTAssertFalse(text.contains("482913"), text)
            XCTAssertFalse(text.contains("abcdef0123456789"), text)
        }
        XCTAssertEqual("\(session)", "Session(token: <redacted>, port: 17831)")
    }
}
