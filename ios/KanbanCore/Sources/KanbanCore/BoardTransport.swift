import Foundation

// 通信の形。画面と BoardStore は、通信の方式（SSH・デモ・あとで Cloudflare 経由）を知らずに、これだけを通して操作する。

/// 接続するときに渡す、ホストに入るための情報
public enum Credential: Sendable, Hashable {
    /// 初めての接続。PC の「ホストを開始」で出た6桁のコード（Cloudflare 経由では「スマホから使う」の8文字のコード）
    case pairingCode(String)
    /// 2回目から。ペアリングでもらったトークン
    case token(String)
}

// トークン・コードは、print やログ・エラーの説明に出さない（"\(credential)" と書いても伏せる）
extension Credential: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        switch self {
        case .pairingCode: return "pairingCode(<redacted>)"
        case .token: return "token(<redacted>)"
        }
    }

    public var debugDescription: String { description }
}

extension Session: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "Session(token: \(token == nil ? "nil" : "<redacted>"), port: \(port.map(String.init) ?? "nil"))"
    }

    public var debugDescription: String { description }
}

/// つながった結果
public struct Session: Sendable, Hashable {
    /// ペアリングしたときにホストが出したトークン（Vault に保存する）。token で入ったときは nil
    public var token: String?
    /// ホストの待ち受けのポート
    public var port: Int?
    /// この経路で使える操作（channel）。nil なら全部（SSH の入口）。
    /// Cloudflare 経由（スマホ用の API）では、マージ・PR・完了などが使えない
    public var channels: Set<String>?
    /// ホストの PC の目印（pcId）。同じ PC の接続先を増やさずにまとめるのに使う。前の版の PC は送らないので nil
    public var pcId: String?

    public init(token: String? = nil, port: Int? = nil, channels: Set<String>? = nil, pcId: String? = nil) {
        self.token = token
        self.port = port
        self.channels = channels
        self.pcId = pcId
    }
}

/// ホストから届くイベント。v1.0 で使うのは board:changed と card:log だけ（terminal:* などは読み捨てる）
public enum BoardEvent: Sendable, Hashable {
    /// ボード全体（変化のたびに全体が届く）
    case boardChanged(JSONValue)
    /// 会話の1件
    case cardLog(cardId: String, entry: JSONValue)

    /// ホストのイベント（channel と payload）を読む。使わないもの・形の合わないものは nil
    public init?(channel: String, payload: JSONValue?) {
        switch channel {
        case "board:changed":
            guard let p = payload, p.objectValue != nil else { return nil }
            self = .boardChanged(p)
        case "card:log":
            guard let id = payload?["id"]?.stringValue, let entry = payload?["entry"], entry.objectValue != nil else { return nil }
            self = .cardLog(cardId: id, entry: entry)
        default:
            return nil
        }
    }
}

/// 通信の失敗
public enum TransportError: Error, Sendable, Hashable, LocalizedError {
    /// トークンが無効（自動の再接続をやめ、6桁のコードの入力に戻す）
    case badToken(String)
    /// ペアリングコードが違うか期限切れ
    case pairingFailed(String)
    /// 返事が来る前に接続が切れた（操作は再送しない。結果はボードを読み直して確かめる）
    case connectionLost
    /// まだつながっていない・もう閉じた
    case notConnected
    /// ホストが操作を断った（メッセージはホストの言葉）
    case remote(String)
    /// つなげなかった（ネットワーク・SSH など）
    case connectFailed(String)
    /// 時間内に返事が来なかった
    case timeout

    public var errorDescription: String? {
        switch self {
        case .badToken(let m), .pairingFailed(let m), .remote(let m), .connectFailed(let m): return m
        case .connectionLost: return CoreText.pick(ja: "返事が来る前に接続が切れました", en: "The connection dropped before the host replied")
        case .notConnected: return CoreText.pick(ja: "ホストにつながっていません", en: "Not connected to the host")
        case .timeout: return CoreText.pick(ja: "ホストから返事がありません", en: "The host did not reply")
        }
    }
}

/// 通信の方式（SSHTransport・DemoTransport）が守る形。1つの値は1回の接続に使い、切れたら作り直す
public protocol BoardTransport: Sendable {
    /// つないで、ペアリングか認証まで済ませる（失敗したら TransportError）
    func connect(_ credential: Credential) async throws -> Session
    /// 操作を1つ送り、返事の data を返す（data が無ければ .null）
    func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue
    /// ホストからのイベント。接続が切れたら終わる
    var events: AsyncStream<BoardEvent> { get }
    func close() async
}
