import CryptoKit
import Foundation
import KanbanCore
import NIOSSH

/// ホストの鍵（SSH サーバーの公開鍵）の情報。初めての接続で指紋を見せ、人に確かめてもらう
public struct HostKeyInfo: Sendable, Hashable, Codable {
    /// OpenSSH の形（"ssh-ed25519 AAAA…"。コメントなし）。Vault にはこれを保存し、次からくらべる
    public var openSSH: String
    /// 鍵の種類（ssh-ed25519・ecdsa-sha2-nistp256 など）
    public var algorithm: String
    /// 指紋（"SHA256:…"。ssh-keygen -lf と同じ書き方）
    public var fingerprint: String

    public init?(openSSH line: String) {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        openSSH = "\(parts[0]) \(parts[1])"
        algorithm = String(parts[0])
        fingerprint = HostKeyInfo.fingerprint(ofBlob: blob)
    }

    public init(_ key: NIOSSHPublicKey) {
        // NIOSSH の OpenSSH の書き方は、いつも「種類 base64」なので読める
        self.init(openSSH: String(openSSHPublicKey: key))!
    }

    /// 公開鍵の中身（SSH の形のバイト列）の SHA256 を、= を外した base64 にする（OpenSSH と同じ）
    public static func fingerprint(ofBlob blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        var b64 = Data(digest).base64EncodedString()
        while b64.hasSuffix("=") { b64.removeLast() }
        return "SHA256:\(b64)"
    }
}

/// 確かめたホストの鍵の置き場所（本番は Vault が Keychain に置く）
public protocol KnownHostStore: Sendable {
    /// hostId（"ホスト名:ポート"）で確かめた鍵（OpenSSH の形）。まだなら nil
    func knownHostKey(for hostId: String) async -> String?
    /// 人が指紋を確かめた鍵を保存する
    func trustHostKey(_ openSSH: String, for hostId: String) async throws
    func forgetHostKey(for hostId: String) async
}

/// メモリだけに置く（テスト用）
public actor MemoryKnownHostStore: KnownHostStore {
    private var keys: [String: String]
    public init(_ keys: [String: String] = [:]) { self.keys = keys }
    public func knownHostKey(for hostId: String) async -> String? { keys[hostId] }
    public func trustHostKey(_ openSSH: String, for hostId: String) async throws { keys[hostId] = openSSH }
    public func forgetHostKey(for hostId: String) async { keys[hostId] = nil }
}

/// SSH でつなぐときの失敗（TransportError のほかに）
public enum SSHTransportError: Error, Sendable, Hashable, LocalizedError {
    /// 初めてのホスト。指紋を見せて確かめてもらう（確かめる人がいないとき）
    case hostKeyUnknown(HostKeyInfo)
    /// 前に確かめた鍵と違う。接続を止める（「続ける」は出さない）
    case hostKeyMismatch(expected: String, actual: String)
    /// 人が指紋を見て、つながないことにした
    case hostKeyRejected
    /// 公開鍵が PC に登録されていない（authorized_keys にない）
    case publicKeyRejected
    /// 17831 番につなげない（PC で「ホストを開始」していない・SSH の設定で転送が許されていない）
    case tunnelRejected
    /// SSH のあいさつ（鍵の交換と認証）が時間内に終わらない
    case handshakeTimeout
    /// この iPhone の SSH の鍵をまだ作っていない
    case noClientKey

    public var errorDescription: String? {
        switch self {
        case .hostKeyUnknown(let info):
            return CoreText.pick(ja: "初めてつなぐホストです。鍵の指紋を確かめてください: \(info.fingerprint)",
                                 en: "This is a new host. Check its key fingerprint: \(info.fingerprint)")
        case .hostKeyMismatch(let expected, let actual):
            return CoreText.pick(ja: "ホストの鍵が前回と違うため、接続を止めました（前回 \(expected)、今回 \(actual)）。PC の SSH の鍵を作り直したのでなければ、偽のホストにつながっているおそれがあります",
                                 en: "The host key has changed, so the connection was stopped (was \(expected), now \(actual)). Unless the PC's SSH keys were regenerated, this may be a fake host")
        case .hostKeyRejected:
            return CoreText.pick(ja: "ホストの鍵を確かめられなかったので、つなぎませんでした", en: "The host key was not accepted, so the app did not connect")
        case .publicKeyRejected:
            return CoreText.pick(ja: "PC にこの iPhone の公開鍵が登録されていません。PC の「RC設定」→「操作側の公開鍵を登録する」で .pub を登録してください",
                                 en: "This iPhone's public key is not registered on the PC. Register the .pub file in the PC's Remote settings")
        case .tunnelRejected:
            return CoreText.pick(ja: "ホストの遠隔操作につなげませんでした。PC で「ホストを開始」しているか確かめてください",
                                 en: "Could not reach the host's remote control. Make sure \"Start host\" is on in the PC app")
        case .handshakeTimeout:
            return CoreText.pick(ja: "SSH の接続が時間内に終わりませんでした", en: "The SSH connection timed out")
        case .noClientKey:
            return CoreText.pick(ja: "この iPhone の SSH の鍵がまだありません。設定で鍵を作り、公開鍵を PC に登録してください",
                                 en: "This iPhone has no SSH key yet. Create one in Settings and register the public key on the PC")
        }
    }
}

// 待って試し直しても直らない失敗は、BoardStore が自動の再接続を止めて、画面に理由を出す。
// 「ホストを開始」していない（tunnelRejected）・時間切れは、そのうち直りうるので試し続ける
extension SSHTransportError: UserActionRequiredError {
    public var requiresUserAction: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyMismatch, .hostKeyRejected, .publicKeyRejected, .noClientKey: return true
        case .tunnelRejected, .handshakeTimeout: return false
        }
    }
}

/// ホストの鍵を確かめる（初回は人に指紋を見せ、次からは保存した鍵とくらべる）
struct HostKeyChecker: Sendable {
    let hostId: String
    let store: any KnownHostStore
    let confirm: SSHTransport.HostKeyConfirmation?

    /// waitingForPerson: 人の確認を待ち始めたら呼ぶ（その間は SSH の時間切れを止める）
    func check(_ info: HostKeyInfo, waitingForPerson: @Sendable () -> Void) async throws {
        if let known = await store.knownHostKey(for: hostId) {
            if known == info.openSSH { return }
            let expected = HostKeyInfo(openSSH: known)?.fingerprint ?? "?"
            throw SSHTransportError.hostKeyMismatch(expected: expected, actual: info.fingerprint)
        }
        guard let confirm else { throw SSHTransportError.hostKeyUnknown(info) }
        waitingForPerson()
        guard await confirm(info) else { throw SSHTransportError.hostKeyRejected }
        try await store.trustHostKey(info.openSSH, for: hostId)
    }
}
