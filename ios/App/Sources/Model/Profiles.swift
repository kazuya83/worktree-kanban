import Foundation
import KanbanCore

/// 接続先（ホストの PC）。一覧はアプリ内のファイルに保存する（トークン・鍵は Vault が Keychain に置くので、ここには持たない）
struct ConnectionProfile: Codable, Hashable, Identifiable, Sendable {
    var id: String
    /// 画面に出す名前（空なら host）
    var name: String
    /// Tailscale の IP か名前
    var host: String
    var port: Int
    var user: String
    /// デモ（PC なしで触れる作り物のボード）
    var isDemo: Bool
    /// Cloudflare 経由（PC の「スマホから使う」の QR コード）でつなぐときの URL（https://xxx.trycloudflare.com）。
    /// nil なら SSH。前の版で保存した一覧には無い項目なので、無ければ SSH として読む
    var tunnelURL: String?
    /// つないだ PC の目印（PC が送ってくる pcId）。同じ PC の接続先を増やさずにまとめるのに使う。
    /// 前の版で保存した一覧や、前の版の PC では nil（次につないだときに覚える）
    var pcId: String?

    init(id: String = UUID().uuidString, name: String = "", host: String, port: Int = 22, user: String, isDemo: Bool = false, tunnelURL: String? = nil, pcId: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.isDemo = isDemo
        self.tunnelURL = tunnelURL
        self.pcId = pcId
    }

    /// QR コード（Cloudflare 経由）でつなぐ接続先
    var isTunnel: Bool { !isDemo && tunnelURL != nil }

    /// QR コードのリンクから作る（host にはトンネルのホスト名を入れて、一覧に出す）
    static func tunnel(_ baseURL: URL, id: String = UUID().uuidString, pcId: String? = nil) -> ConnectionProfile {
        ConnectionProfile(id: id, name: "", host: baseURL.host ?? baseURL.absoluteString, port: baseURL.port ?? 443, user: "", tunnelURL: baseURL.absoluteString, pcId: pcId)
    }

    /// SSH の接続先で、user@host:port が同じか（host の大文字・小文字は区別しない）
    func sameSSHAddress(as other: ConnectionProfile) -> Bool {
        !isDemo && !isTunnel && !other.isDemo && !other.isTunnel
            && host.caseInsensitiveCompare(other.host) == .orderedSame && user == other.user && port == other.port
    }

    /// other が current と同じ PC（pcId）の、片付けてよい古い接続先か。つなぎ方（QR か SSH か）が同じものだけ。
    /// SSH は user@host:port も同じものだけ（同じ PC でも、ユーザー名・ポートが違えば別の接続先として残す）
    static func isSamePcDuplicate(_ other: ConnectionProfile, of current: ConnectionProfile, pcId: String) -> Bool {
        guard other.id != current.id, other.pcId == pcId, other.sameKind(as: current) else { return false }
        return current.isTunnel || other.sameSSHAddress(as: current)
    }

    /// 同じつなぎ方（QR＝Cloudflare 経由 か SSH か）か。同じ PC でも、つなぎ方が違えば別の接続先として残す
    func sameKind(as other: ConnectionProfile) -> Bool {
        !isDemo && !other.isDemo && isTunnel == other.isTunnel
    }

    static let demo = ConnectionProfile(id: "demo", name: "", host: "demo", port: 0, user: "demo", isDemo: true)

    var displayName: String {
        if isDemo { return String(localized: "デモ") }
        return name.isEmpty ? host : name
    }

    var address: String {
        if isDemo { return String(localized: "PC なしで試す") }
        if isTunnel { return String(localized: "QR コード（Cloudflare 経由）") + " · " + host }
        return "\(user)@\(host)" + (port == 22 ? "" : ":\(port)")
    }
}

/// 接続先の一覧と、今つないでいる接続先・設定を、アプリ内のファイルに保存する
struct AppPreferences: Codable, Hashable, Sendable {
    var profiles: [ConnectionProfile] = []
    var currentProfileId: String?
    /// 起動時・前面に戻ったときの Face ID（初期値はオン）
    var lockOnLaunch: Bool = true
    /// デモモード（設定でオンにすると、接続先の代わりにデモにつなぐ）
    var demoMode: Bool = false

    static func load(from url: URL) -> AppPreferences {
        guard let data = try? Data(contentsOf: url), let p = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            return AppPreferences()
        }
        return p
    }

    func save(to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static var defaultURL: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("preferences.json")
    }
}

/// 接続先ごとの通信の作り方・トークンの置き場所・鍵。
/// 画面は BoardTransport だけを通して操作し、通信の方式（SSH・デモ）はここで切り替える。
/// 本番は AppBackend（SSHBackend.swift。SSHTransport・Vault）、画面のテストは DefaultBackend（デモだけ）。
protocol ConnectionBackend: Sendable {
    func makeTransport(for profile: ConnectionProfile) -> BoardStore.TransportFactory
    func tokenStore(for profile: ConnectionProfile) -> any TokenStore
    /// この端末の公開鍵（OpenSSH の1行）。まだ作っていなければ nil
    func publicKey() async -> String?
    /// 鍵を作る（Secure Enclave の P-256）。作った公開鍵の1行を返す
    func createKey() async throws -> String
    /// 接続先を忘れるときに、その接続先のトークン・ホストの鍵を消す。
    /// remaining は残るほかの接続先（同じホスト・ポートを使うものがあれば、ホストの鍵は残す）
    func forget(_ profile: ConnectionProfile, remaining: [ConnectionProfile]) async
}

/// デモだけの作り方（画面のテスト用。本番は SSHBackend.swift の AppBackend）
struct DefaultBackend: ConnectionBackend {
    let demoHost: DemoHost
    private let demoTokens = MemoryTokenStore(token: DemoHost.token)

    init(demoHost: DemoHost) {
        self.demoHost = demoHost
    }

    func makeTransport(for profile: ConnectionProfile) -> BoardStore.TransportFactory {
        if profile.isDemo { return DemoTransport.factory(host: demoHost) }
        return { UnavailableTransport() }
    }

    func tokenStore(for profile: ConnectionProfile) -> any TokenStore {
        profile.isDemo ? demoTokens : MemoryTokenStore()
    }

    func publicKey() async -> String? { nil }

    func createKey() async throws -> String {
        throw TransportError.connectFailed(String(localized: "この版では鍵を作れません"))
    }

    func forget(_ profile: ConnectionProfile, remaining: [ConnectionProfile]) async {}
}

/// DefaultBackend で接続先につなごうとしたときの通信（いつも失敗する）
struct UnavailableTransport: BoardTransport {
    let events: AsyncStream<BoardEvent> = AsyncStream { $0.finish() }
    func connect(_ credential: Credential) async throws -> Session {
        throw TransportError.connectFailed(String(localized: "この版では SSH でつなげません"))
    }
    func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue { throw TransportError.notConnected }
    func close() async {}
}
