import CryptoKit
import Foundation
import KanbanCore
import NIOSSH
import XCTest
@testable import KanbanSSH

/// このマシンで、テストのためだけの sshd を立てる（root は要らない。自分のユーザーで、決めた鍵だけを通す）。
/// sshd が無い・立てられないマシンでは、SSH のテストを飛ばす（行の層は WireClientNodeTests で確かめる）
final class LocalSSHD: @unchecked Sendable {
    let dir: URL
    let port: Int
    private let child = ChildProcess("/usr/sbin/sshd", [])
    /// ホストの鍵（OpenSSH の形）と、ssh-keygen が出した指紋
    let hostKeyLine: String
    let hostKeyFingerprint: String
    let authorizedKeys: URL

    static func start(authorizing publicKeyLines: [String]) throws -> LocalSSHD {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd"), FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else {
            throw XCTSkip("sshd がありません")
        }
        return try LocalSSHD(publicKeyLines)
    }

    private init(_ lines: [String]) throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kanban-sshd-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hk = dir.appendingPathComponent("host_ed25519")
        try LocalSSHD.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", hk.path])
        hostKeyLine = try String(contentsOf: URL(fileURLWithPath: hk.path + ".pub"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        // "256 SHA256:xxxx comment (ED25519)"
        let fp = try LocalSSHD.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", hk.path + ".pub"])
        hostKeyFingerprint = String(fp.split(separator: " ")[1])
        authorizedKeys = dir.appendingPathComponent("authorized_keys")
        try (lines.joined(separator: "\n") + "\n").write(to: authorizedKeys, atomically: true, encoding: .utf8)
        port = try LocalSSHD.freePort()
        let config = """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(hk.path)
        AuthorizedKeysFile \(authorizedKeys.path)
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        UsePAM no
        StrictModes no
        PerSourcePenalties no
        AllowTcpForwarding yes
        PidFile \(dir.appendingPathComponent("sshd.pid").path)
        """
        let configURL = dir.appendingPathComponent("sshd_config")
        try config.write(to: configURL, atomically: true, encoding: .utf8)
        child.process.arguments = ["-D", "-e", "-f", configURL.path]
        child.process.standardOutput = FileHandle.nullDevice
        child.process.standardError = FileHandle.nullDevice
        try child.run()
        // 待ち受けを始めるまで待つ
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            if LocalSSHD.canConnect(port) { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        stop()
        throw XCTSkip("sshd を立てられません")
    }

    func stop() {
        child.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = ChildProcess(tool, args)
        let out = Pipe()
        p.process.standardOutput = out
        p.process.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard p.wait() == 0 else { throw XCTSkip("\(tool) が失敗しました") }
        return String(decoding: data, as: UTF8.self)
    }

    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &addr) { p in
            try p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                guard bind(fd, sp, len) == 0, getsockname(fd, sp, &len) == 0 else { throw XCTSkip("空いているポートが見つかりません") }
            }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    static func canConnect(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}

/// 人が指紋を確かめる役（テストでは決めた答えを返し、見せられた指紋を記録する）
actor FingerprintPrompt {
    private(set) var shown: [HostKeyInfo] = []
    let answer: Bool
    init(answer: Bool) { self.answer = answer }
    func ask(_ info: HostKeyInfo) -> Bool {
        shown.append(info)
        return answer
    }
}

/// SSHTransport を、このマシンの sshd と Node の RemoteHost につないで確かめる
final class SSHTransportTests: XCTestCase {
    var node: NodeHost!
    var sshd: LocalSSHD!
    var vault: Vault!
    var secrets: MemorySecretStore!
    var key: ClientKey!

    override func setUp() async throws {
        secrets = MemorySecretStore()
        vault = Vault(store: secrets, useSecureEnclave: false)
        key = try vault.loadOrCreateClientKey()
        node = try await SharedNodeHost.instance.get()
        sshd = try LocalSSHD.start(authorizing: [key.openSSHPublicKey()])
    }

    override func tearDown() async throws {
        sshd?.stop()
    }

    private var endpoint: SSHEndpoint {
        SSHEndpoint(host: "127.0.0.1", port: sshd.port, username: NSUserName(), remotePort: node.port)
    }

    private func transport(key: NIOSSHPrivateKey? = nil, endpoint: SSHEndpoint? = nil, prompt: FingerprintPrompt?) -> SSHTransport {
        SSHTransport(
            endpoint: endpoint ?? self.endpoint,
            clientKey: key ?? self.key.privateKey,
            knownHosts: vault.knownHosts,
            confirmHostKey: prompt.map { p in { info in await p.ask(info) } },
            options: .init(connectTimeout: 5, handshakeTimeout: 10, authTimeout: 10)
        )
    }

    /// 初めての接続: 指紋を見せて確かめ、6桁のコードでペアリングする
    func testFirstConnectionShowsFingerprintThenPairs() async throws {
        let prompt = FingerprintPrompt(answer: true)
        let t = transport(prompt: prompt)
        let session = try await t.connect(.pairingCode(node.pairCode))
        XCTAssertNotNil(session.token)

        let shown = await prompt.shown
        XCTAssertEqual(shown.count, 1)
        // 見せた指紋は ssh-keygen -lf と同じ
        XCTAssertEqual(shown.first?.fingerprint, sshd.hostKeyFingerprint)
        XCTAssertEqual(shown.first?.algorithm, "ssh-ed25519")
        // 確かめた鍵は保存される
        let saved = await vault.knownHosts.knownHostKey(for: endpoint.hostId)
        XCTAssertEqual(saved, shown.first?.openSSH)
        XCTAssertTrue(sshd.hostKeyLine.hasPrefix(saved ?? "-"))

        let board = try await t.invoke("board:get", nil)
        XCTAssertEqual(board["cards"]?[0]?["title"]?.stringValue, "ログイン画面を作る")
        await t.close()
    }

    /// 2回目から: 保存した鍵とくらべ（人には聞かない）、トークンで入り、イベントも届く
    func testSecondConnectionUsesTokenAndDoesNotAskAgain() async throws {
        let first = transport(prompt: FingerprintPrompt(answer: true))
        let firstSession = try await first.connect(.pairingCode(node.pairCode))
        let token = try XCTUnwrap(firstSession.token)
        await first.close()

        let prompt = FingerprintPrompt(answer: false)
        let t = transport(prompt: prompt)
        _ = try await t.connect(.token(token))
        let asked = await prompt.shown
        XCTAssertTrue(asked.isEmpty)

        let log = EventLog()
        let collecting = log.collect(t.events)
        _ = try await t.invoke("card:start", ["id": "c1"])
        let ok = await eventually { await log.events.count >= 2 }
        XCTAssertTrue(ok)
        // 日本語の大きいボード（SSH のパケットの切れ目をまたぐ）
        let board = try await t.invoke("board:get", nil)
        XCTAssertEqual(board["cards"]?[1]?["title"]?.stringValue, "決済の不具合を直す🙂")
        await t.close()
        await collecting.value
    }

    /// 前に確かめた鍵と違えば、人に聞かずに止める（「続ける」はない）
    func testChangedHostKeyStopsTheConnection() async throws {
        let other = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        try await vault.knownHosts.trustHostKey(other, for: endpoint.hostId)
        let prompt = FingerprintPrompt(answer: true)
        let t = transport(prompt: prompt)
        let code = node.pairCode
        await assertThrows({ try await t.connect(.pairingCode(code)) }) { e in
            guard case SSHTransportError.hostKeyMismatch(let expected, let actual) = e else { return false }
            return expected == HostKeyInfo(openSSH: other)?.fingerprint && actual == self.sshd.hostKeyFingerprint
        }
        let asked = await prompt.shown
        XCTAssertTrue(asked.isEmpty)
        // 保存した鍵は書き換えない
        let saved = await vault.knownHosts.knownHostKey(for: endpoint.hostId)
        XCTAssertEqual(saved, other)
        // コードは送っていないので、まだ使える
        let t2Store = MemoryKnownHostStore()
        let t2 = SSHTransport(endpoint: endpoint, clientKey: key.privateKey, knownHosts: t2Store, confirmHostKey: { _ in true })
        let s = try await t2.connect(.pairingCode(code))
        XCTAssertNotNil(s.token)
        await t2.close()
    }

    /// 確かめる人がいない（自動の再接続）で、初めてのホストなら、指紋を返して止まる
    func testUnknownHostWithoutPromptReturnsFingerprint() async throws {
        let t = transport(prompt: nil)
        await assertThrows({ try await t.connect(.token("x")) }) { e in
            guard case SSHTransportError.hostKeyUnknown(let info) = e else { return false }
            return info.fingerprint == self.sshd.hostKeyFingerprint
        }
        let saved = await vault.knownHosts.knownHostKey(for: endpoint.hostId)
        XCTAssertNil(saved)
    }

    func testRejectedFingerprintDoesNotConnectOrSave() async throws {
        let t = transport(prompt: FingerprintPrompt(answer: false))
        await assertThrows({ try await t.connect(.pairingCode(node.pairCode)) }) { e in
            e as? SSHTransportError == .hostKeyRejected
        }
        let saved = await vault.knownHosts.knownHostKey(for: endpoint.hostId)
        XCTAssertNil(saved)
    }

    /// PC に登録していない鍵では入れない
    func testUnregisteredKeyIsRejected() async throws {
        let stranger = P256.Signing.PrivateKey()
        let t = transport(key: NIOSSHPrivateKey(p256Key: stranger), prompt: FingerprintPrompt(answer: true))
        await assertThrows({ try await t.connect(.pairingCode(node.pairCode)) }) { e in
            e as? SSHTransportError == .publicKeyRejected
        }
    }

    /// ホストを開始していない（17831 番に誰もいない）
    func testNoHostListeningIsTunnelRejected() async throws {
        var ep = endpoint
        ep.remotePort = try LocalSSHD.freePort()
        let t = transport(endpoint: ep, prompt: FingerprintPrompt(answer: true))
        await assertThrows({ try await t.connect(.token("x")) }) { e in
            e as? SSHTransportError == .tunnelRejected
        }
    }

    func testNoSSHServerIsConnectFailed() async throws {
        var ep = endpoint
        ep.port = try LocalSSHD.freePort()
        let t = transport(endpoint: ep, prompt: FingerprintPrompt(answer: true))
        await assertThrows({ try await t.connect(.token("x")) }) { e in
            if case TransportError.connectFailed = e { return true }
            return false
        }
    }

    /// 途中の切断（SSH を通しても、返事の前に切れたら connectionLost。イベントも終わる）
    func testDisconnectOverSSHIsConnectionLost() async throws {
        let t = transport(prompt: FingerprintPrompt(answer: true))
        _ = try await t.connect(.pairingCode(node.pairCode))
        let log = EventLog()
        let collecting = log.collect(t.events)
        await assertThrows({ try await t.invoke("card:merge", ["id": "c1"]) }) { e in
            e as? TransportError == .connectionLost
        }
        await collecting.value
        let finished = await log.finished
        XCTAssertTrue(finished)
        await t.close()
    }

    /// BoardStore と組み合わせる: ペアリング → つながる → PC でペアを破棄 → BAD_TOKEN でコードの入力に戻る
    func testBoardStoreOverSSH() async throws {
        let ep = endpoint
        // 最初の1回だけ、人が指紋を確かめる
        let prompt = FingerprintPrompt(answer: true)
        let first = transport(prompt: prompt)
        let firstSession = try await first.connect(.pairingCode(node.pairCode))
        let token = try XCTUnwrap(firstSession.token)
        await first.close()

        let tokens = vault.tokenStore(profileId: "test-host")
        try await tokens.saveToken(token)
        let store = BoardStore(
            transport: SSHTransport.factory(endpoint: ep, clientKey: key.privateKey, knownHosts: vault.knownHosts),
            tokens: tokens,
            sleeper: { _ in try await Task.sleep(nanoseconds: 50_000_000) }
        )
        await store.start()
        let connected = await eventually(timeout: 10) { await store.current.connection == .connected }
        XCTAssertTrue(connected)
        let count = await store.current.board?.cards.count
        XCTAssertEqual(count, 2)

        try await node.clearPairs()
        let needsPairing = await eventually(timeout: 10) {
            if case .needsPairing = await store.current.connection { return true }
            return false
        }
        XCTAssertTrue(needsPairing)
        let left = await tokens.loadToken()
        XCTAssertNil(left)
        await store.suspend()
    }

    /// Secure Enclave の鍵で入れる（Secure Enclave のある Mac だけ。無ければ飛ばす）
    func testSecureEnclaveKeyCanLogIn() async throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("Secure Enclave がありません") }
        let seVault = Vault(store: MemorySecretStore(), useSecureEnclave: true)
        let seKey: ClientKey
        do { seKey = try seVault.createClientKey() } catch { throw XCTSkip("Secure Enclave の鍵を作れません（署名のないテストでは作れないことがある）: \(error)") }
        XCTAssertTrue(seKey.isSecureEnclave)
        sshd.stop()
        sshd = try LocalSSHD.start(authorizing: [seKey.openSSHPublicKey()])
        let t = transport(key: seKey.privateKey, prompt: FingerprintPrompt(answer: true))
        let s = try await t.connect(.pairingCode(node.pairCode))
        XCTAssertNotNil(s.token)
        await t.close()
    }
}
