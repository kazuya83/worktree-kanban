import CryptoKit
import KanbanCore
import KanbanSSH
import Security
import XCTest

/// アプリの中（署名つき）で、Vault が本物の Keychain を使えるか。
/// macOS の swift test では Keychain を使えない（-34018）ので、ここで確かめる。
/// シミュレーターには Secure Enclave が無いので、代わりの鍵になる
final class VaultKeychainTests: XCTestCase {
    private var service = ""

    override func setUp() {
        service = "dev.agentkanban.ios.vault.tests.\(UUID().uuidString)"
    }

    override func tearDown() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
        ]
        SecItemDelete(q as CFDictionary)
    }

    func testKeyTokenAndHostKeyAreKeptInTheKeychain() async throws {
        let vault = Vault(store: KeychainSecretStore(service: service))
        let key = try vault.loadOrCreateClientKey()
        XCTAssertEqual(key.isSecureEnclave, SecureEnclave.isAvailable)
        XCTAssertTrue(key.openSSHPublicKey().hasPrefix("ecdsa-sha2-nistp256 "))

        // 読み直しても同じ鍵
        let again = try XCTUnwrap(try Vault(store: KeychainSecretStore(service: service)).clientKey())
        XCTAssertEqual(again.openSSHPublicKey(), key.openSSHPublicKey())

        let tokens = vault.tokenStore(profileId: "mac")
        try await tokens.saveToken("t-123")
        let loaded = await tokens.loadToken()
        XCTAssertEqual(loaded, "t-123")
        try await vault.knownHosts.trustHostKey("ssh-ed25519 AAAA", for: "mac.local:22")
        let known = await vault.knownHosts.knownHostKey(for: "mac.local:22")
        XCTAssertEqual(known, "ssh-ed25519 AAAA")

        // どれも「この端末のみ・ロック解除中のみ」で、同期しない
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var out: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(q as CFDictionary, &out), errSecSuccess)
        let items = try XCTUnwrap(out as? [[String: Any]])
        XCTAssertEqual(items.count, 3)
        for item in items {
            XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            XCTAssertNotEqual(item[kSecAttrSynchronizable as String] as? Bool, true)
        }

        // .pub を書き出せる（共有シートで送るファイル）
        let url = try vault.writePublicKeyFile()
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(text, key.openSSHPublicKey() + "\n")
    }
}
