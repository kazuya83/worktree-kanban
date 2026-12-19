import CryptoKit
import Foundation
import KanbanCore
import NIOSSH
import Security
import XCTest
@testable import KanbanSSH

final class VaultTests: XCTestCase {
    func testClientKeyIsP256AndPublicKeyIsOpenSSHFormat() throws {
        let vault = Vault(store: MemorySecretStore(), useSecureEnclave: false)
        let key = try vault.loadOrCreateClientKey()
        XCTAssertFalse(key.isSecureEnclave)
        let line = key.openSSHPublicKey()
        let parts = line.split(separator: " ")
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], "ecdsa-sha2-nistp256")
        XCTAssertEqual(parts[2], "worktree-kanban-iphone")
        // NIOSSH で読み直せる
        XCTAssertNoThrow(try NIOSSHPublicKey(openSSHPublicKey: String(line)))
    }

    func testKeyIsSavedAndLoadedAgain() throws {
        let store = MemorySecretStore()
        let a = try Vault(store: store, useSecureEnclave: false).loadOrCreateClientKey()
        let b = try XCTUnwrap(try Vault(store: store, useSecureEnclave: false).clientKey())
        XCTAssertEqual(a.openSSHPublicKey(), b.openSSHPublicKey())
        // 作り直すと別の鍵になる
        let c = try Vault(store: store, useSecureEnclave: false).createClientKey()
        XCTAssertNotEqual(a.openSSHPublicKey(), c.openSSHPublicKey())
    }

    func testBrokenSavedKeyIsReported() throws {
        let store = MemorySecretStore()
        try store.write(Data("garbage".utf8), for: "ssh-client-key")
        XCTAssertThrowsError(try Vault(store: store, useSecureEnclave: false).clientKey()) { e in
            XCTAssertEqual(e as? VaultError, .unreadableKey)
        }
    }

    /// .pub は ssh-keygen が読めて、指紋がアプリの出すものと同じ
    func testPublicKeyFileIsReadableBySSHKeygen() throws {
        let vault = Vault(store: MemorySecretStore(), useSecureEnclave: false)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vault-pub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try vault.writePublicKeyFile(directory: dir)
        XCTAssertEqual(url.lastPathComponent, "worktree-kanban-iphone.pub")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("ecdsa-sha2-nistp256 "))
        XCTAssertTrue(text.hasSuffix("\n"))
        XCTAssertFalse(text.contains("PRIVATE"))
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") else { throw XCTSkip("ssh-keygen がありません") }
        let out = try LocalSSHD.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", url.path])
        // "256 SHA256:… worktree-kanban-iphone (ECDSA)"
        XCTAssertTrue(out.hasPrefix("256 "))
        XCTAssertTrue(out.contains("(ECDSA)"))
        XCTAssertEqual(String(out.split(separator: " ")[1]), try vault.loadOrCreateClientKey().fingerprint)
    }

    func testTokensArePerProfile() async throws {
        let store = MemorySecretStore()
        let vault = Vault(store: store, useSecureEnclave: false)
        let a = vault.tokenStore(profileId: "mac")
        let b = vault.tokenStore(profileId: "win")
        try await a.saveToken("token-a")
        let fromB = await b.loadToken()
        XCTAssertNil(fromB)
        let fromA = await a.loadToken()
        XCTAssertEqual(fromA, "token-a")
        await a.deleteToken()
        let gone = await a.loadToken()
        XCTAssertNil(gone)
    }

    func testForgetRemovesTokenAndHostKeyButKeepsClientKey() async throws {
        let store = MemorySecretStore()
        let vault = Vault(store: store, useSecureEnclave: false)
        _ = try vault.loadOrCreateClientKey()
        try await vault.tokenStore(profileId: "mac").saveToken("t")
        try await vault.knownHosts.trustHostKey("ssh-ed25519 AAAA", for: "mac.local:22")
        vault.forget(profileId: "mac", hostId: "mac.local:22")
        XCTAssertEqual(store.accounts, ["ssh-client-key"])
    }

    func testForgetKeepsHostKeyStillUsedByAnotherProfile() async throws {
        let store = MemorySecretStore()
        let vault = Vault(store: store, useSecureEnclave: false)
        try await vault.tokenStore(profileId: "mac-work").saveToken("t1")
        try await vault.tokenStore(profileId: "mac-home").saveToken("t2")
        try await vault.knownHosts.trustHostKey("ssh-ed25519 AAAA", for: "mac.local:22")
        // 同じホスト・ポートを、別の接続先（mac-home）がまだ使っている
        vault.forget(profileId: "mac-work", hostId: "mac.local:22", stillUsedHostIds: ["mac.local:22"])
        let key = await vault.knownHosts.knownHostKey(for: "mac.local:22")
        XCTAssertEqual(key, "ssh-ed25519 AAAA", "ほかの接続先が使っているホストの鍵は残す")
        let gone = await vault.tokenStore(profileId: "mac-work").loadToken()
        XCTAssertNil(gone)
        let kept = await vault.tokenStore(profileId: "mac-home").loadToken()
        XCTAssertEqual(kept, "t2")
        // 最後の接続先を消すときは、ホストの鍵も消す
        vault.forget(profileId: "mac-home", hostId: "mac.local:22")
        let after = await vault.knownHosts.knownHostKey(for: "mac.local:22")
        XCTAssertNil(after)
    }

    func testHostKeyFingerprintMatchesOpenSSH() throws {
        // ssh-keygen -lf で確かめた値
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        let info = try XCTUnwrap(HostKeyInfo(openSSH: line + " someone@host"))
        XCTAssertEqual(info.openSSH, line)
        XCTAssertEqual(info.algorithm, "ssh-ed25519")
        XCTAssertTrue(info.fingerprint.hasPrefix("SHA256:"))
        XCTAssertFalse(info.fingerprint.hasSuffix("="))
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") {
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("hk-\(UUID().uuidString).pub")
            defer { try? FileManager.default.removeItem(at: f) }
            try (line + "\n").write(to: f, atomically: true, encoding: .utf8)
            let out = try LocalSSHD.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", f.path])
            XCTAssertEqual(String(out.split(separator: " ")[1]), info.fingerprint)
        }
        XCTAssertNil(HostKeyInfo(openSSH: "not a key"))
    }

    /// 本物の Keychain（この端末のみ・ロック解除中のみ）。署名のないテストのプロセスでは使えないことがあるので、そのときは飛ばす
    func testKeychainStoreUsesThisDeviceOnlyWhenUnlocked() throws {
        let store = KeychainSecretStore(service: "dev.agentkanban.ios.vault.tests.\(UUID().uuidString)")
        do {
            try store.write(Data("secret".utf8), for: "token:test")
        } catch let e as KeychainError where e.status == errSecMissingEntitlement || e.status == errSecNotAvailable || e.status == errSecInteractionNotAllowed {
            throw XCTSkip("このテストのプロセスでは Keychain を使えません（\(e.status)）")
        }
        defer { try? store.delete("token:test") }
        XCTAssertEqual(try store.read("token:test"), Data("secret".utf8))
        // 守り方を確かめる
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: store.service,
            kSecAttrAccount as String: "token:test",
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
        ]
        var out: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(q as CFDictionary, &out), errSecSuccess)
        let attrs = try XCTUnwrap(out as? [String: Any])
        XCTAssertEqual(attrs[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        try store.write(Data("next".utf8), for: "token:test")
        XCTAssertEqual(try store.read("token:test"), Data("next".utf8))
        try store.delete("token:test")
        XCTAssertNil(try store.read("token:test"))
    }

    func testErrorDescriptionsDoNotContainSecrets() {
        let errors: [Error] = [
            SSHTransportError.publicKeyRejected, SSHTransportError.tunnelRejected, SSHTransportError.hostKeyRejected,
            SSHTransportError.handshakeTimeout, SSHTransportError.noClientKey, VaultError.unreadableKey, KeychainError(status: -25300),
        ]
        for e in errors {
            let d = e.localizedDescription
            XCTAssertFalse(d.isEmpty)
            XCTAssertFalse(d.contains("token"), d)
        }
    }

    func testFactoryWithoutAKeyStopsAndAsksForTheKey() async throws {
        let vault = Vault(store: MemorySecretStore(), useSecureEnclave: false)
        let make = SSHTransport.factory(endpoint: SSHEndpoint(host: "127.0.0.1", port: 1, username: "me"), vault: vault)
        do {
            _ = try await make().connect(.token("t"))
            XCTFail("鍵が無いのにつながった")
        } catch let e as SSHTransportError {
            XCTAssertEqual(e, .noClientKey)
            XCTAssertTrue(e.requiresUserAction, "鍵が無いのは待っても直らない")
        }
        // 鍵を作れば、同じ作り方で SSHTransport ができる（つなぐたびに Vault から読む）
        try vault.createClientKey()
        XCTAssertTrue(make() is SSHTransport)
    }

    func testOnlyErrorsThatNeedAPersonStopReconnecting() {
        XCTAssertTrue(SSHTransportError.publicKeyRejected.requiresUserAction)
        XCTAssertTrue(SSHTransportError.hostKeyMismatch(expected: "a", actual: "b").requiresUserAction)
        XCTAssertTrue(SSHTransportError.hostKeyRejected.requiresUserAction)
        XCTAssertTrue(VaultError.unreadableKey.requiresUserAction)
        XCTAssertFalse(SSHTransportError.tunnelRejected.requiresUserAction, "「ホストを開始」すれば直るので試し続ける")
        XCTAssertFalse(SSHTransportError.handshakeTimeout.requiresUserAction)
    }
}
