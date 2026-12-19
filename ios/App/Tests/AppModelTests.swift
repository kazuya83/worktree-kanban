import XCTest
import KanbanCore
@testable import Worktree_Kanban

/// 本人の確認を断る（Face ID に失敗したとき）
private struct DenyAuthenticator: Authenticating {
    func authenticate(reason: String) async -> Bool { false }
}

/// 画面の状態（AppModel）を、デモ（DemoTransport）で確かめる
@MainActor
final class AppModelTests: XCTestCase {
    private var prefsURL: URL!

    override func setUp() async throws {
        prefsURL = FileManager.default.temporaryDirectory.appendingPathComponent("prefs-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: prefsURL)
    }

    private func makeModel(auth: any Authenticating = AlwaysAuthenticator(), demo: Bool = true, lock: Bool = false) -> (AppModel, DemoHost) {
        let host = DemoHost(language: "ja", replyDelay: 0)
        var prefs = AppPreferences()
        prefs.demoMode = demo
        prefs.lockOnLaunch = lock
        prefs.save(to: prefsURL)
        let model = AppModel(backend: DefaultBackend(demoHost: host), authenticator: auth, prefsURL: prefsURL)
        return (model, host)
    }

    private func waitUntil(_ what: String, timeout: Double = 5, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("待ちきれませんでした: \(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    func testStartsOnInboxAndListsEveryRepositoryOldestFirst() async throws {
        let (model, _) = makeModel()
        XCTAssertEqual(model.selectedTab, .inbox)
        try await waitUntil("つながる") { model.canOperate }
        let entries = model.inboxEntries
        // 承認2（別のリポジトリを含む）・質問・仕様の確認・計画
        XCTAssertEqual(entries.count, 5)
        XCTAssertEqual(entries.map(\.at), entries.map(\.at).sorted())
        XCTAssertTrue(entries.contains { if case .request(let i) = $0 { return i.card.id == "demo-blog" } else { return false } }, "別のリポジトリの承認も出す")
        XCTAssertTrue(entries.contains { if case .plan(let c) = $0 { return c.id == "demo-webhook" } else { return false } })
        XCTAssertNotNil(model.layout)
    }

    func testAnsweringAPermissionRemovesItFromTheInbox() async throws {
        let (model, _) = makeModel()
        try await waitUntil("つながる") { model.canOperate }
        let ok = await model.run("t") { try await $0.answerPermission(cardId: "demo-login", reqId: "perm-1", decision: .allow) }
        XCTAssertTrue(ok)
        try await waitUntil("承認が消える") { !model.inboxEntries.contains { $0.id == "p:perm-1" } }
    }

    func testAuthenticatedActionIsNotSentWhenFaceIDFails() async throws {
        let (model, _) = makeModel(auth: DenyAuthenticator())
        try await waitUntil("つながる") { model.canOperate }
        let ok = await model.runAuthenticated("t", reason: "test") { try await $0.answerPermission(cardId: "demo-login", reqId: "perm-1", decision: .always) }
        XCTAssertFalse(ok)
        XCTAssertNotNil(model.alertMessage)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(model.inboxEntries.contains { $0.id == "p:perm-1" }, "Face ID に失敗したら送らない")
    }

    func testAuthenticatedMergeIsSentAfterFaceID() async throws {
        let (model, _) = makeModel()
        try await waitUntil("つながる") { model.canOperate }
        let ok = await model.runAuthenticated("t", reason: "test") { try await $0.merge(cardId: "demo-dark", target: "main", push: false) }
        XCTAssertTrue(ok)
        try await waitUntil("マージ済みになる") { model.card("demo-dark")?.mergedInto == ["main"] }
    }

    func testOperationsAreBlockedWhileDisconnected() async throws {
        // 接続先が無い（デモでもない）ときは、つながらず、操作も送らない
        let (model, _) = makeModel(demo: false)
        XCTAssertNil(model.profile)
        XCTAssertFalse(model.canOperate)
        let ok = await model.run("t") { try await $0.startCard("demo-search") }
        XCTAssertFalse(ok)
    }

    func testDetailCutDisablesAlwaysAllow() throws {
        let (model, _) = makeModel()
        func item(card: String, detail: String) throws -> InboxItem {
            let raw: JSONValue = ["kind": "permission", "key": "p:x", "reqId": "x", "toolName": "Bash", "detail": .string(detail),
                                  "card": ["id": .string(card), "title": "t", "repoPath": "/r"]]
            return try raw.decode(InboxItem.self)
        }
        // 今のボードにないカードは、ホストが切り詰めたしるし（4000 文字＋「…」）で見分ける
        XCTAssertTrue(model.isDetailCut(try item(card: "other", detail: String(repeating: "a", count: 4000) + "…")))
        XCTAssertFalse(model.isDetailCut(try item(card: "other", detail: "{\"command\":\"ls\"}")))
    }

    func testLockOnLaunchIsOnByDefaultAndUnlocksWithFaceID() async throws {
        XCTAssertTrue(AppPreferences().lockOnLaunch, "起動時の Face ID は初期値でオン")
        let (model, _) = makeModel(lock: true)
        XCTAssertTrue(model.locked)
        await model.unlock()
        XCTAssertFalse(model.locked)
        model.scenePhaseChanged(.background)
        XCTAssertTrue(model.locked, "背面に回ったらまたロックする")
    }

    func testTurningOffLockNeedsFaceID() async throws {
        let (model, _) = makeModel(auth: DenyAuthenticator(), lock: true)
        await model.setLockOnLaunch(false)
        XCTAssertTrue(model.prefs.lockOnLaunch)
    }

    func testChatItemsComeFromTheBundledChatModel() async throws {
        let (model, _) = makeModel()
        try await waitUntil("つながる") { model.canOperate }
        model.openCard("demo-login")
        try await waitUntil("会話を読む") { !model.logs(of: "demo-login").isEmpty }
        let card = try XCTUnwrap(model.card("demo-login"))
        let items = model.chatItems(for: card, logs: model.logs(of: "demo-login"))
        XCTAssertEqual(items.first?.kind, .user)
        XCTAssertTrue(items.contains { $0.kind == .assistant })
    }

    func testSwitchingRepositoryChangesTheBoard() async throws {
        let (model, _) = makeModel()
        try await waitUntil("つながる") { model.canOperate }
        let blog = try XCTUnwrap(model.board?.repoTabs.first { $0.name == "blog" })
        await model.switchRepo(blog.path)
        try await waitUntil("切り替わる") { model.board?.repoPath == blog.path }
        XCTAssertEqual(model.inboxEntries.count, 4, "計画の確認は今のリポジトリの分だけ。承認・質問は全リポジトリのまま")
    }

    func testProfilesAreSavedToAFile() async throws {
        let (model, _) = makeModel(demo: false)
        model.addProfile(ConnectionProfile(host: "my-mac", user: "me"))
        let saved = AppPreferences.load(from: prefsURL)
        XCTAssertEqual(saved.profiles.map(\.host), ["my-mac"])
        XCTAssertEqual(saved.currentProfileId, saved.profiles.first?.id)
        await model.deleteProfile(saved.profiles[0])
        XCTAssertEqual(AppPreferences.load(from: prefsURL).profiles, [])
    }
}
