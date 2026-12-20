import XCTest
import KanbanCore
import KanbanSSH
@testable import Worktree_Kanban

/// 決まった失敗を返す通信（SSH の代わり。つなぐ流れの画面の状態を確かめる）
private struct FailingTransport: BoardTransport, @unchecked Sendable {
    let error: any Error
    let events: AsyncStream<BoardEvent> = AsyncStream { $0.finish() }
    func connect(_ credential: Credential) async throws -> Session { throw error }
    func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue { throw TransportError.notConnected }
    func close() async {}
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

private struct FailingBackend: ConnectionBackend, @unchecked Sendable {
    let error: any Error
    let tokens: MemoryTokenStore
    let connects: Counter
    func makeTransport(for profile: ConnectionProfile) -> BoardStore.TransportFactory {
        let e = error
        let c = connects
        return {
            c.add()
            return FailingTransport(error: e)
        }
    }
    func tokenStore(for profile: ConnectionProfile) -> any TokenStore { tokens }
    func publicKey() async -> String? { "ecdsa-sha2-nistp256 AAAA test" }
    func createKey() async throws -> String { "ecdsa-sha2-nistp256 AAAA test" }
    func forget(_ profile: ConnectionProfile, remaining: [ConnectionProfile]) async {}
}

/// デモのホストにつなぎ、PC の目印（pcId）を返す通信（QR のコードでもペアリングできる）
private final class PcTransport: BoardTransport, @unchecked Sendable {
    let inner: DemoTransport
    let pcId: String?
    var events: AsyncStream<BoardEvent> { inner.events }
    init(host: DemoHost, pcId: String?) {
        inner = DemoTransport(host: host)
        self.pcId = pcId
    }
    func connect(_ credential: Credential) async throws -> Session {
        var s: Session
        switch credential {
        case .pairingCode: s = try await inner.connect(.pairingCode("123456"))
        case .token: s = try await inner.connect(credential)
        }
        s.pcId = pcId
        return s
    }
    func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue { try await inner.invoke(channel, arg) }
    func close() async { await inner.close() }
}

private struct PcBackend: ConnectionBackend, @unchecked Sendable {
    let host = DemoHost(language: "ja", replyDelay: 0)
    /// つないだ PC が返す目印（nil なら前の版の PC）
    let pcId: String?
    /// 接続先ごとに違う PC にする（接続先の id → pcId。無ければ pcId）
    var pcIds: [String: String] = [:]
    let forgotten = Counter()
    func makeTransport(for profile: ConnectionProfile) -> BoardStore.TransportFactory {
        let h = host
        let id = pcIds[profile.id] ?? pcId
        return { PcTransport(host: h, pcId: id) }
    }
    func tokenStore(for profile: ConnectionProfile) -> any TokenStore { MemoryTokenStore(token: DemoHost.token) }
    func publicKey() async -> String? { "ecdsa-sha2-nistp256 AAAA test" }
    func createKey() async throws -> String { "ecdsa-sha2-nistp256 AAAA test" }
    func forget(_ profile: ConnectionProfile, remaining: [ConnectionProfile]) async { forgotten.add() }
}

/// つなぐ途中で何かをしてから（背面に回ってロックされるなど）、決まった失敗を返す通信
private struct HookBackend: ConnectionBackend, @unchecked Sendable {
    let onConnect: @Sendable () async -> Void
    let error: any Error
    private struct T: BoardTransport, @unchecked Sendable {
        let onConnect: @Sendable () async -> Void
        let error: any Error
        let events: AsyncStream<BoardEvent> = AsyncStream { $0.finish() }
        func connect(_ credential: Credential) async throws -> Session {
            await onConnect()
            throw error
        }
        func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue { throw TransportError.notConnected }
        func close() async {}
    }
    func makeTransport(for profile: ConnectionProfile) -> BoardStore.TransportFactory {
        let (hook, e) = (onConnect, error)
        return { T(onConnect: hook, error: e) }
    }
    func tokenStore(for profile: ConnectionProfile) -> any TokenStore { MemoryTokenStore() }
    func publicKey() async -> String? { "ecdsa-sha2-nistp256 AAAA test" }
    func createKey() async throws -> String { "ecdsa-sha2-nistp256 AAAA test" }
    func forget(_ profile: ConnectionProfile, remaining: [ConnectionProfile]) async {}
}

/// 初めての接続の流れ・再接続・止まったときの表示を、AppModel で確かめる
@MainActor
final class ConnectionFlowTests: XCTestCase {
    private var prefsURL: URL!

    override func setUp() async throws {
        prefsURL = FileManager.default.temporaryDirectory.appendingPathComponent("prefs-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: prefsURL)
    }

    private func waitUntil(_ what: String, timeout: Double = 5, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("待ちきれませんでした: \(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// 接続先が1つあり、トークンも保存してある状態（2回目からの起動）で、決まった失敗を返す
    private func modelWithSavedHost(failingWith error: any Error) -> (AppModel, Counter) {
        var prefs = AppPreferences()
        prefs.lockOnLaunch = false
        let p = ConnectionProfile(host: "my-mac", user: "me")
        prefs.profiles = [p]
        prefs.currentProfileId = p.id
        prefs.save(to: prefsURL)
        let counter = Counter()
        let backend = FailingBackend(error: error, tokens: MemoryTokenStore(token: "saved"), connects: counter)
        return (AppModel(backend: backend, authenticator: AlwaysAuthenticator(), prefsURL: prefsURL), counter)
    }

    func testFirstLaunchShowsWelcomeUntilAHostOrDemoIsChosen() {
        var prefs = AppPreferences()
        prefs.lockOnLaunch = false
        prefs.save(to: prefsURL)
        let model = AppModel(backend: DefaultBackend(demoHost: DemoHost(language: "ja", replyDelay: 0)), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        XCTAssertTrue(model.needsOnboarding, "初めて開いたら、はじめの画面を出す")
        model.setDemoMode(true)
        XCTAssertFalse(model.needsOnboarding)
        model.setDemoMode(false)
        model.addProfile(ConnectionProfile(host: "my-mac", user: "me"))
        XCTAssertFalse(model.needsOnboarding)
    }

    func testSecondLaunchConnectsToTheLastHostWithoutAsking() async throws {
        let (model, counter) = modelWithSavedHost(failingWith: TransportError.connectFailed("no route"))
        XCTAssertFalse(model.needsOnboarding)
        XCTAssertEqual(model.profile?.host, "my-mac", "前回の接続先を選んだまま開く")
        try await waitUntil("開くだけでつなぎにいく") { counter.value >= 1 }
        try await waitUntil("つなげなかった理由を出す") { model.snapshot?.lastError == "no route" }
    }

    func testBadTokenGoesBackToCodeEntry() async throws {
        let (model, _) = modelWithSavedHost(failingWith: TransportError.badToken("BAD_TOKEN"))
        try await waitUntil("6桁のコードの入力を出す") { model.showPairing }
        if case .needsPairing = model.connection {} else { XCTFail("ペアリングに戻す: \(model.connection)") }
    }

    func testUnregisteredKeyStopsRetryingAndShowsWhy() async throws {
        let (model, counter) = modelWithSavedHost(failingWith: SSHTransportError.publicKeyRejected)
        try await waitUntil("止める") { if case .stopped = model.connection { return true } else { return false } }
        guard case .stopped(let message) = model.connection else { return }
        XCTAssertTrue(message.contains(".pub"), "公開鍵を登録するよう出す: \(message)")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(counter.value, 1, "待っても直らないので、自動では試さない")
        XCTAssertFalse(model.showPairing)
        // 「もう一度つなぐ」で試し直す
        model.retryConnection()
        try await waitUntil("もう一度試す") { counter.value == 2 }
    }

    func testHostKeyIsAskedOnlyWhileAPersonIsPairing() async throws {
        let prompt = HostKeyPrompt()
        let unattended = await prompt.ask(hostLabel: "my-mac", algorithm: "ssh-ed25519", fingerprint: "SHA256:abc")
        XCTAssertFalse(unattended, "自動の再接続では聞かずに断る")

        prompt.beginInteractive()
        let answer = Task { await prompt.ask(hostLabel: "my-mac", algorithm: "ssh-ed25519", fingerprint: "SHA256:abc") }
        try await waitUntil("指紋を出す") { prompt.question != nil }
        XCTAssertEqual(prompt.question?.fingerprint, "SHA256:abc")
        prompt.answer(true)
        let ok = await answer.value
        XCTAssertTrue(ok)
        XCTAssertNil(prompt.question)

        // シートを閉じたら、待っている問いは断る
        let pending = Task { await prompt.ask(hostLabel: "my-mac", algorithm: "ssh-ed25519", fingerprint: "SHA256:abc") }
        try await waitUntil("指紋を出す") { prompt.question != nil }
        prompt.endInteractive()
        let rejected = await pending.value
        XCTAssertFalse(rejected)
    }

    func testFingerprintCommandMatchesTheHostKeyType() {
        XCTAssertTrue(HostKeyConfirmation.commands(for: "ssh-ed25519").contains("/etc/ssh/ssh_host_ed25519_key.pub"))
        XCTAssertTrue(HostKeyConfirmation.commands(for: "ecdsa-sha2-nistp256").contains("ssh_host_ecdsa_key.pub"))
        XCTAssertTrue(HostKeyConfirmation.commands(for: "rsa-sha2-512").contains("ssh_host_rsa_key.pub"))
    }

    func testAddingTheSameProfileAgainReplacesIt() {
        var prefs = AppPreferences()
        prefs.lockOnLaunch = false
        prefs.save(to: prefsURL)
        let model = AppModel(backend: DefaultBackend(demoHost: DemoHost(language: "ja", replyDelay: 0)), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        var p = ConnectionProfile(host: "my-mac", user: "me")
        model.addProfile(p)
        p.user = "kazu"
        model.addProfile(p)
        XCTAssertEqual(model.prefs.profiles.count, 1, "コードを入れ直してもう一度押しても、接続先は増やさない")
        XCTAssertEqual(model.profile?.user, "kazu")
    }

    /// 本番の作り方（AppBackend）: 鍵・トークン・ホストの鍵を Vault に置き、鍵が無ければ理由を出して止める
    func testAppBackendKeepsSecretsInTheVault() async throws {
        let secrets = MemorySecretStore()
        let backend = AppBackend(demoHost: DemoHost(language: "ja", replyDelay: 0), vault: Vault(store: secrets, useSecureEnclave: false), hostKeys: HostKeyPrompt())
        let profile = ConnectionProfile(host: "My-Mac", port: 2222, user: "me")

        let noKey = await backend.publicKey()
        XCTAssertNil(noKey)
        do {
            _ = try await backend.makeTransport(for: profile)().connect(.pairingCode("123456"))
            XCTFail("鍵が無いのにつながった")
        } catch let e as SSHTransportError {
            XCTAssertEqual(e, .noClientKey)
        }

        let line = try await backend.createKey()
        XCTAssertTrue(line.hasPrefix("ecdsa-sha2-nistp256 "))
        XCTAssertTrue(line.hasSuffix(" worktree-kanban-iphone"))
        let again = await backend.publicKey()
        XCTAssertEqual(again, line)
        XCTAssertTrue(backend.makeTransport(for: profile)() is SSHTransport)

        try await backend.tokenStore(for: profile).saveToken("tok")
        try await backend.vault.knownHosts.trustHostKey("ssh-ed25519 AAAA", for: "my-mac:2222")
        // 同じホスト・ポートの別の接続先が残っていれば、ホストの鍵は残す（その接続先が自動でつなぎ直せるように）
        let sibling = ConnectionProfile(name: "別のユーザー", host: "My-Mac", port: 2222, user: "other")
        try await backend.tokenStore(for: sibling).saveToken("tok-sibling")
        await backend.forget(profile, remaining: [sibling])
        let sharedKey = await backend.vault.knownHosts.knownHostKey(for: "my-mac:2222")
        XCTAssertEqual(sharedKey, "ssh-ed25519 AAAA", "ほかの接続先が使うホストの鍵は消さない")
        let siblingToken = await backend.tokenStore(for: sibling).loadToken()
        XCTAssertEqual(siblingToken, "tok-sibling", "ほかの接続先のトークンは消さない")

        await backend.forget(profile, remaining: [])
        let token = await backend.tokenStore(for: profile).loadToken()
        XCTAssertNil(token, "接続先を消したら、トークンも消す")
        let hostKey = await backend.vault.knownHosts.knownHostKey(for: "my-mac:2222")
        XCTAssertNil(hostKey, "ホストの鍵も消す")
        let kept = await backend.publicKey()
        XCTAssertEqual(kept, line, "この iPhone の鍵は、ほかの接続先でも使うので残す")

        // デモは Vault を使わない
        XCTAssertTrue(backend.makeTransport(for: .demo)() is DemoTransport)
    }

    // MARK: - QR コード（Cloudflare 経由）

    func testOldSavedProfilesWithoutTunnelURLAreStillSSH() throws {
        // 前の版で保存した一覧（tunnelURL の項目が無い）も読める
        let old = #"{"profiles":[{"id":"a","name":"","host":"my-mac","port":22,"user":"me","isDemo":false}],"currentProfileId":"a","lockOnLaunch":true,"demoMode":false}"#
        try Data(old.utf8).write(to: prefsURL)
        let prefs = AppPreferences.load(from: prefsURL)
        XCTAssertEqual(prefs.profiles.count, 1)
        XCTAssertFalse(prefs.profiles[0].isTunnel)
        XCTAssertNil(prefs.profiles[0].tunnelURL)
    }

    func testScanningAQRCodeAddsATunnelConnectionAndPairs() async throws {
        var prefs = AppPreferences()
        prefs.lockOnLaunch = false
        prefs.save(to: prefsURL)
        let counter = Counter()
        let backend = FailingBackend(error: TransportError.pairingFailed("コードが違います"), tokens: MemoryTokenStore(), connects: counter)
        let model = AppModel(backend: backend, authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let link = try XCTUnwrap(MobilePairLink(string: "https://abc-def.trycloudflare.com/#pair=K7QH4M2X"))

        // つなげなければ理由を返し、足した接続先は残さない
        let error = await model.connectByQR(link)
        XCTAssertEqual(error, "コードが違います")
        XCTAssertTrue(model.prefs.profiles.isEmpty, "つなげなかった QR の接続先は消す")
        XCTAssertGreaterThanOrEqual(counter.value, 1, "QR のコードでペアリングを試した")
    }

    // MARK: - 同じ PC の接続先を増やさない

    private func savePrefs(_ profiles: [ConnectionProfile], current: String?) {
        var prefs = AppPreferences()
        prefs.lockOnLaunch = false
        prefs.profiles = profiles
        prefs.currentProfileId = current
        prefs.save(to: prefsURL)
    }

    func testOldSavedProfilesHaveNoPcId() throws {
        let old = #"{"profiles":[{"id":"a","name":"","host":"x.trycloudflare.com","port":443,"user":"","isDemo":false,"tunnelURL":"https://x.trycloudflare.com"}],"currentProfileId":"a","lockOnLaunch":true,"demoMode":false}"#
        try Data(old.utf8).write(to: prefsURL)
        let prefs = AppPreferences.load(from: prefsURL)
        XCTAssertEqual(prefs.profiles.count, 1, "前の版で保存した一覧（pcId の項目が無い）も読める")
        XCTAssertNil(prefs.profiles[0].pcId)
    }

    func testQRFromTheSamePcReplacesTheURLInsteadOfAddingAConnection() async throws {
        let old = ConnectionProfile.tunnel(URL(string: "https://old-url.trycloudflare.com")!, id: "a", pcId: "pc-1")
        var named = old
        named.name = "家の Mac"
        let other = ConnectionProfile(id: "s", host: "my-mac", user: "me")
        savePrefs([named, other], current: "s")
        let model = AppModel(backend: PcBackend(pcId: "pc-1"), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let link = try XCTUnwrap(MobilePairLink(string: "https://new-url.trycloudflare.com/#pair=K7QH4M2X&pc=pc-1"))
        XCTAssertTrue(model.qrReplaceCandidates(for: link).isEmpty, "目印のある QR では聞かない")

        let error = await model.connectByQR(link)
        XCTAssertNil(error)
        XCTAssertEqual(model.prefs.profiles.count, 2, "QR を読み直しても、接続先は増やさない")
        XCTAssertFalse(model.prefs.profiles.contains { $0.id == "a" }, "つないだ PC が同じだと確かめてから、古い接続先を消す")
        let replaced = try XCTUnwrap(model.prefs.profiles.first { $0.isTunnel })
        XCTAssertEqual(replaced.tunnelURL, "https://new-url.trycloudflare.com", "URL を新しいものにする")
        XCTAssertEqual(replaced.name, "家の Mac", "付けた名前は引き継ぐ")
        XCTAssertEqual(replaced.pcId, "pc-1")
        XCTAssertEqual(model.profile?.id, replaced.id, "置き換えた接続先につなぐ")
    }

    func testQRWhosePcIdDoesNotMatchTheConnectedPcKeepsTheOldConnection() async throws {
        // QR の目印は pc-1 だが、実際につないだ PC は pc-9 と答えた → 別の PC なので、pc-1 の接続先は消さない
        var old = ConnectionProfile.tunnel(URL(string: "https://old-url.trycloudflare.com")!, id: "a", pcId: "pc-1")
        old.name = "家の Mac"
        savePrefs([old], current: "a")
        let model = AppModel(backend: PcBackend(pcId: "pc-9"), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let link = try XCTUnwrap(MobilePairLink(string: "https://new-url.trycloudflare.com/#pair=K7QH4M2X&pc=pc-1"))
        let error = await model.connectByQR(link)
        XCTAssertNil(error)
        let kept = try XCTUnwrap(model.prefs.profiles.first { $0.id == "a" }, "目印が食い違えば、前の接続先を残す")
        XCTAssertEqual(kept.tunnelURL, "https://old-url.trycloudflare.com")
        XCTAssertEqual(kept.name, "家の Mac")
        XCTAssertEqual(kept.pcId, "pc-1")
        let added = try XCTUnwrap(model.prefs.profiles.first { $0.id != "a" })
        XCTAssertEqual(added.tunnelURL, "https://new-url.trycloudflare.com")
        XCTAssertEqual(added.name, "", "別の PC には前の名前を引き継がない")
        // 自動で見つけた候補（QR の目印）は、つないだ PC が同じ目印を返したときだけ置き換える
        XCTAssertTrue(AppModel.isSamePc(old: "pc-1", connected: "pc-1", chosen: false))
        XCTAssertFalse(AppModel.isSamePc(old: "pc-1", connected: nil, chosen: false))
        XCTAssertFalse(AppModel.isSamePc(old: "pc-1", connected: "pc-9", chosen: false))
        // 人が選んだ候補は、両方に目印があって食い違うときだけ断る
        XCTAssertTrue(AppModel.isSamePc(old: nil, connected: "pc-9", chosen: true))
        XCTAssertTrue(AppModel.isSamePc(old: "pc-1", connected: nil, chosen: true))
        XCTAssertFalse(AppModel.isSamePc(old: "pc-1", connected: "pc-9", chosen: true))
    }

    func testNewPcQRCanReplaceAConnectionAddedByAnOlderVersion() async throws {
        // 前の版で足した接続先（目印なし）がある状態で、新しい版の PC の URL が変わった QR を読む
        var legacy = ConnectionProfile.tunnel(URL(string: "https://old-url.trycloudflare.com")!, id: "a")
        legacy.name = "家の Mac"
        let ssh = ConnectionProfile(id: "s", host: "my-mac", user: "me")
        let known = ConnectionProfile.tunnel(URL(string: "https://work.trycloudflare.com")!, id: "w", pcId: "pc-2")
        savePrefs([legacy, ssh, known], current: "a")
        let model = AppModel(backend: PcBackend(pcId: "pc-1"), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let link = try XCTUnwrap(MobilePairLink(string: "https://new-url.trycloudflare.com/#pair=K7QH4M2X&pc=pc-1"))
        XCTAssertEqual(model.qrReplaceCandidates(for: link).map(\.id), ["a"], "どの PC か分からない接続先だけを、置き換える候補に出す")

        let error = await model.connectByQR(link, replacing: "a")
        XCTAssertNil(error)
        XCTAssertFalse(model.prefs.profiles.contains { $0.id == "a" }, "選んだ接続先を置き換える")
        let replaced = try XCTUnwrap(model.prefs.profiles.first { $0.tunnelURL == "https://new-url.trycloudflare.com" })
        XCTAssertEqual(replaced.name, "家の Mac")
        XCTAssertEqual(replaced.pcId, "pc-1", "これからは目印で自動で置き換えられる")
        XCTAssertEqual(Set(model.prefs.profiles.map(\.id)), [replaced.id, "s", "w"])
        let again = try XCTUnwrap(MobilePairLink(string: "https://newer-url.trycloudflare.com/#pair=K7QH4M2X&pc=pc-1"))
        XCTAssertTrue(model.qrReplaceCandidates(for: again).isEmpty, "移したあとは聞かない")
    }

    func testFailedQRReplacementPutsTheOldURLBack() async throws {
        let old = ConnectionProfile.tunnel(URL(string: "https://old-url.trycloudflare.com")!, id: "a", pcId: "pc-1")
        savePrefs([old], current: "a")
        let backend = FailingBackend(error: TransportError.pairingFailed("コードが違います"), tokens: MemoryTokenStore(), connects: Counter())
        let model = AppModel(backend: backend, authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let link = try XCTUnwrap(MobilePairLink(string: "https://new-url.trycloudflare.com/#pair=K7QH4M2X&pc=pc-1"))
        let error = await model.connectByQR(link)
        XCTAssertEqual(error, "コードが違います")
        XCTAssertEqual(model.prefs.profiles.map(\.tunnelURL), ["https://old-url.trycloudflare.com"], "つなげなければ元の URL に戻す")
    }

    func testOldPcQRAsksWhichConnectionToReplace() throws {
        let tunnel = ConnectionProfile.tunnel(URL(string: "https://old-url.trycloudflare.com")!, id: "a")
        let ssh = ConnectionProfile(id: "s", host: "my-mac", user: "me")
        savePrefs([tunnel, ssh], current: "a")
        let model = AppModel(backend: DefaultBackend(demoHost: DemoHost(language: "ja", replyDelay: 0)), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let legacy = try XCTUnwrap(MobilePairLink(string: "https://new-url.trycloudflare.com/#pair=K7QH4M2X"))
        XCTAssertEqual(model.qrReplaceCandidates(for: legacy).map(\.id), ["a"], "目印の無い QR では、Cloudflare 経由の接続先を置き換えるか聞く（SSH は出さない）")
        XCTAssertTrue(model.qrReplaceCandidates(for: legacy, replacing: "a").isEmpty, "置き換える先が決まっていれば聞かない")
        let same = try XCTUnwrap(MobilePairLink(string: "https://old-url.trycloudflare.com/#pair=K7QH4M2X"))
        XCTAssertTrue(model.qrReplaceCandidates(for: same).isEmpty, "同じ URL ならそれを使うので聞かない")
    }

    func testChoosingAConnectionForAnOldPcQRReplacesItEvenIfItHasAPcId() async throws {
        // 前の版の PC の QR（目印なし）で、目印を持つ接続先を「置き換える」と選ぶ。つないだ PC は目印を返さない
        var old = ConnectionProfile.tunnel(URL(string: "https://old-url.trycloudflare.com")!, id: "a", pcId: "pc-1")
        old.name = "家の Mac"
        savePrefs([old], current: "a")
        let model = AppModel(backend: PcBackend(pcId: nil), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let legacy = try XCTUnwrap(MobilePairLink(string: "https://new-url.trycloudflare.com/#pair=K7QH4M2X"))
        XCTAssertEqual(model.qrReplaceCandidates(for: legacy).map(\.id), ["a"], "候補に出す")
        let error = await model.connectByQR(legacy, replacing: "a")
        XCTAssertNil(error)
        XCTAssertEqual(model.prefs.profiles.count, 1, "候補に出したものを選んだら、置き換える（増やさない）")
        XCTAssertEqual(model.prefs.profiles.first?.tunnelURL, "https://new-url.trycloudflare.com")
        XCTAssertEqual(model.prefs.profiles.first?.name, "家の Mac")
    }

    func testQRConnectionThatFailsWhileTheAppLocksIsStillCleanedUp() async throws {
        // ペアリングの途中で背面に回ってロックされ、そのまま失敗する。足した接続先はロック中でも消す
        let ssh = ConnectionProfile(id: "s", host: "my-mac", user: "me")
        var prefs = AppPreferences()
        prefs.lockOnLaunch = true
        prefs.profiles = [ssh]
        prefs.currentProfileId = "s"
        prefs.save(to: prefsURL)
        let box = ModelBox()
        let backend = HookBackend(onConnect: { await MainActor.run { box.model?.scenePhaseChanged(.background) } },
                                  error: TransportError.pairingFailed("コードが違います"))
        let model = AppModel(backend: backend, authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        box.model = model
        await model.unlock()
        XCTAssertFalse(model.locked)
        let link = try XCTUnwrap(MobilePairLink(string: "https://new-url.trycloudflare.com/#pair=K7QH4M2X&pc=pc-1"))
        let error = await model.connectByQR(link)
        XCTAssertNotNil(error)
        XCTAssertTrue(model.locked, "途中でロックされた")
        XCTAssertEqual(model.prefs.profiles.map(\.id), ["s"], "つなげなかった QR の接続先は、ロック中でも残さない")
        XCTAssertEqual(model.prefs.currentProfileId, "s", "選んでいた接続先に戻す")
        XCTAssertEqual(AppPreferences.load(from: prefsURL).profiles.map(\.id), ["s"])
    }

    func testAddingAnSSHConnectionWithTheSameAddressReplacesIt() async {
        var first = ConnectionProfile(id: "s", name: "仕事の Mac", host: "My-Mac", user: "me")
        first.pcId = "pc-1"
        savePrefs([first], current: "s")
        let model = AppModel(backend: DefaultBackend(demoHost: DemoHost(language: "ja", replyDelay: 0)), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let used = await model.addSSHProfile(ConnectionProfile(name: "新しい名前", host: "my-mac", user: "me"))
        XCTAssertEqual(used.id, "s")
        XCTAssertTrue(used.existed, "前からあった接続先は、つながらないまま閉じても消さない")
        XCTAssertEqual(model.prefs.profiles.count, 1, "同じ user@host:port なら増やさない")
        XCTAssertEqual(model.prefs.profiles[0].name, "仕事の Mac", "つながるまでは、前からある接続先の名前を替えない")
        XCTAssertEqual(model.prefs.profiles[0].host, "My-Mac")
        XCTAssertEqual(model.prefs.profiles[0].pcId, "pc-1")
        model.applySSHName("新しい名前", to: "s")
        XCTAssertEqual(model.prefs.profiles[0].name, "新しい名前", "つながったら、入れた名前を付ける")
        model.applySSHName("", to: "s")
        XCTAssertEqual(model.prefs.profiles[0].name, "新しい名前", "名前を空にしたときは前の名前のまま")
        let other = await model.addSSHProfile(ConnectionProfile(host: "my-mac", port: 2222, user: "me"))
        XCTAssertFalse(other.existed, "ポートが違えば別の接続先")
        XCTAssertEqual(model.prefs.profiles.count, 2)
    }

    func testRetryingWithAnotherAddressDoesNotOverwriteAnExistingConnection() async throws {
        let saved = ConnectionProfile(id: "s", name: "仕事の Mac", host: "my-mac", user: "me")
        savePrefs([saved], current: "s")
        let model = AppModel(backend: DefaultBackend(demoHost: DemoHost(language: "ja", replyDelay: 0)), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        // 入力の画面と同じ流れ: 1回目は前からある接続先と同じアドレス → つなげず、アドレスを直して押し直す
        let first = await model.addSSHProfile(ConnectionProfile(id: "form", host: "my-mac", user: "me"))
        XCTAssertEqual(first.id, "s")
        XCTAssertTrue(first.existed)
        let retry = await model.addSSHProfile(ConnectionProfile(id: first.id, host: "100.64.0.9", user: "me"), owned: first.existed ? nil : first.id)
        XCTAssertNotEqual(retry.id, "s", "前からある接続先の id でも、アドレスが違えば上書きしない")
        XCTAssertFalse(retry.existed, "新しく足した方は、つながらないまま閉じたら消す")
        let kept = try XCTUnwrap(model.prefs.profiles.first { $0.id == "s" })
        XCTAssertEqual(kept.host, "my-mac", "元の接続先はそのまま残る")
        XCTAssertEqual(kept.name, "仕事の Mac")
        XCTAssertEqual(model.prefs.profiles.count, 2)

        // キャンセル（入力の画面の cancel と同じ: 自分で足したものだけ消す）
        await model.cancelSSHProfile(id: retry.id, added: !retry.existed, previousCurrent: "s")
        XCTAssertEqual(model.prefs.profiles.map(\.id), ["s"], "キャンセルしても、前からある接続先は残る")
    }

    func testFailedSSHConnectionToAnExistingHostKeepsItsSettingsAfterCancel() async throws {
        let saved = ConnectionProfile(id: "s", name: "仕事の Mac", host: "my-mac", user: "me")
        let other = ConnectionProfile(id: "o", host: "home-mac", user: "me")
        savePrefs([saved, other], current: "o")
        let backend = FailingBackend(error: TransportError.pairingFailed("コードが違います"), tokens: MemoryTokenStore(), connects: Counter())
        let model = AppModel(backend: backend, authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        // 前からある接続先と同じアドレスに、別の名前を入れてつなぐ → 認証に失敗 → キャンセル
        let used = await model.addSSHProfile(ConnectionProfile(id: "form", name: "入れた名前", host: "my-mac", user: "me"))
        XCTAssertTrue(used.existed)
        let error = await model.pair(code: "123456")
        XCTAssertEqual(error, "コードが違います")
        await model.cancelSSHProfile(id: used.id, added: !used.existed, previousCurrent: "o")
        XCTAssertEqual(model.prefs.profiles, [saved, other], "失敗したら、前からある接続先の設定はそのまま")
        XCTAssertEqual(model.prefs.currentProfileId, "o", "選んでいた接続先に戻す")
        XCTAssertEqual(AppPreferences.load(from: prefsURL).profiles, [saved, other], "ファイルにも前のまま残す")
    }

    func testRetryingANewConnectionWithAnotherAddressReplacesOnlyItself() async throws {
        let saved = ConnectionProfile(id: "s", host: "my-mac", user: "me")
        savePrefs([saved], current: "s")
        let model = AppModel(backend: DefaultBackend(demoHost: DemoHost(language: "ja", replyDelay: 0)), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        // 新しいアドレスで足して、つなげず、アドレスを直して押し直す → 自分で足した接続先だけを置き換える
        let first = await model.addSSHProfile(ConnectionProfile(id: "form", host: "typo-mac", user: "me"))
        XCTAssertEqual(first.id, "form")
        XCTAssertFalse(first.existed)
        let retry = await model.addSSHProfile(ConnectionProfile(id: "form", host: "other-mac", user: "me"), owned: "form")
        XCTAssertEqual(retry.id, "form")
        XCTAssertFalse(retry.existed)
        XCTAssertEqual(Set(model.prefs.profiles.map(\.host)), ["my-mac", "other-mac"], "押し直しても増やさない")

        // 自分で足した接続先を、前からある接続先と同じアドレスに直した → 前からある方を使い、自分で足した方は消す
        let onto = await model.addSSHProfile(ConnectionProfile(id: "form", host: "MY-MAC", user: "me"), owned: "form")
        XCTAssertEqual(onto.id, "s")
        XCTAssertTrue(onto.existed, "前からある接続先は、キャンセルしても消さない")
        XCTAssertEqual(model.prefs.profiles.map(\.id), ["s"])
    }

    func testConnectingRemembersThePcAndRemovesOlderConnectionsOfTheSameKind() async throws {
        let stale = ConnectionProfile.tunnel(URL(string: "https://old-url.trycloudflare.com")!, id: "old", pcId: "pc-1")
        var ssh = ConnectionProfile(id: "s", host: "my-mac", user: "me")
        ssh.pcId = "pc-1"
        let otherPc = ConnectionProfile.tunnel(URL(string: "https://work.trycloudflare.com")!, id: "w", pcId: "pc-2")
        let current = ConnectionProfile.tunnel(URL(string: "https://new-url.trycloudflare.com")!, id: "cur")
        savePrefs([stale, ssh, otherPc, current], current: "cur")
        let backend = PcBackend(pcId: "pc-1")
        let model = AppModel(backend: backend, authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        try await waitUntil("つないだ PC の目印を覚え、同じ PC の古い接続先を消す") {
            model.prefs.profiles.first { $0.id == "cur" }?.pcId == "pc-1" && !model.prefs.profiles.contains { $0.id == "old" }
        }
        XCTAssertEqual(Set(model.prefs.profiles.map(\.id)), ["cur", "s", "w"], "SSH（つなぎ方が違う）とほかの PC の接続先は残す")
        XCTAssertEqual(model.profile?.id, "cur")
        XCTAssertTrue(model.connection.isConnected, "目印を覚えても、今の接続はつなぎ直さない")
        XCTAssertEqual(backend.forgotten.value, 1, "消した接続先のトークン・ホストの鍵も片付ける")
        XCTAssertEqual(AppPreferences.load(from: prefsURL).profiles.count, 3, "ファイルにも残す")
    }

    func testSSHConnectionsOfTheSamePcAreRemovedOnlyWhenTheAddressIsTheSame() async throws {
        // 同じ PC の目印を持つ SSH の接続先: 同じ user@host:port の古いもの（"dup"）だけ片付け、ユーザー名・ポートが違うものは残す
        var dup = ConnectionProfile(id: "dup", host: "MY-MAC", user: "me")
        dup.pcId = "pc-1"
        var otherUser = ConnectionProfile(id: "u", host: "my-mac", user: "admin")
        otherUser.pcId = "pc-1"
        var otherPort = ConnectionProfile(id: "p", host: "my-mac", port: 2222, user: "me")
        otherPort.pcId = "pc-1"
        let current = ConnectionProfile(id: "cur", host: "my-mac", user: "me")
        savePrefs([dup, otherUser, otherPort, current], current: "cur")
        let model = AppModel(backend: PcBackend(pcId: "pc-1"), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        try await waitUntil("同じアドレスの古い SSH の接続先だけ消す") {
            model.prefs.profiles.first { $0.id == "cur" }?.pcId == "pc-1" && !model.prefs.profiles.contains { $0.id == "dup" }
        }
        XCTAssertEqual(Set(model.prefs.profiles.map(\.id)), ["cur", "u", "p"], "ユーザー名・ポートが違う SSH の接続先は消さない")
    }

    func testSwitchingConnectionsDoesNotApplyThePreviousPcIdToTheNewOne() async throws {
        // a（PC 1）につなぎ始めてすぐ b（PC 2）へ切り替える。a の pcId を b に覚えさせたり、
        // それをもとに PC 1 の接続先（c）を消したりしない
        let a = ConnectionProfile.tunnel(URL(string: "https://a.trycloudflare.com")!, id: "a")
        let b = ConnectionProfile.tunnel(URL(string: "https://b.trycloudflare.com")!, id: "b")
        let c = ConnectionProfile.tunnel(URL(string: "https://c.trycloudflare.com")!, id: "c", pcId: "pc-1")
        savePrefs([a, b, c], current: "a")
        let model = AppModel(backend: PcBackend(pcId: "pc-1", pcIds: ["b": "pc-2"]), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        model.selectProfile("b")
        try await waitUntil("b には b の PC の目印を覚える") { model.prefs.profiles.first { $0.id == "b" }?.pcId == "pc-2" }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.prefs.profiles.first { $0.id == "b" }?.pcId, "pc-2", "前の接続先の目印で上書きしない")
        XCTAssertTrue(model.prefs.profiles.contains { $0.id == "c" }, "別の PC の接続先は消さない")
        XCTAssertEqual(model.profile?.id, "b")
    }

    func testTunnelProfilesUseTheCloudflareTransport() {
        let backend = AppBackend(demoHost: DemoHost(language: "ja", replyDelay: 0), vault: Vault(store: MemorySecretStore(), useSecureEnclave: false), hostKeys: HostKeyPrompt())
        let p = ConnectionProfile.tunnel(URL(string: "https://abc-def.trycloudflare.com")!)
        XCTAssertTrue(p.isTunnel)
        XCTAssertEqual(p.host, "abc-def.trycloudflare.com")
        let t = backend.makeTransport(for: p)()
        XCTAssertTrue(t is HTTPTransport, "QR でつないだ接続先は Cloudflare 経由（/api/v1）で話す")
        XCTAssertEqual((t as? HTTPTransport)?.baseURL.absoluteString, "https://abc-def.trycloudflare.com")
        XCTAssertTrue(backend.makeTransport(for: ConnectionProfile(host: "my-mac", user: "me"))() is SSHTransport, "SSH の接続先はそのまま")
    }
}

@MainActor
private final class ModelBox: @unchecked Sendable {
    var model: AppModel?
}
