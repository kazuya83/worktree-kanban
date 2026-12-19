import XCTest
@testable import KanbanCore

final class DemoTransportTests: XCTestCase {
    private func connectedStore(language: String = "ja") async -> (BoardStore, DemoHost) {
        let host = DemoHost(language: language, replyDelay: 0)
        let store = BoardStore(transport: DemoTransport.factory(host: host), tokens: MemoryTokenStore(), sleeper: { _ in })
        try? await store.pair(code: "000000")
        _ = await eventually { await store.current.connection == .connected }
        return (store, host)
    }

    func testDemoBoardHasEveryKindOfWaitingItem() async throws {
        let (store, _) = await connectedStore()
        let boardOpt = await store.current.board
        let board = try XCTUnwrap(boardOpt)
        XCTAssertEqual(board.repoTabs.count, 2)
        XCTAssertEqual(Set(board.inbox.map(\.kind)), [.permission, .question, .spec])
        XCTAssertEqual(board.inbox.filter { $0.kind == .permission }.count, 2, "別のリポジトリの承認も、あなた待ちに出る")
        XCTAssertTrue(board.cards.contains { $0.planGate?.state == "pending" })
        XCTAssertTrue(board.cards.contains { $0.status == .todo })
        XCTAssertTrue(board.cards.contains { $0.status == .done })
        let v1_0 = try await store.diff(cardId: "demo-dark").isEmpty
        XCTAssertFalse(v1_0)
        let v2_0 = try await store.logs(cardId: "demo-login").isEmpty
        XCTAssertFalse(v2_0)
        XCTAssertEqual(board.unreadNotificationCount, 1)

        // 列の振り分け（同梱する JS）でも、全部の列にカードが入る
        let rules = try BoardRules(scriptsDirectory: try boardRulesDirectory())
        try rules.setLanguage("ja")
        let layout = try rules.layout(board: board)
        XCTAssertEqual(layout.columns.map(\.key), ["todo", "running", "review", "done"])
        XCTAssertTrue(layout.columns.allSatisfy { !$0.cards.isEmpty })
        await store.suspend()
    }

    func testWrongPairingCodeIsRejected() async {
        let host = DemoHost(replyDelay: 0)
        let store = BoardStore(transport: DemoTransport.factory(host: host), tokens: MemoryTokenStore(), sleeper: { _ in })
        do {
            try await store.pair(code: "12")
            XCTFail()
        } catch {
            if case .pairingFailed = error as? TransportError {} else { XCTFail("\(error)") }
        }
    }

    func testAnsweringRemovesItemsFromInbox() async throws {
        let (store, _) = await connectedStore()
        try await store.answerPermission(cardId: "demo-login", reqId: "perm-1", decision: .allow)
        try await store.answerQuestion(cardId: "demo-readme", reqId: "q-1", answers: ["README は何語で書きますか？": "日本語"])
        let rules = try BoardRules(scriptsDirectory: try boardRulesDirectory())
        let msg = try rules.specAnswerMessage(questions: (await store.current.board?.card("demo-api")?.specQuestions) ?? [], answers: [:], auto: true)
        try await store.send(cardId: "demo-api", message: msg)
        let ok = await eventually {
            let inbox = await store.current.board?.inbox ?? []
            return inbox.map(\.key) == ["p:perm-2"]
        }
        XCTAssertTrue(ok)
        await store.suspend()
    }

    func testCreateStartAndFinishTask() async throws {
        let (store, _) = await connectedStore(language: "en")
        let created = try await store.createCard(NewTask(title: "New", prompt: "Do it", autoStart: true))
        let id = try XCTUnwrap(created)
        let reviewed = await eventually { await store.current.board?.card(id)?.status == .review }
        XCTAssertTrue(reviewed)
        try await store.openCard(id)
        let logs = await store.current.openCardLogs
        XCTAssertEqual(logs.first?["kind"], "user")
        XCTAssertEqual(logs.last?["kind"], "text")
        let v3_0 = try await store.diff(cardId: id).isEmpty
        XCTAssertFalse(v3_0)
        await store.suspend()
    }

    func testPlanMergePRAndNotifications() async throws {
        let (store, _) = await connectedStore()
        try await store.revisePlan(cardId: "demo-webhook", feedback: "テストを先に")
        let revised = await eventually { await store.current.board?.card("demo-webhook")?.planGate?.round == 1 }
        XCTAssertTrue(revised, "直した点を送ると、計画の版が1つ進む")
        try await store.approvePlan(cardId: "demo-webhook")
        let implemented = await eventually { await store.current.board?.card("demo-webhook")?.status == .review }
        XCTAssertTrue(implemented)

        let draft = try await store.prDraft(cardId: "demo-dark", base: "main")
        XCTAssertEqual(draft.title, "ダークモードの色を整える")
        try await store.createPullRequest(cardId: "demo-dark", base: "main", title: draft.title, body: draft.body)
        let prMade = await eventually { await store.current.board?.card("demo-dark")?.prUrl.isEmpty == false }
        XCTAssertTrue(prMade)
        try await store.merge(cardId: "demo-dark", target: "main", push: true)
        let merged = await eventually { await store.current.board?.card("demo-dark")?.mergedInto == ["main"] }
        XCTAssertTrue(merged)

        try await store.markNotificationsRead()
        _ = await eventually { await store.current.board?.unreadNotificationCount == 0 }
        let v5_0 = await store.current.board?.unreadNotificationCount
        XCTAssertEqual(v5_0, 0)
        try await store.clearNotifications()
        _ = await eventually { await store.current.board?.notifications.isEmpty == true }
        let v6_0 = await store.current.board?.notifications.count
        XCTAssertEqual(v6_0, 0)

        try await store.stopCard("demo-login")
        try await store.completeCard("demo-search")
        _ = await eventually { await store.current.board?.card("demo-search")?.status == .done }
        let v7_0 = await store.current.board?.card("demo-search")?.status
        XCTAssertEqual(v7_0, .done)
        await store.suspend()
    }

    func testSwitchRepoAndStatePersistsAcrossReconnect() async throws {
        let (store, _) = await connectedStore()
        let lastPath = await store.current.board?.repoTabs.last?.path
        let other = try XCTUnwrap(lastPath)
        try await store.switchRepo(path: other)
        _ = await eventually { await store.current.board?.repoPath == other }
        let v8_0 = await store.current.board?.cards.map(\.id)
        XCTAssertEqual(v8_0, ["demo-blog"])
        await store.suspend()
        await store.resume()
        _ = await eventually { await store.current.connection == .connected }
        let v9_0 = await store.current.board?.repoPath
        XCTAssertEqual(v9_0, other, "デモの状態はつなぎ直しても続く")
        await store.suspend()
    }

    func testPlansInOtherRepositoriesStayInTheInboxAndCanBeApproved() async throws {
        let (store, _) = await connectedStore()
        let lastPath = await store.current.board?.repoTabs.last?.path
        let other = try XCTUnwrap(lastPath)
        try await store.switchRepo(path: other)
        _ = await eventually { await store.current.board?.repoPath == other }
        let boardOpt = await store.current.board
        let board = try XCTUnwrap(boardOpt)
        XCTAssertNil(board.card("demo-webhook"), "計画のあるタスクは、今のリポジトリにはない")
        XCTAssertEqual(board.pendingPlans.map(\.id), ["demo-webhook"], "ほかのタブのリポジトリの計画も、あなた待ちに出す")
        XCTAssertFalse((board.anyCard("demo-webhook")?.planGate?.text ?? "").isEmpty, "計画の本文も届く")
        XCTAssertNil(board.anyCard("demo-webhook")?.raw["prompt"], "ほかのタブのカードは重い項目を外して送る")

        // リポジトリを切り替えずに、そのまま承認できる
        try await store.approvePlan(cardId: "demo-webhook")
        let gone = await eventually { await store.current.board?.pendingPlans.isEmpty == true }
        XCTAssertTrue(gone)
        let still = await store.current.board?.repoPath
        XCTAssertEqual(still, other, "承認してもリポジトリは切り替わらない")
        await store.suspend()
    }

    func testBoardDecodesPlansFromTabCards() throws {
        let raw: JSONValue = [
            "settings": ["repoPath": "/a"],
            "cards": [["id": "a1", "status": "review", "planGate": ["state": "pending", "text": "A"]]],
            "tabCards": [
                ["id": "b1", "status": "review", "repoPath": "/b", "planGate": ["state": "pending", "text": "B"]],
                ["id": "b2", "status": "review", "repoPath": "/b", "planGate": ["state": "approved"]],
                ["id": "b3", "status": "review", "kind": "chat", "planGate": ["state": "pending"]],
                ["id": "a1", "status": "review", "planGate": ["state": "pending"]],
            ],
        ]
        let board = try XCTUnwrap(Board(raw))
        XCTAssertEqual(board.pendingPlans.map(\.id), ["a1", "b1"], "待っている計画だけ・会話は除く・重なりは1つにする")
        XCTAssertEqual(board.anyCard("b1")?.planGate?.text, "B")
        XCTAssertNil(board.card("b1"), "card(_:) は今のリポジトリだけ")
    }

    func testCreateCardStopsWhenTheHostSwitchedRepository() async throws {
        let (store, _) = await connectedStore()
        let firstPath = await store.current.board?.repoPath
        let pinned = try XCTUnwrap(firstPath)
        let lastPath = await store.current.board?.repoTabs.last?.path
        let other = try XCTUnwrap(lastPath)
        XCTAssertNotEqual(pinned, other)
        let before = await store.current.board?.cards.count ?? 0

        // 作る画面を開いたあとで、PC が今のリポジトリを切り替えた
        try await store.switchRepo(path: other)
        _ = await eventually { await store.current.board?.repoPath == other }
        let otherBefore = await store.current.board?.cards.count ?? 0
        let task = NewTask(title: "t", prompt: "p", autoStart: true, agent: nil, skill: nil, readOnly: false)
        do {
            _ = try await store.createCard(task, inRepo: pinned)
            XCTFail("リポジトリが替わっていたのに送った")
        } catch let e as StoreError {
            XCTAssertEqual(e, .repoChanged(expected: pinned, current: other))
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let otherAfter = await store.current.board?.cards.count ?? 0
        XCTAssertEqual(otherAfter, otherBefore, "意図しないリポジトリに作らない")

        // 作る先を今のリポジトリにし直せば作れる
        let id = try await store.createCard(task, inRepo: other)
        XCTAssertNotNil(id)
        let made = await eventually { (await store.current.board?.cards.count ?? 0) == otherBefore + 1 }
        XCTAssertTrue(made)
        XCTAssertGreaterThan(before, 0)
        await store.suspend()
    }

    func testDemoGalleryListsAndReadsMedia() async throws {
        let (store, _) = await connectedStore()
        let list = try await store.galleryList(cardId: "demo-dark")
        XCTAssertEqual(list.items.map(\.kind), [.gif, .screen, .image, .video], "新しい順に、種類ごとに 1 つずつ")
        let gif = try await store.galleryRead(id: list.items[0].id)
        XCTAssertEqual(gif.data?.prefix(3), Data("GIF".utf8))
        let video = try await store.galleryRead(id: list.items[3].id)
        XCTAssertTrue(video.tooBig, "大きすぎる動画は、PC で見てもらう表示を確かめるため")
        let empty = try await store.galleryList(cardId: "demo-login")
        XCTAssertTrue(empty.items.isEmpty, "成果物の無いタスク")
        await store.suspend()
    }

    func testGalleryItemReadsUnknownKindsAndMissingFields() throws {
        let raw: JSONValue = ["items": [["id": "c|file|a.webp", "kind": "webp", "size": .null], ["kind": "image"]]]
        let items = (raw["items"]?.arrayValue ?? []).compactMap { try? $0.decode(GalleryItem.self) }
        XCTAssertEqual(items.count, 1, "id の無いものは落とす")
        XCTAssertEqual(items[0].kind, .image, "知らない種類は画像として出す")
        XCTAssertNil(items[0].size)
        XCTAssertNil(GalleryMedia(["mediaType": "image/png"]), "中身も tooBig も無ければ読めない")
    }

    func testUnknownChannelIsRefused() async throws {
        let (store, _) = await connectedStore()
        do {
            try await store.perform("terminal:open", nil)
            XCTFail()
        } catch {
            if case .remote = error as? TransportError {} else { XCTFail("\(error)") }
        }
        await store.suspend()
    }
}
