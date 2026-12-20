import Foundation

/// ペアリングでもらったトークンの置き場所（本番は Vault が Keychain に置く。テストとデモはメモリ）
public protocol TokenStore: Sendable {
    func loadToken() async -> String?
    func saveToken(_ token: String) async throws
    func deleteToken() async
}

public actor MemoryTokenStore: TokenStore {
    private var token: String?
    public init(token: String? = nil) { self.token = token }
    public func loadToken() async -> String? { token }
    public func saveToken(_ token: String) async throws { self.token = token }
    public func deleteToken() async { token = nil }
}

/// 再接続の待ち時間（PC 版と同じ 0・2・5・10・20・30 秒。そのあとは 30 秒ごと）
public struct ReconnectPolicy: Sendable, Hashable {
    public var delays: [Int]
    public init(delays: [Int] = [0, 2, 5, 10, 20, 30]) { self.delays = delays }
    /// attempt 回目（0 から）の前に待つ秒数
    public func delay(forAttempt attempt: Int) -> Int {
        guard !delays.isEmpty else { return 0 }
        return delays[min(max(attempt, 0), delays.count - 1)]
    }
}

/// 接続の様子（画面の上の帯・操作ボタンを押せるかに使う）
public enum ConnectionState: Sendable, Hashable {
    /// まだ始めていない
    case idle
    /// つないでいる（attempt は 0 から）
    case connecting(attempt: Int)
    /// つながっていて、ボードを読み終えた
    case connected
    /// 次に試すまで待っている
    case waitingToRetry(attempt: Int, seconds: Int)
    /// トークンが無い・無効。6桁のコードの入力に戻す（自動の再接続はしない）
    case needsPairing(message: String)
    /// アプリが背面に回ったので閉じた
    case suspended
    /// 人の手が要る失敗（公開鍵が未登録・ホストの鍵が違うなど）で、自動の再接続を止めた。
    /// 前面に戻ったとき・「もう一度つなぐ」で、もう一度試す
    case stopped(message: String)

    public var isConnected: Bool { self == .connected }
}

/// 接続の失敗のうち、待って試し直しても直らないもの（人の手が要るもの）を見分ける。
/// 通信の方式（SSH など）の失敗の型が守る。requiresUserAction が true なら、BoardStore は自動の再接続を止める
public protocol UserActionRequiredError: Error {
    var requiresUserAction: Bool { get }
}

/// 画面に知らせたいこと
public enum StoreNotice: Sendable, Hashable {
    /// 返事が来る前に切れたので、操作は再送せず、ボードを読み直した（channel は切れた操作）
    case outcomeUnknown(channel: String)
}

/// 操作の失敗（TransportError のほかに）
public enum StoreError: Error, Sendable, Hashable, LocalizedError {
    /// 返事が来る前に切れた。結果はボードを読み直して確かめる（再送はしない）
    case outcomeUnknown(channel: String)
    /// 送る前に、ホストの「今のリポジトリ」が替わっていた（PC で切り替えたなど）。送っていない
    case repoChanged(expected: String, current: String)

    public var errorDescription: String? {
        switch self {
        case .outcomeUnknown:
            return CoreText.pick(ja: "返事が来る前に接続が切れました。二重に実行しないよう再送はせず、ボードを読み直します。結果をボードで確かめてから、もう一度送るか決めてください",
                                 en: "The connection dropped before the host replied. The request was not resent; the board will be reloaded. Check the board before sending it again")
        case .repoChanged:
            return CoreText.pick(ja: "PC で今のリポジトリが替わったので、送りませんでした",
                                 en: "The current repository changed on the PC, so nothing was sent")
        }
    }
}

/// 画面に渡す、ボードの今の様子
public struct BoardSnapshot: Sendable, Hashable {
    public var board: Board?
    public var connection: ConnectionState
    /// ボードを最後に受け取った時刻（切れている間は「最終更新 12:34」と出す）
    public var lastUpdated: Date?
    /// 開いているタスク
    public var openCardId: String?
    /// 開いているタスクの会話（card:logs と、そのあと届いた card:log）
    public var openCardLogs: [JSONValue]
    public var notice: StoreNotice?
    /// 最後につなげなかった理由（試し直している間に出す。つながったら消す）
    public var lastError: String?
    /// 今の経路で使える操作（nil なら全部）。Cloudflare 経由ではマージ・PR・完了が無い
    public var availableChannels: Set<String>?
    /// つないでいるホストの PC の目印（前の版の PC なら nil）。アプリが同じ PC の接続先をまとめるのに使う
    public var pcId: String?

    /// 操作ボタンを押せるか（切れている間は押せない）
    public var canOperate: Bool { connection.isConnected }

    /// この操作（channel）を今の経路で使えるか
    public func allows(_ channel: String) -> Bool { availableChannels?.contains(channel) ?? true }
}

/// ボードの状態を持ち、接続・再接続・操作を受け持つ。
/// - 再接続のたびに auth → board:get、開いているタスクがあれば card:logs も読み直す
/// - 返事が来る前に切れた操作は再送せず、つなぎ直してボードを読み直す
/// - 最後のボードはファイルに残す（BoardCache）
public actor BoardStore {
    public typealias TransportFactory = @Sendable () -> any BoardTransport
    public typealias Sleeper = @Sendable (_ seconds: Int) async throws -> Void

    private let makeTransport: TransportFactory
    private let tokens: any TokenStore
    private let cache: BoardCache?
    private let policy: ReconnectPolicy
    private let sleeper: Sleeper
    private let cacheDelay: Double

    private var snapshot: BoardSnapshot
    private var transport: (any BoardTransport)?
    /// つないだ回数（切れた操作が、今の接続のものかを見分ける）
    private var generation = 0
    private var loopTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Error>?
    private var saveTask: Task<Void, Never>?
    private var subscribers: [UUID: AsyncStream<BoardSnapshot>.Continuation] = [:]
    /// 回線が変わったなどで、待たずにすぐ試す
    private var wakeRequested = false
    /// 進行中のペアリングの通信。stopLoop() で閉じて、途中で止める
    private var pairingTransport: (any BoardTransport)?
    /// 会話（card:logs）を読んでいる途中のもの。読んでいる間に届いた card:log はここにためて、読み終えたら履歴とつなぐ
    /// （読み終えた配列で置き換えると、その間に届いた発言が消えるため）。token は新しい読み込みほど大きい
    private var logLoad: (cardId: String, token: Int, buffered: [JSONValue])?
    private var logLoadCounter = 0
    /// ペアリングの世代。stopLoop()・新しいペアリングで進め、古いペアリングの結果（トークン・つなぎ直し）を捨てる
    private var pairingEpoch = 0
    /// 進行中のペアリングの世代（ペアリング中だけ値がある）。この間は start() で別の接続を始めない
    private var pairingOwner: Int?

    public init(
        transport makeTransport: @escaping TransportFactory,
        tokens: any TokenStore,
        cache: BoardCache? = nil,
        policy: ReconnectPolicy = ReconnectPolicy(),
        sleeper: Sleeper? = nil,
        cacheDelay: Double = 1.0
    ) {
        self.makeTransport = makeTransport
        self.tokens = tokens
        self.cache = cache
        self.policy = policy
        self.sleeper = sleeper ?? { s in try await Task.sleep(nanoseconds: UInt64(s) * 1_000_000_000) }
        self.cacheDelay = cacheDelay
        // 前回のボードを読んでおく（つながるまで、最終更新の時刻つきで出す）
        let saved = cache?.load()
        snapshot = BoardSnapshot(board: saved.flatMap { Board($0.board) }, connection: .idle, lastUpdated: saved?.savedAt, openCardId: nil, openCardLogs: [], notice: nil)
    }

    // MARK: - 状態の受け取り

    public var current: BoardSnapshot { snapshot }

    /// 状態が変わるたびに届く（最初に今の状態が1回届く）
    public func updates() -> AsyncStream<BoardSnapshot> {
        let id = UUID()
        let (stream, cont) = AsyncStream<BoardSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[id] = cont
        cont.yield(snapshot)
        cont.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func publish() {
        for c in subscribers.values { c.yield(snapshot) }
    }

    private func setConnection(_ s: ConnectionState) {
        guard snapshot.connection != s else { return }
        snapshot.connection = s
        publish()
    }

    public func clearNotice() {
        snapshot.notice = nil
        publish()
    }

    // MARK: - 接続

    /// 保存したトークンでつなぎ始める（つながっている・つなぎ中・ペアリング中なら何もしない）。
    /// ペアリング中は、ペアリングが終わったときに自分でつなぐので、ここで別の接続を始めない
    /// （非アクティブから戻ったときの resume() などで、接続が2つにならないように）
    public func start() {
        guard loopTask == nil, pairingOwner == nil else { return }
        loopTask = Task { await self.runLoop(initial: nil) }
    }

    /// 6桁のコードでペアリングする。トークンを保存し、そのままつながった状態にする。
    /// 途中で背面に回る・接続先を忘れる（stopLoop()）・新しいペアリングを始めると、この呼び出しは
    /// CancellationError で終わり、届いた結果（トークン・つなぎ直し）は捨てる。
    /// 返すのは、つないだホストの PC の目印（前の版の PC なら nil）
    @discardableResult
    public func pair(code: String) async throws -> String? {
        // 最初の await より前に「ペアリング中」にする（前の接続を止めている間に start() が別の接続を始めないように）
        pairingEpoch += 1
        let epoch = pairingEpoch
        pairingOwner = epoch
        defer {
            if pairingOwner == epoch { pairingOwner = nil }
            if pairingEpoch == epoch { pairingTransport = nil }
        }
        // 前のペアリング（あれば）と、今の接続を止める
        if let old = pairingTransport {
            pairingTransport = nil
            await old.close()
        }
        await stopLoop(cancellingPairing: false)
        if isStalePairing(epoch) { throw CancellationError() }
        setConnection(.connecting(attempt: 0))
        let t = makeTransport()
        pairingTransport = t
        let pcId: String?
        do {
            let session = try await t.connect(.pairingCode(code))
            pcId = session.pcId
            snapshot.availableChannels = session.channels
            snapshot.pcId = session.pcId
            if isStalePairing(epoch) { throw CancellationError() }
            guard let token = session.token, !token.isEmpty else {
                throw TransportError.pairingFailed(CoreText.pick(ja: "ホストからトークンが届きませんでした", en: "The host did not return a token"))
            }
            try await tokens.saveToken(token)
            if isStalePairing(epoch) {
                // 保存している間に止められた（接続先を忘れたなど）。保存したトークンも残さない
                await tokens.deleteToken()
                throw CancellationError()
            }
        } catch {
            await t.close()
            if isStalePairing(epoch) { throw CancellationError() }
            setConnection(.needsPairing(message: error.localizedDescription))
            throw error
        }
        loopTask = Task { await self.runLoop(initial: t) }
        return pcId
    }

    /// このペアリングが、あとから止められた・新しいペアリングに替わったか
    private func isStalePairing(_ epoch: Int) -> Bool {
        pairingEpoch != epoch || Task.isCancelled
    }

    /// アプリが背面に回った（iOS は背面の通信を止めるので、閉じておく）
    public func suspend() async {
        await stopLoop()
        flushCache()
        setConnection(.suspended)
    }

    /// 前面に戻った（人の手が要る失敗で止めていたときも、もう一度試す）
    public func resume() {
        if case .needsPairing = snapshot.connection { return }
        start()
    }

    /// 「もう一度つなぐ」。待っている間なら待たずに試し、止めていたら始め直す
    public func retryNow() {
        if case .needsPairing = snapshot.connection { return }
        if loopTask != nil {
            networkChanged()
        } else {
            start()
        }
    }

    /// 回線が変わった（Wi-Fi から 5G など）ときに、つながっている接続を捨てて、すぐつなぎ直す。
    /// 前の回線の接続は、黙って届かなくなることがあるため
    public func reconnectNow() async {
        if case .needsPairing = snapshot.connection { return }
        guard loopTask != nil else { return }
        await stopLoop()
        wakeRequested = true
        setConnection(.connecting(attempt: 0))
        start()
    }

    /// 回線が変わった（Wi-Fi から 5G など）。待たずにすぐ試す
    public func networkChanged() {
        wakeRequested = true
        sleepTask?.cancel()
    }

    /// 接続先を忘れる（トークンと保存したボードを消す）
    public func forget() async {
        await stopLoop()
        await tokens.deleteToken()
        cache?.clear()
        snapshot = BoardSnapshot(board: nil, connection: .needsPairing(message: ""), lastUpdated: nil, openCardId: nil, openCardLogs: [], notice: nil)
        publish()
    }

    private func stopLoop(cancellingPairing: Bool = true) async {
        // 進行中のペアリングも止める（結果は pair(code:) の中で捨てる）
        if cancellingPairing {
            pairingEpoch += 1
            pairingOwner = nil
            if let p = pairingTransport {
                pairingTransport = nil
                await p.close()
            }
        }
        let task = loopTask
        loopTask = nil
        task?.cancel()
        sleepTask?.cancel()
        if let t = transport {
            transport = nil
            await t.close()
        }
        await task?.value
    }

    private func runLoop(initial: (any BoardTransport)?) async {
        var attempt = 0
        var ready = initial
        while !Task.isCancelled {
            let t: any BoardTransport
            if let r = ready {
                t = r
                ready = nil
            } else {
                // 待つ（回線が変わったら待たずに試す）
                let wait = policy.delay(forAttempt: attempt)
                if wait > 0 && !wakeRequested {
                    setConnection(.waitingToRetry(attempt: attempt, seconds: wait))
                    let s = sleeper
                    let task = Task { try await s(wait) }
                    sleepTask = task
                    _ = try? await task.value
                    sleepTask = nil
                    if Task.isCancelled { break }
                }
                wakeRequested = false
                guard let token = await tokens.loadToken(), !token.isEmpty else {
                    setConnection(.needsPairing(message: ""))
                    break
                }
                setConnection(.connecting(attempt: attempt))
                t = makeTransport()
                do {
                    let session = try await t.connect(.token(token))
                    snapshot.availableChannels = session.channels
                    snapshot.pcId = session.pcId
                } catch TransportError.badToken(let message) {
                    await t.close()
                    await tokens.deleteToken()
                    setConnection(.needsPairing(message: message))
                    break
                } catch let e as UserActionRequiredError where e.requiresUserAction {
                    // 待っても直らない（公開鍵が未登録・ホストの鍵が違うなど）。理由を出して止める
                    await t.close()
                    snapshot.lastError = e.localizedDescription
                    setConnection(.stopped(message: e.localizedDescription))
                    break
                } catch {
                    await t.close()
                    snapshot.lastError = error.localizedDescription
                    attempt += 1
                    continue
                }
            }
            if Task.isCancelled {
                await t.close()
                break
            }
            generation += 1
            transport = t
            let served = await serve(t)
            transport = nil
            await t.close()
            if Task.isCancelled { break }
            // つながって読めていたら、次は待たずに試す。読む前に切れたら待ち時間を伸ばす
            attempt = served ? 0 : attempt + 1
            setConnection(.connecting(attempt: attempt))
        }
        if loopTask != nil, Task.isCancelled == false { loopTask = nil }
    }

    /// つながった1回分。イベントを先に聞き始めてから board:get（と card:logs）を読み、切れるまでイベントを受ける。
    /// ボードを読めたら true
    private func serve(_ t: any BoardTransport) async -> Bool {
        let events = t.events
        let listener = Task { [weak self] in
            for await ev in events {
                await self?.handle(ev)
            }
        }
        var loaded = false
        // 開いているタスクがあれば、ボードを読む前から card:log をためておく（つなぎ直しの間に届いた発言を落とさない）
        let reload = snapshot.openCardId.map { ($0, beginLogLoad($0)) }
        do {
            let board = try await t.invoke("board:get", nil)
            applyBoard(board)
            if let (id, token) = reload {
                let logs = try await t.invoke("card:logs", .string(id))
                finishLogLoad(token, cardId: id, history: logs.arrayValue ?? [], publishing: false)
            }
            loaded = true
            snapshot.lastError = nil
            snapshot.connection = .connected
            publish()
        } catch {
            if let (_, token) = reload { abandonLogLoad(token) }
            listener.cancel()
            return false
        }
        await listener.value
        return loaded
    }

    private func handle(_ ev: BoardEvent) {
        switch ev {
        case .boardChanged(let raw):
            applyBoard(raw)
        case .cardLog(let id, let entry):
            guard id == snapshot.openCardId else { return }
            if var load = logLoad, load.cardId == id {
                // 会話を読んでいる途中: 読み終えたら履歴とつなぐ
                load.buffered.append(entry)
                logLoad = load
                return
            }
            snapshot.openCardLogs.append(entry)
            publish()
        }
    }

    private func applyBoard(_ raw: JSONValue) {
        guard let b = Board(raw) else { return }
        snapshot.board = b
        snapshot.lastUpdated = Date()
        publish()
        scheduleSave()
    }

    private func scheduleSave() {
        guard cache != nil, saveTask == nil else { return }
        let delay = cacheDelay
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            await self?.flushCache()
        }
    }

    /// 待っている保存をすぐ書く
    public func flushCache() {
        saveTask?.cancel()
        saveTask = nil
        guard let cache, let b = snapshot.board else { return }
        try? cache.save(b.raw, at: snapshot.lastUpdated ?? Date())
    }

    // MARK: - タスクを開く

    /// タスクを開く（会話を読む。再接続のたびにも読み直す）
    public func openCard(_ id: String) async throws {
        snapshot.openCardId = id
        snapshot.openCardLogs = []
        publish()
        let token = beginLogLoad(id)
        let logs: JSONValue
        do {
            logs = try await perform("card:logs", .string(id))
        } catch {
            abandonLogLoad(token)
            throw error
        }
        finishLogLoad(token, cardId: id, history: logs.arrayValue ?? [])
    }

    /// 会話を読み始める（これより前の読み込みの結果は、届いても使わない）
    private func beginLogLoad(_ id: String) -> Int {
        logLoadCounter += 1
        logLoad = (id, logLoadCounter, [])
        return logLoadCounter
    }

    /// 読み終えた履歴に、読んでいる間に届いた発言をつなぐ（新しい読み込みに替わっていたら何もしない）
    private func finishLogLoad(_ token: Int, cardId: String, history: [JSONValue], publishing: Bool = true) {
        guard let load = logLoad, load.token == token else { return }
        logLoad = nil
        guard snapshot.openCardId == cardId else { return }
        snapshot.openCardLogs = Self.mergeLogs(history: history, arrived: load.buffered)
        if publishing { publish() }
    }

    /// 読めなかった（切れたなど）。ためていた発言は今の会話の後ろに足しておく（つながったら読み直す）
    private func abandonLogLoad(_ token: Int) {
        guard let load = logLoad, load.token == token else { return }
        logLoad = nil
        guard snapshot.openCardId == load.cardId, !load.buffered.isEmpty else { return }
        snapshot.openCardLogs.append(contentsOf: load.buffered)
        publish()
    }

    /// 履歴と、読んでいる間に届いた発言をつなぐ。ホストが履歴に入れたあとで送った発言は、
    /// 履歴にも入っているので、履歴の終わりのほうに同じものがあれば足さない
    static func mergeLogs(history: [JSONValue], arrived: [JSONValue]) -> [JSONValue] {
        guard !arrived.isEmpty else { return history }
        let tail = history.suffix(max(64, arrived.count * 4))
        var out = history
        for e in arrived where !tail.contains(e) && !out.dropFirst(history.count).contains(e) {
            out.append(e)
        }
        return out
    }

    public func closeCard() {
        logLoad = nil
        snapshot.openCardId = nil
        snapshot.openCardLogs = []
        publish()
    }

    // MARK: - 操作

    /// 操作を1つ送る。返事の前に切れたら再送せず、つなぎ直してボードを読み直す（StoreError.outcomeUnknown）
    @discardableResult
    public func perform(_ channel: String, _ arg: JSONValue? = nil) async throws -> JSONValue {
        guard let t = transport, snapshot.connection.isConnected else { throw TransportError.notConnected }
        let gen = generation
        do {
            return try await t.invoke(channel, arg)
        } catch TransportError.connectionLost {
            snapshot.notice = .outcomeUnknown(channel: channel)
            publish()
            // 切れた接続を閉じる（イベントが終わり、runLoop がつなぎ直して board:get を読む）
            if gen == generation, transport != nil {
                transport = nil
                setConnection(.connecting(attempt: 0))
            }
            await t.close()
            throw StoreError.outcomeUnknown(channel: channel)
        }
    }
}
