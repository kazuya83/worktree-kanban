import Foundation
import KanbanCore

/// ホストの遠隔操作（src/remote.js）と、1行に1つの JSON をやり取りする層。
/// バイトの通り道（ByteChannel）の上で、行に分け、返事を id で対応付け、イベントを流す。
/// SSH の部分とは分けてあるので、テストではふつうの TCP で Node の RemoteHost に直接つなげる。
///
/// - 返事は順不同で届き、その間にイベントが割り込む（id で対応を取る）
/// - 日本語（UTF-8 の複数バイト）が途中で切れて届いても、行がそろうまで待つ（LineSplitter）
/// - 返事の前に切れたら、待っている操作は全部 TransportError.connectionLost にする（再送しない）
/// - トークン・コード・会話の内容は、どこにも書き出さない
public final class WireClient: @unchecked Sendable {
    /// 1行の上限（ホストの MAX_LINE と同じ 32MB）
    public static let maxLineBytes = 32 * 1024 * 1024

    private let channel: any ByteChannel
    private let pending = PendingReplies()
    private let eventSink: AsyncStream<BoardEvent>.Continuation
    private let lock = NSLock()
    private var reader: Task<Void, Never>?
    private var closed = false

    /// events: ホストのイベントを流す先（BoardTransport の events のもと）
    public init(channel: any ByteChannel, events: AsyncStream<BoardEvent>.Continuation) {
        self.channel = channel
        self.eventSink = events
    }

    /// 受信を始める（connect の前に呼ぶ）
    public func start() {
        lock.withLock {
            guard reader == nil, !closed else { return }
            let incoming = channel.incoming
            let pending = self.pending
            let sink = eventSink
            reader = Task {
                var splitter = LineSplitter(maxLineBytes: WireClient.maxLineBytes)
                for await chunk in incoming {
                    for line in splitter.append(chunk) {
                        switch RemoteWire.parse(line: line) {
                        case .result(let id, let outcome)?:
                            await pending.resolve(id: id, outcome: outcome)
                        case .event(let channel, let payload)?:
                            // v1.0 で使わないもの（terminal:* など）は BoardEvent が nil を返すので読み捨てる
                            if let ev = BoardEvent(channel: channel, payload: payload) { sink.yield(ev) }
                        case nil:
                            break
                        }
                    }
                }
                // 相手が閉じた: 待っている操作は「返事の前に切れた」にし、イベントを終える
                await pending.closeAll()
                sink.finish()
            }
        }
    }

    /// ペアリング（6桁のコード）か、トークンでの認証を済ませる。
    /// ホストは接続から30秒で、認証していない接続を切る。timeout 秒で返事が無ければ TransportError.timeout
    public func authenticate(_ credential: Credential, timeout: TimeInterval = 30) async throws -> Session {
        switch credential {
        case .pairingCode(let code):
            do {
                let data = try await request(timeout: timeout) { RemoteWire.pairLine(id: $0, code: code) }
                guard let token = data["token"]?.stringValue, !token.isEmpty else {
                    throw TransportError.pairingFailed(CoreText.pick(ja: "ホストからトークンが届きませんでした", en: "The host did not return a token"))
                }
                return Session(token: token, port: data["port"]?.intValue, pcId: pcIdOf(data))
            } catch TransportError.remote(let message) {
                // ペアリングの失敗（コードが違う・期限切れ・5回間違えて無効）
                throw TransportError.pairingFailed(message)
            }
        case .token(let token):
            // BAD_TOKEN はそのまま TransportError.badToken で返す（BoardStore が自動の再接続をやめ、コードの入力に戻す）
            let data = try await request(timeout: timeout) { RemoteWire.authLine(id: $0, token: token) }
            return Session(token: nil, port: data["port"]?.intValue, pcId: pcIdOf(data))
        }
    }

    /// 操作を1つ送り、返事の data を返す
    public func invoke(_ channel: String, _ arg: JSONValue?, timeout: TimeInterval? = nil) async throws -> JSONValue {
        try await request(timeout: timeout) { RemoteWire.invokeLine(id: $0, channel: channel, arg: arg) }
    }

    /// 1行送って、同じ id の返事を待つ
    func request(timeout: TimeInterval?, line: @escaping @Sendable (Int) -> Data) async throws -> JSONValue {
        if isClosed { throw TransportError.notConnected }
        let pending = self.pending
        let channel = self.channel
        let id = await pending.allocate()
        var timer: Task<Void, Never>?
        if let timeout {
            timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                if Task.isCancelled { return }
                await pending.fail(id: id, error: TransportError.timeout)
            }
        }
        defer { timer?.cancel() }
        return try await pending.wait(id: id) {
            try await channel.write(line(id))
        }
    }

    public func close() async {
        let wasOpen: Bool = lock.withLock {
            defer { closed = true }
            return !closed
        }
        guard wasOpen else { return }
        await channel.close()
        await pending.closeAll()
        eventSink.finish()
    }

    private var isClosed: Bool { lock.withLock { closed } }
}

/// ホストの返事にある PC の目印（前の版のホストは送らない。空なら nil）
private func pcIdOf(_ data: JSONValue) -> String? {
    guard let s = data["pcId"]?.stringValue, !s.isEmpty else { return nil }
    return s
}
