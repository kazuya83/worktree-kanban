import CryptoKit
import Foundation
import KanbanCore
import NIOSSH
import Security

// 鍵・トークン・ホストの鍵の置き場所。
// - SSH の秘密鍵: Secure Enclave の P-256 で作り、外に出さない（Keychain に置くのは、この端末の Secure Enclave でしか使えない包んだ形だけ）。
//   Secure Enclave の無いシミュレーターでは、代わりにふつうの P-256 の鍵を Keychain に置く。
// - ペアリングのトークン・ホストの鍵: Keychain（この端末のみ・ロック解除中のみ。iCloud には同期しない）
// - トークン・コードは、どこにもログに書かない

/// 秘密を置く場所（本番は Keychain。テストはメモリ）
public protocol SecretStore: Sendable {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, for account: String) throws
    func delete(_ account: String) throws
}

/// Keychain の失敗（OSStatus だけを持ち、中身は持たない）
public struct KeychainError: Error, Sendable, Hashable, LocalizedError {
    public var status: OSStatus
    public var errorDescription: String? {
        CoreText.pick(ja: "キーチェーンに保存できませんでした（\(status)）", en: "Could not use the keychain (\(status))")
    }
}

/// Keychain（kSecClassGenericPassword）。この端末のみ・ロック解除中のみ・同期しない
public struct KeychainSecretStore: SecretStore {
    public var service: String

    public init(service: String = "dev.agentkanban.ios.vault") {
        self.service = service
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
        ]
    }

    public func read(_ account: String) throws -> Data? {
        var q = baseQuery(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return out as? Data
    }

    public func write(_ data: Data, for account: String) throws {
        // 守り方（この端末のみ・ロック解除中のみ）を確実にそろえるため、上書きせずに消してから足す
        let del = SecItemDelete(baseQuery(account) as CFDictionary)
        guard del == errSecSuccess || del == errSecItemNotFound else { throw KeychainError(status: del) }
        var q = baseQuery(account)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete(_ account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// メモリだけに置く（テスト・デモ用）
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}
    public func read(_ account: String) throws -> Data? { lock.withLock { items[account] } }
    public func write(_ data: Data, for account: String) throws { lock.withLock { items[account] = data } }
    public func delete(_ account: String) throws { lock.withLock { items[account] = nil } }
    /// テストで、置いた名前を見る
    public var accounts: [String] { lock.withLock { Array(items.keys).sorted() } }
}

/// この iPhone の SSH の鍵（参照型にしておく。アプリのテストのように NIOSSH を直接つながないモジュールからも扱えるように）
public final class ClientKey: Sendable {
    /// SSH で使う秘密鍵（Secure Enclave の鍵なら、中身は取り出せない）
    public let privateKey: NIOSSHPrivateKey
    /// Secure Enclave の中の鍵か（シミュレーターでは false）
    public let isSecureEnclave: Bool

    init(privateKey: NIOSSHPrivateKey, isSecureEnclave: Bool) {
        self.privateKey = privateKey
        self.isSecureEnclave = isSecureEnclave
    }

    /// OpenSSH の公開鍵の1行（"ecdsa-sha2-nistp256 AAAA… comment"）。PC の authorized_keys に入る
    public func openSSHPublicKey(comment: String = Vault.defaultKeyComment) -> String {
        let line = String(openSSHPublicKey: privateKey.publicKey)
        let c = comment.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return c.isEmpty ? line : "\(line) \(c)"
    }

    /// 公開鍵の指紋（"SHA256:…"。PC の画面・ssh-keygen -lf と照らし合わせる）
    public var fingerprint: String {
        HostKeyInfo(openSSH: String(openSSHPublicKey: privateKey.publicKey))?.fingerprint ?? ""
    }
}

public enum VaultError: Error, Sendable, Hashable, LocalizedError {
    /// 保存した鍵が読めない（別の端末からの復元など。鍵を作り直す）
    case unreadableKey

    public var errorDescription: String? {
        CoreText.pick(ja: "保存した SSH の鍵を読めません。鍵を作り直して、PC に登録し直してください",
                      en: "The saved SSH key cannot be read. Create a new key and register it on the PC again")
    }
}

// 保存した鍵が読めないのは、鍵を作り直すまで直らない
extension VaultError: UserActionRequiredError {
    public var requiresUserAction: Bool { true }
}

/// 鍵・トークン・ホストの鍵の置き場所
public final class Vault: Sendable {
    public static let defaultKeyComment = "worktree-kanban-iphone"

    private static let clientKeyAccount = "ssh-client-key"
    private static let secureEnclaveTag = Data("se1:".utf8)
    private static let softwareTag = Data("sw1:".utf8)

    private let store: any SecretStore
    private let useSecureEnclave: Bool

    /// useSecureEnclave: Secure Enclave で鍵を作るか（既定は、使える端末なら使う。シミュレーターでは使えない）
    public init(store: any SecretStore = KeychainSecretStore(), useSecureEnclave: Bool = SecureEnclave.isAvailable) {
        self.store = store
        self.useSecureEnclave = useSecureEnclave
    }

    // MARK: - SSH の鍵

    /// 保存した鍵（まだ作っていなければ nil）
    public func clientKey() throws -> ClientKey? {
        guard let data = try store.read(Self.clientKeyAccount) else { return nil }
        if data.starts(with: Self.secureEnclaveTag) {
            let blob = data.dropFirst(Self.secureEnclaveTag.count)
            guard SecureEnclave.isAvailable, let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: Data(blob)) else {
                throw VaultError.unreadableKey
            }
            return ClientKey(privateKey: NIOSSHPrivateKey(secureEnclaveP256Key: key), isSecureEnclave: true)
        }
        if data.starts(with: Self.softwareTag) {
            let raw = data.dropFirst(Self.softwareTag.count)
            guard let key = try? P256.Signing.PrivateKey(rawRepresentation: Data(raw)) else { throw VaultError.unreadableKey }
            return ClientKey(privateKey: NIOSSHPrivateKey(p256Key: key), isSecureEnclave: false)
        }
        throw VaultError.unreadableKey
    }

    /// 鍵を新しく作って保存する（前の鍵は消える。PC への登録もやり直しになる）
    @discardableResult
    public func createClientKey() throws -> ClientKey {
        if useSecureEnclave {
            var cfError: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, &cfError) else {
                throw cfError?.takeRetainedValue() ?? KeychainError(status: errSecParam)
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(compactRepresentable: false, accessControl: access)
            // dataRepresentation は、この端末の Secure Enclave でしか開けない包んだ形（秘密鍵そのものではない）
            try store.write(Self.secureEnclaveTag + key.dataRepresentation, for: Self.clientKeyAccount)
            return ClientKey(privateKey: NIOSSHPrivateKey(secureEnclaveP256Key: key), isSecureEnclave: true)
        }
        let key = P256.Signing.PrivateKey(compactRepresentable: false)
        try store.write(Self.softwareTag + key.rawRepresentation, for: Self.clientKeyAccount)
        return ClientKey(privateKey: NIOSSHPrivateKey(p256Key: key), isSecureEnclave: false)
    }

    /// 保存した鍵を返す。まだなければ作る
    public func loadOrCreateClientKey() throws -> ClientKey {
        if let k = try clientKey() { return k }
        return try createClientKey()
    }

    public func deleteClientKey() throws {
        try store.delete(Self.clientKeyAccount)
    }

    /// 公開鍵を .pub のファイルに書き出す（共有シートで PC に送る。AirDrop など）。中身は公開してよい公開鍵だけ
    public func writePublicKeyFile(comment: String = Vault.defaultKeyComment, directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let key = try loadOrCreateClientKey()
        let safe = comment.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? String($0) : "_" }.joined()
        let url = directory.appendingPathComponent("\(safe.isEmpty ? Vault.defaultKeyComment : safe).pub")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((key.openSSHPublicKey(comment: comment) + "\n").utf8).write(to: url, options: .atomic)
        return url
    }

    // MARK: - トークン（接続先ごと）

    /// 接続先ごとのトークンの置き場所（BoardStore に渡す）
    public func tokenStore(profileId: String) -> any TokenStore {
        VaultTokenStore(store: store, account: "token:\(profileId)")
    }

    // MARK: - ホストの鍵

    /// 確かめたホストの鍵の置き場所（SSHTransport に渡す）
    public var knownHosts: any KnownHostStore {
        VaultKnownHostStore(store: store)
    }

    /// 接続先を消すときに、トークンとホストの鍵を消す（SSH の鍵は全部の接続先で共通なので残す）。
    /// ホストの鍵は「ホスト名:ポート」ごとに1つなので、残るほかの接続先が同じホスト・ポートを使っていれば
    /// （stillUsedHostIds に入っていれば）消さない。消すと、その接続先が自動でつなぎ直せなくなるため
    public func forget(profileId: String, hostId: String?, stillUsedHostIds: Set<String> = []) {
        try? store.delete("token:\(profileId)")
        if let hostId, !stillUsedHostIds.contains(hostId) { try? store.delete("hostkey:\(hostId)") }
    }
}

/// トークンを Keychain に置く TokenStore
struct VaultTokenStore: TokenStore {
    let store: any SecretStore
    let account: String

    func loadToken() async -> String? {
        guard let data = try? store.read(account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func saveToken(_ token: String) async throws {
        try store.write(Data(token.utf8), for: account)
    }

    func deleteToken() async {
        try? store.delete(account)
    }
}

/// ホストの鍵を Keychain に置く KnownHostStore
struct VaultKnownHostStore: KnownHostStore {
    let store: any SecretStore

    func knownHostKey(for hostId: String) async -> String? {
        guard let data = try? store.read("hostkey:\(hostId)") else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func trustHostKey(_ openSSH: String, for hostId: String) async throws {
        try store.write(Data(openSSH.utf8), for: "hostkey:\(hostId)")
    }

    func forgetHostKey(for hostId: String) async {
        try? store.delete("hostkey:\(hostId)")
    }
}
