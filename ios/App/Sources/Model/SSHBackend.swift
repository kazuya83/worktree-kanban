import Foundation
import Observation
import KanbanCore
import KanbanSSH

/// 本番の通信の作り方。デモは DemoTransport、接続先は SSHTransport（KanbanSSH）でつなぐ。
/// 鍵・トークン・ホストの鍵は Vault（Secure Enclave と Keychain）に置く。
struct AppBackend: ConnectionBackend {
    let demoHost: DemoHost
    let vault: Vault
    let hostKeys: HostKeyPrompt
    private let demoTokens = MemoryTokenStore(token: DemoHost.token)

    init(demoHost: DemoHost, vault: Vault = Vault(), hostKeys: HostKeyPrompt) {
        self.demoHost = demoHost
        self.vault = vault
        self.hostKeys = hostKeys
    }

    static func endpoint(for profile: ConnectionProfile) -> SSHEndpoint {
        SSHEndpoint(host: profile.host, port: profile.port, username: profile.user)
    }

    func makeTransport(for profile: ConnectionProfile) -> BoardStore.TransportFactory {
        if profile.isDemo { return DemoTransport.factory(host: demoHost) }
        // QR コード（PC の「スマホから使う」）でつないだ接続先は、Cloudflare 経由の /api/v1 で話す（ADR 0011）
        if profile.isTunnel, let s = profile.tunnelURL, let url = URL(string: s) {
            return HTTPTransport.factory(baseURL: url)
        }
        let prompt = hostKeys
        let label = profile.displayName
        // 初めてのホストの指紋は、人がペアリングしている間だけ聞く（自動の再接続では聞かずに止める。ADR 0009）
        return SSHTransport.factory(endpoint: Self.endpoint(for: profile), vault: vault) { info in
            await prompt.ask(info, hostLabel: label)
        }
    }

    func tokenStore(for profile: ConnectionProfile) -> any TokenStore {
        profile.isDemo ? demoTokens : vault.tokenStore(profileId: profile.id)
    }

    func publicKey() async -> String? {
        (try? vault.clientKey())?.openSSHPublicKey()
    }

    func createKey() async throws -> String {
        try vault.createClientKey().openSSHPublicKey()
    }

    func forget(_ profile: ConnectionProfile, remaining: [ConnectionProfile]) async {
        guard !profile.isDemo else { return }
        // Cloudflare 経由の接続先にはホストの鍵が無い（トークンだけ消す）
        let stillUsed = Set(remaining.filter { !$0.isDemo && !$0.isTunnel && $0.id != profile.id }.map { Self.endpoint(for: $0).hostId })
        vault.forget(profileId: profile.id, hostId: profile.isTunnel ? nil : Self.endpoint(for: profile).hostId, stillUsedHostIds: stillUsed)
    }
}

/// 初めてのホストの鍵の指紋を人に見せて、つないでよいかを聞く。
/// SSHTransport（裏の処理）から呼ばれ、画面（HostKeyConfirmation）が答える。
@MainActor
@Observable
final class HostKeyPrompt {
    struct Question: Identifiable {
        let id = UUID()
        let hostLabel: String
        let algorithm: String
        let fingerprint: String
    }

    /// 今、画面に出している問い
    private(set) var question: Question?
    /// 人がペアリングしている間だけ true（そのときだけ聞く）
    private(set) var interactive = false
    private var waiting: CheckedContinuation<Bool, Never>?

    func beginInteractive() { interactive = true }

    func endInteractive() {
        interactive = false
        answer(false)
    }

    nonisolated func ask(_ info: HostKeyInfo, hostLabel: String) async -> Bool {
        await ask(hostLabel: hostLabel, algorithm: info.algorithm, fingerprint: info.fingerprint)
    }

    func ask(hostLabel: String, algorithm: String, fingerprint: String) async -> Bool {
        // 人がいない（自動の再接続）ときは聞かない。前の問いが残っていれば断る
        guard interactive else { return false }
        answer(false)
        return await withCheckedContinuation { c in
            waiting = c
            question = Question(hostLabel: hostLabel, algorithm: algorithm, fingerprint: fingerprint)
        }
    }

    /// 人の答え（true ならホストの鍵を保存してつなぐ）
    func answer(_ ok: Bool) {
        question = nil
        let c = waiting
        waiting = nil
        c?.resume(returning: ok)
    }
}
