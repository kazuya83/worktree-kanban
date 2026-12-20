import Foundation

// Cloudflare 経由の通信（PC の「スマホから使う」＝ src/mobile-server.js の /api/v1）。
// SSH の入口と同じ操作の名前・引数で話せるので、BoardTransport の形にそろえて差し替える（ADR 0011）。
// - ペアリング: POST /api/v1/pair {code, deviceName} → {token, deviceId, expiresAt}
// - 認証: Authorization: Bearer <token>。GET /api/v1/session で確かめ、使える操作（channels）を受け取る
// - 操作: POST /api/v1/invoke {channel, arg} → {ok, data} / {ok:false, error}
// - イベント: 待ち受け型のポーリング GET /api/v1/poll（Quick Tunnel は SSE の本文を通さないので、SSE は使わない）

/// 「スマホから使う」の QR コードのリンク（https://<トンネル>/#pair=<コード>）
public struct MobilePairLink: Sendable, Hashable {
    /// つなぐ先（https://xxx.trycloudflare.com など。末尾の / やパスは付けない）
    public var baseURL: URL
    /// 1回だけ使えるペアリングコード（8文字）
    public var code: String
    /// PC の目印（#pc=<ID>）。同じ PC の接続先を増やさずに URL を置き換えるのに使う。前の版の PC の QR には無い（nil）
    public var pcId: String?

    public init(baseURL: URL, code: String, pcId: String? = nil) {
        self.baseURL = baseURL
        self.code = code
        self.pcId = pcId
    }

    /// QR コードの文字から読む。https で、#pair=<コード> があるものだけ（ほかの QR は nil）
    public init?(string: String) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: s), comps.scheme?.lowercased() == "https",
              let host = comps.host, !host.isEmpty, let fragment = comps.fragment else { return nil }
        var code = ""
        var pcId = ""
        for part in fragment.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            if kv[0] == "pair" { code = kv[1].removingPercentEncoding ?? kv[1] }
            if kv[0] == "pc" { pcId = kv[1].removingPercentEncoding ?? kv[1] }
        }
        code = code.trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty else { return nil }
        guard let base = MobilePairLink.baseURL(from: s) else { return nil }
        self.init(baseURL: base, code: code, pcId: nonEmpty(pcId.trimmingCharacters(in: .whitespaces)))
    }

    /// https://host[:port] だけにする（パス・クエリ・# は外す）
    public static func baseURL(from string: String) -> URL? {
        guard let c = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme?.lowercased() == "https", let host = c.host, !host.isEmpty else { return nil }
        var b = URLComponents()
        b.scheme = "https"
        b.host = host.lowercased()
        b.port = c.port
        return b.url
    }
}

/// Cloudflare 経由で PC の「スマホから使う」につなぐ BoardTransport。1回の接続に1つ作り、切れたら作り直す
public final class HTTPTransport: BoardTransport, @unchecked Sendable {
    public let baseURL: URL
    private let deviceName: String
    private let session: URLSession
    private let pollTimeout: TimeInterval
    public let events: AsyncStream<BoardEvent>
    private let cont: AsyncStream<BoardEvent>.Continuation
    private let lock = NSLock()
    private var token: String?
    private var closed = false
    private var pollTask: Task<Void, Never>?

    /// baseURL は https://host[:port]（テストでは http://127.0.0.1:<port> も使う）
    public init(baseURL: URL, deviceName: String = "iPhone (Worktree Kanban)", pollTimeout: TimeInterval = 45, session: URLSession? = nil) {
        self.baseURL = baseURL
        self.deviceName = deviceName
        self.pollTimeout = pollTimeout
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            // poll はホストが最大 25 秒待って返すので、それより長くする
            cfg.timeoutIntervalForRequest = 60
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
        (events, cont) = AsyncStream<BoardEvent>.makeStream()
    }

    public static func factory(baseURL: URL, deviceName: String = "iPhone (Worktree Kanban)") -> BoardStore.TransportFactory {
        { HTTPTransport(baseURL: baseURL, deviceName: deviceName) }
    }

    // MARK: - BoardTransport

    public func connect(_ credential: Credential) async throws -> Session {
        try checkOpen()
        switch credential {
        case .pairingCode(let code):
            let data: JSONValue
            do {
                data = try await request("POST", "/api/v1/pair", body: ["code": .string(code), "deviceName": .string(deviceName)], auth: false)
            } catch HTTPFailure.status(_, let message), HTTPFailure.unauthorized(let message) {
                throw TransportError.pairingFailed(message)
            } catch HTTPFailure.network(let message) {
                throw TransportError.connectFailed(message)
            }
            guard let t = data["token"]?.stringValue, !t.isEmpty else {
                throw TransportError.pairingFailed(CoreText.pick(ja: "ホストからトークンが届きませんでした", en: "The host did not return a token"))
            }
            lock.withLock { token = t }
            let info = try await readSession()
            startPolling()
            return Session(token: t, channels: info.channels, pcId: info.pcId ?? nonEmpty(data["pcId"]?.stringValue))
        case .token(let t):
            lock.withLock { token = t }
            let info = try await readSession()
            startPolling()
            return Session(channels: info.channels, pcId: info.pcId)
        }
    }

    public func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue {
        try checkOpen()
        var body: [String: JSONValue] = ["channel": .string(channel)]
        if let arg { body["arg"] = arg }
        do {
            return try await request("POST", "/api/v1/invoke", body: .object(body))
        } catch HTTPFailure.unauthorized(let m) {
            throw TransportError.badToken(m)
        } catch HTTPFailure.status(_, let m) {
            throw TransportError.remote(m)
        } catch HTTPFailure.network {
            // 送ったかどうか分からない（返事が来る前に切れた）。再送はしない
            throw TransportError.connectionLost
        }
    }

    public func close() async {
        let task: Task<Void, Never>? = lock.withLock {
            closed = true
            let t = pollTask
            pollTask = nil
            return t
        }
        task?.cancel()
        cont.finish()
    }

    // MARK: - 中身

    private enum HTTPFailure: Error {
        case unauthorized(String)
        case status(Int, String)
        case network(String)
    }

    private func checkOpen() throws {
        if lock.withLock({ closed }) { throw TransportError.notConnected }
    }

    /// GET /api/v1/session でトークンを確かめ、使える操作と PC の目印（pcId。前の版の PC は送らない）を受け取る
    private func readSession() async throws -> (channels: Set<String>?, pcId: String?) {
        do {
            let s = try await request("GET", "/api/v1/session")
            let pcId = nonEmpty(s["pcId"]?.stringValue)
            guard let list = s["channels"]?.arrayValue else { return (nil, pcId) }
            return (Set(list.compactMap(\.stringValue)), pcId)
        } catch HTTPFailure.unauthorized(let m) {
            throw TransportError.badToken(m)
        } catch HTTPFailure.status(_, let m) {
            throw TransportError.connectFailed(m)
        } catch HTTPFailure.network(let m) {
            throw TransportError.connectFailed(m)
        }
    }

    /// 1回の要求。成功なら data（無ければ .null）。timeout は poll のときだけ長くする
    private func request(_ method: String, _ path: String, body: JSONValue? = nil, auth: Bool = true, timeout: TimeInterval? = nil) async throws -> JSONValue {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw HTTPFailure.network("bad url") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let timeout { req.timeoutInterval = timeout }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if auth {
            guard let t = lock.withLock({ token }) else { throw HTTPFailure.unauthorized("not paired") }
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body.jsonData()
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            // トークンなどを含めないよう、URLError の種類だけを伝える
            let code = (error as? URLError)?.code.rawValue ?? 0
            throw HTTPFailure.network(CoreText.pick(ja: "ホストにつながりません（\(code)）", en: "Cannot reach the host (\(code))"))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = try? JSONValue(json: data)
        let message = json?["error"]?.stringValue ?? "HTTP \(status)"
        if status == 401 { throw HTTPFailure.unauthorized(message) }
        guard (200..<300).contains(status), let json, json["ok"]?.boolValue == true else {
            throw HTTPFailure.status(status, message)
        }
        return json["data"] ?? .null
    }

    private func startPolling() {
        lock.withLock {
            guard !closed, pollTask == nil else { return }
            pollTask = Task { [weak self] in await self?.pollLoop() }
        }
    }

    /// 待ち受け型のポーリング。新しいイベントがあればすぐ、無ければホストが最大 25 秒待って返す。
    /// 切れたら events を終える（BoardStore がつなぎ直して board:get から読み直す）
    private func pollLoop() async {
        var seq: Int?
        var epoch = ""
        defer { cont.finish() }
        while !Task.isCancelled {
            let path = seq.map { "/api/v1/poll?after=\($0)&epoch=\(epoch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")" } ?? "/api/v1/poll"
            let data: JSONValue
            do {
                data = try await request("GET", path, timeout: pollTimeout)
            } catch {
                return
            }
            if Task.isCancelled || lock.withLock({ closed }) { return }
            let first = seq == nil
            if data["reset"]?.boolValue == true, !first {
                // 取りこぼした・ホストが起動し直した: ボードを読み直して届ける
                if let b = try? await request("POST", "/api/v1/invoke", body: ["channel": "board:get"]), let ev = BoardEvent(channel: "board:changed", payload: b) {
                    cont.yield(ev)
                }
            }
            for e in data["events"]?.arrayValue ?? [] {
                if let ch = e["channel"]?.stringValue, let ev = BoardEvent(channel: ch, payload: e["data"]) {
                    cont.yield(ev)
                }
            }
            seq = data["seq"]?.intValue ?? seq ?? 0
            epoch = data["epoch"]?.stringValue ?? epoch
        }
    }
}

/// 空の文字は nil にする（pcId の読み取り）
func nonEmpty(_ s: String?) -> String? {
    guard let s, !s.isEmpty else { return nil }
    return s
}
