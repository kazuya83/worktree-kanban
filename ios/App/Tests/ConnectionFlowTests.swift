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
    let pcId: String
    var events: AsyncStream<BoardEvent> { inner.events }
    init(host: DemoHost, pcId: String) {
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
    let pcId: String
    let forgotten = Counter()
    func makeTransport(for profile: ConnectionProfile) -> BoardStore.TransportFactory {
        let h = host
        let id = pcId
        return { PcTransport(host: h, pcId: id) }
    }
    func tokenStore(for profile: ConnectionProfile) -> any TokenStore { MemoryTokenStore(token: DemoHost.token) }
    func publicKey() async -> String? { "ecdsa-sha2-nistp256 AAAA test" }
    func createKey() async throws -> String { "ecdsa-sha2-nistp256 AAAA test" }
    func forget(_ profile: ConnectionProfile, remaining: [ConnectionProfile]) async { forgotten.add() }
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
        let replaced = try XCTUnwrap(model.prefs.profiles.first { $0.id == "a" })
        XCTAssertEqual(replaced.tunnelURL, "https://new-url.trycloudflare.com", "URL を新しいものに替える")
        XCTAssertEqual(replaced.name, "家の Mac", "付けた名前は残す")
        XCTAssertEqual(replaced.pcId, "pc-1")
        XCTAssertEqual(model.profile?.id, "a", "置き換えた接続先につなぐ")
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

    func testAddingAnSSHConnectionWithTheSameAddressReplacesIt() {
        var first = ConnectionProfile(id: "s", name: "仕事の Mac", host: "My-Mac", user: "me")
        first.pcId = "pc-1"
        savePrefs([first], current: "s")
        let model = AppModel(backend: DefaultBackend(demoHost: DemoHost(language: "ja", replyDelay: 0)), authenticator: AlwaysAuthenticator(), prefsURL: prefsURL)
        let used = model.addSSHProfile(ConnectionProfile(host: "my-mac", user: "me"))
        XCTAssertEqual(used.id, "s")
        XCTAssertTrue(used.existed, "前からあった接続先は、つながらないまま閉じても消さない")
        XCTAssertEqual(model.prefs.profiles.count, 1, "同じ user@host:port なら増やさない")
        XCTAssertEqual(model.prefs.profiles[0].name, "仕事の Mac", "名前を空にしたときは前の名前を残す")
        XCTAssertEqual(model.prefs.profiles[0].pcId, "pc-1")
        let other = model.addSSHProfile(ConnectionProfile(host: "my-mac", port: 2222, user: "me"))
        XCTAssertFalse(other.existed, "ポートが違えば別の接続先")
        XCTAssertEqual(model.prefs.profiles.count, 2)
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
