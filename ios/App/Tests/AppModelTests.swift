import XCTest
import UIKit
import KanbanCore
@testable import Worktree_Kanban

/// 本人の確認を断る（Face ID に失敗したとき）
private struct DenyAuthenticator: Authenticating {
    /// 確かめようがない理由（パスコードを設定していない端末のつもり）。nil なら Face ID に失敗しただけ
    var why: String? = nil
    func authenticate(reason: String) async -> Bool { false }
    func unavailableReason() -> String? { why }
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

    func testAgentIconIsShownOnlyAtTheStartOfEachAgentsTurn() {
        let items = [
            ChatItem(id: 0, kind: .user, text: "直して"),
            ChatItem(id: 1, kind: .assistant, text: "見ます", agent: "claude"),
            ChatItem(id: 2, kind: .tool, text: "a.js", agent: "claude", toolName: "Read"),
            ChatItem(id: 3, kind: .assistant, text: "直しました", agent: "claude"),
            ChatItem(id: 4, kind: .notice, text: "レビューに出しました"),
            ChatItem(id: 5, kind: .assistant, text: "続きです", agent: ""),
            ChatItem(id: 6, kind: .assistant, text: "別の案です", agent: "codex"),
            ChatItem(id: 7, kind: .user, text: "ありがとう"),
            ChatItem(id: 8, kind: .assistant, text: "どういたしまして", agent: "claude"),
        ]
        XCTAssertEqual(ChatItem.assistantHeads(items, defaultAgent: "claude"), [1, 6, 8])
    }

    func testAgentIconAssetsExistForEveryKnownAgent() {
        for agent in AgentInfo.shortNames.keys.sorted() + ["unknown-agent"] {
            XCTAssertNotNil(UIImage(named: AgentInfo.iconAsset(agent)), "\(agent) のアイコンがアセットにない")
        }
        XCTAssertEqual(AgentInfo.iconAsset("unknown-agent"), "AgentIcons/bot")
        XCTAssertEqual(AgentInfo.shortName("codex"), "Codex")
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

    // MARK: - ロック中・本人の確認ができないとき

    func testOperationsAreRefusedWhileLocked() async throws {
        let (model, _) = makeModel(lock: true)
        XCTAssertTrue(model.locked)
        try await waitUntil("つながる") { model.canOperate }
        // ロック画面の下に残ったシートから押されても送らない
        let ok = await model.run("t") { try await $0.answerPermission(cardId: "demo-login", reqId: "perm-1", decision: .allow) }
        XCTAssertFalse(ok)
        XCTAssertNotNil(model.alertMessage)
        model.alertMessage = nil
        let merged = await model.runAuthenticated("m", reason: "test") { try await $0.merge(cardId: "demo-dark", target: "main", push: false) }
        XCTAssertFalse(merged)
        let fetched = await model.fetch { try await $0.diff(cardId: "demo-dark") }
        XCTAssertNil(fetched)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(model.inboxEntries.contains { $0.id == "p:perm-1" }, "ロック中は承認を送らない")
        XCTAssertNotEqual(model.card("demo-dark")?.mergedInto, ["main"], "ロック中はマージしない")

        // ロックを解除すれば送れる
        await model.unlock()
        XCTAssertFalse(model.locked)
        let after = await model.run("t") { try await $0.answerPermission(cardId: "demo-login", reqId: "perm-1", decision: .allow) }
        XCTAssertTrue(after)
    }

    func testNoPasscodeKeepsTheAppLockedAndShowsWhy() async throws {
        let (model, _) = makeModel(auth: DenyAuthenticator(why: "no passcode"), lock: true)
        await model.unlock()
        XCTAssertTrue(model.locked, "本人かを確かめられない端末では、ロックを解除しない")
        XCTAssertEqual(model.authUnavailableReason, "no passcode")
    }

    func testNoPasscodeRefusesMergeAndAlwaysAllow() async throws {
        let (model, _) = makeModel(auth: DenyAuthenticator(why: "no passcode"))
        try await waitUntil("つながる") { model.canOperate }
        let ok = await model.runAuthenticated("t", reason: "test") { try await $0.answerPermission(cardId: "demo-login", reqId: "perm-1", decision: .always) }
        XCTAssertFalse(ok, "パスコードが無くても、確かめずに通さない")
        XCTAssertEqual(model.alertMessage, "no passcode", "理由を出す")
        let merged = await model.runAuthenticated("m", reason: "test") { try await $0.merge(cardId: "demo-dark", target: "main", push: false) }
        XCTAssertFalse(merged)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(model.inboxEntries.contains { $0.id == "p:perm-1" })
        XCTAssertNotEqual(model.card("demo-dark")?.mergedInto, ["main"])
    }

    func testDeviceAuthenticatorRefusesWhenItCannotAuthenticate() async throws {
        let auth = DeviceAuthenticator()
        guard auth.unavailableReason() != nil else {
            throw XCTSkip("この端末では本人の確認を使えるので、確かめられない（パスコードの無いシミュレーターで確かめる）")
        }
        let ok = await auth.authenticate(reason: "test")
        XCTAssertFalse(ok, "パスコードの無い端末で、確認なしに通さない")
    }

    // MARK: - シートの中の失敗の知らせ

    func testFailuresWhileASheetIsOpenAreShownByTheTopSheet() async throws {
        let (model, _) = makeModel(demo: false)
        XCTAssertEqual(model.sheetDepth, 0)
        // マージのシートを開いた（いちばん上は深さ 1 のシート）
        let merge = model.sheetAppeared()
        XCTAssertEqual(merge, 1)
        // つながっていないので送れない → 知らせはシートの深さ（1）で出す
        let ok = await model.run("merge") { try await $0.merge(cardId: "x", target: "main", push: false) }
        XCTAssertFalse(ok)
        XCTAssertNotNil(model.alertMessage)
        XCTAssertEqual(model.sheetDepth, merge, "シートが開いている間は、親の画面（深さ 0）では出さない")
        // 理由を書くシートを重ねたら、そちらが出す
        let reason = model.sheetAppeared()
        XCTAssertEqual(reason, 2)
        model.sheetDisappeared()
        model.sheetDisappeared()
        XCTAssertEqual(model.sheetDepth, 0, "シートを閉じたら親の画面に戻る")
        model.sheetDisappeared()
        XCTAssertEqual(model.sheetDepth, 0, "0 より小さくしない")
    }

    // MARK: - ギャラリー

    func testGalleryOfATaskCanBeListedAndRead() async throws {
        let (model, _) = makeModel()
        try await waitUntil("つながる") { model.canOperate }
        XCTAssertTrue(model.allows("gallery:list"), "デモ（SSH と同じ）ではギャラリーを読める")
        let fetched = await model.fetch { try await $0.galleryList(cardId: "demo-dark") }
        let list = try XCTUnwrap(fetched)
        XCTAssertEqual(list.items.count, 4)
        let gif = try XCTUnwrap(list.items.first { $0.kind == .gif })
        let read = await model.galleryMedia(gif.id, quietly: false)
        let media = try XCTUnwrap(read)
        XCTAssertNotNil(media.data)
        XCTAssertNotNil(GalleryImages.thumbnail(try XCTUnwrap(media.data), maxPixel: 120), "一覧のマスに縮小して出せる")
        XCTAssertNotNil(GalleryImages.animated(try XCTUnwrap(media.data))?.images, "GIF は動く画像にする")
        let video = try XCTUnwrap(list.items.first { $0.kind == .video })
        let readBig = await model.galleryMedia(video.id, quietly: false)
        let big = try XCTUnwrap(readBig)
        XCTAssertTrue(big.tooBig, "大きすぎるものは中身なしで、PC で見てもらう")
    }
}
