import Foundation
import KanbanCore
import NIOCore
import NIOSSH
import NIOTransportServices

/// SSH でつなぐ先（接続先の一覧の1件に入る、秘密でない情報）
public struct SSHEndpoint: Sendable, Hashable, Codable {
    /// Tailscale の IP か名前、または家の LAN の IP
    public var host: String
    public var port: Int
    public var username: String
    /// トンネルの先（ホストの遠隔操作の待ち受け）。ふつうは 127.0.0.1:17831
    public var remoteHost: String
    public var remotePort: Int

    public init(host: String, port: Int = 22, username: String, remoteHost: String = "127.0.0.1", remotePort: Int = 17831) {
        self.host = host
        self.port = port
        self.username = username
        self.remoteHost = remoteHost
        self.remotePort = remotePort
    }

    /// ホストの鍵を覚えておくときの名前（"host:port"）
    public var hostId: String { "\(host.lowercased()):\(port)" }
}

/// SSH の direct-tcpip チャネルで、ホストの 127.0.0.1:17831 につなぐ BoardTransport。
/// iPhone の中に待ち受けのポートは作らない（チャネルの中で直接 JSON の行をやり取りする）。
/// 1つの値は1回の接続にだけ使う。切れたら BoardStore が factory で作り直す。
public final class SSHTransport: BoardTransport, @unchecked Sendable {
    /// 初めてのホストの指紋を人に見せ、つないでよいかを返す（true なら Vault に保存して続ける）
    public typealias HostKeyConfirmation = @Sendable (HostKeyInfo) async -> Bool

    public struct Options: Sendable {
        /// TCP がつながるまで
        public var connectTimeout: TimeInterval
        /// SSH の鍵の交換と認証が終わるまで（人が指紋を確かめている間は数えない）
        public var handshakeTimeout: TimeInterval
        /// pair・auth の返事まで（ホストは30秒で認証していない接続を切る）
        public var authTimeout: TimeInterval
        /// 操作の返事まで（nil なら待ち続ける。マージなどは時間がかかる）
        public var invokeTimeout: TimeInterval?

        public init(connectTimeout: TimeInterval = 15, handshakeTimeout: TimeInterval = 20, authTimeout: TimeInterval = 30, invokeTimeout: TimeInterval? = nil) {
            self.connectTimeout = connectTimeout
            self.handshakeTimeout = handshakeTimeout
            self.authTimeout = authTimeout
            self.invokeTimeout = invokeTimeout
        }
    }

    public let endpoint: SSHEndpoint
    public let events: AsyncStream<BoardEvent>
    private let eventSink: AsyncStream<BoardEvent>.Continuation
    private let clientKey: NIOSSHPrivateKey
    private let knownHosts: any KnownHostStore
    private let confirmHostKey: HostKeyConfirmation?
    private let options: Options
    private let lock = NSLock()
    private var client: WireClient?
    private var closed = false
    private var connecting = false

    public init(endpoint: SSHEndpoint, clientKey: NIOSSHPrivateKey, knownHosts: any KnownHostStore, confirmHostKey: HostKeyConfirmation? = nil, options: Options = Options()) {
        self.endpoint = endpoint
        self.clientKey = clientKey
        self.knownHosts = knownHosts
        self.confirmHostKey = confirmHostKey
        self.options = options
        (events, eventSink) = AsyncStream<BoardEvent>.makeStream()
    }

    /// BoardStore に渡す作り方（つなぎ直すたびに新しい SSHTransport を作る）。
    /// 自動の再接続では人に聞けないので、ふつうは confirmHostKey を渡さない（保存した鍵と違えば止まる）
    public static func factory(endpoint: SSHEndpoint, clientKey: NIOSSHPrivateKey, knownHosts: any KnownHostStore, confirmHostKey: HostKeyConfirmation? = nil, options: Options = Options()) -> BoardStore.TransportFactory {
        { SSHTransport(endpoint: endpoint, clientKey: clientKey, knownHosts: knownHosts, confirmHostKey: confirmHostKey, options: options) }
    }

    /// Vault の鍵とホストの鍵でつなぐ作り方（アプリが使う）。鍵はつなぐたびに Vault から読む
    /// （接続先を足したあとに鍵を作っても、そのまま使えるように）。鍵がまだ無ければ noClientKey で失敗する
    public static func factory(endpoint: SSHEndpoint, vault: Vault, confirmHostKey: HostKeyConfirmation? = nil, options: Options = Options()) -> BoardStore.TransportFactory {
        {
            do {
                guard let key = try vault.clientKey() else { return FailedTransport(SSHTransportError.noClientKey) }
                return SSHTransport(endpoint: endpoint, clientKey: key.privateKey, knownHosts: vault.knownHosts, confirmHostKey: confirmHostKey, options: options)
            } catch {
                return FailedTransport(error)
            }
        }
    }

    public func connect(_ credential: Credential) async throws -> Session {
        try lock.withLock {
            if closed { throw TransportError.notConnected }
            if connecting || client != nil { throw TransportError.connectFailed("already connected") }
            connecting = true
        }
        let channel: NIOByteChannel
        do {
            channel = try await SSHTunnel.open(
                endpoint: endpoint,
                clientKey: clientKey,
                hostKeys: HostKeyChecker(hostId: endpoint.hostId, store: knownHosts, confirm: confirmHostKey),
                options: options
            )
        } catch {
            lock.withLock { connecting = false }
            await close()
            throw error
        }
        let wire = WireClient(channel: channel, events: eventSink)
        let stillOpen: Bool = lock.withLock {
            connecting = false
            if closed { return false }
            client = wire
            return true
        }
        guard stillOpen else {
            await channel.close()
            throw TransportError.notConnected
        }
        wire.start()
        do {
            return try await wire.authenticate(credential, timeout: options.authTimeout)
        } catch {
            await close()
            throw error
        }
    }

    public func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue {
        guard let wire = lock.withLock({ client }) else { throw TransportError.notConnected }
        return try await wire.invoke(channel, arg, timeout: options.invokeTimeout)
    }

    public func close() async {
        let wire: WireClient? = lock.withLock {
            closed = true
            defer { client = nil }
            return client
        }
        await wire?.close()
        eventSink.finish()
    }
}

/// つなぐ前に分かった失敗（鍵が無い・読めない）を、connect で返すだけの通信
struct FailedTransport: BoardTransport, @unchecked Sendable {
    let error: any Error
    let events: AsyncStream<BoardEvent> = AsyncStream { $0.finish() }
    init(_ error: any Error) { self.error = error }
    func connect(_ credential: Credential) async throws -> Session { throw error }
    func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue { throw TransportError.notConnected }
    func close() async {}
}

/// SSH でつなぎ、direct-tcpip のチャネルを1本開く
enum SSHTunnel {
    static func open(endpoint: SSHEndpoint, clientKey: NIOSSHPrivateKey, hostKeys: HostKeyChecker, options: SSHTransport.Options) async throws -> NIOByteChannel {
        let state = HandshakeState()
        let group = NIOTSEventLoopGroup.singleton
        let ready = group.next().makePromise(of: Void.self)
        let username = endpoint.username

        let bootstrap = NIOTSConnectionBootstrap(group: group)
            .connectTimeout(.milliseconds(Int64(options.connectTimeout * 1000)))
            // つなげないとき（断られた・経路がない）は待たずに失敗にする。待ち時間は BoardStore の再接続が受け持つ
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(
                        role: .client(.init(
                            userAuthDelegate: KeyAuthDelegate(username: username, key: clientKey, state: state),
                            serverAuthDelegate: HostKeyDelegate(checker: hostKeys, state: state)
                        )),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(HandshakeWatcher(ready: ready, state: state))
                }
            }

        let parent: Channel
        do {
            parent = try await bootstrap.connect(host: endpoint.host, port: endpoint.port).get()
        } catch {
            state.complete(ready, error: error)
            throw TransportError.connectFailed(describe(error))
        }

        // 鍵の交換と認証を待つ（人が指紋を見ている間は時間切れにしない）
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(options.handshakeTimeout * 1_000_000_000))
            if Task.isCancelled || state.waitingForPerson { return }
            state.record(SSHTransportError.handshakeTimeout)
            parent.close(promise: nil)
        }
        do {
            try await ready.futureResult.get()
            timer.cancel()
        } catch {
            timer.cancel()
            try? await parent.close().get()
            throw state.firstError ?? TransportError.connectFailed(describe(error))
        }

        // direct-tcpip のチャネルを開く
        let (incoming, sink) = AsyncStream<Data>.makeStream()
        let childPromise = parent.eventLoop.makePromise(of: Channel.self)
        let target = SSHChannelType.DirectTCPIP(
            targetHost: endpoint.remoteHost,
            targetPort: endpoint.remotePort,
            originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        )
        parent.eventLoop.execute {
            do {
                let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(childPromise, channelType: .directTCPIP(target)) { child, _ in
                    child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(SSHChannelDataCodec())
                        try child.pipeline.syncOperations.addHandler(InboundStreamHandler(sink))
                    }
                }
            } catch {
                childPromise.fail(error)
            }
        }
        let child: Channel
        do {
            child = try await childPromise.futureResult.get()
        } catch {
            sink.finish()
            try? await parent.close().get()
            throw SSHTransportError.tunnelRejected
        }
        // どちらかが閉じたら、もう片方も閉じる（1回の接続に SSH を1本）
        child.closeFuture.whenComplete { _ in
            sink.finish()
            parent.close(promise: nil)
        }
        parent.closeFuture.whenComplete { _ in
            sink.finish()
            child.close(promise: nil)
        }
        return NIOByteChannel(channel: child, incoming: incoming) {
            try? await parent.close().get()
        }
    }

    /// 画面に出す失敗の説明（ホスト名などは含むが、秘密は含まない）
    static func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return CoreText.pick(ja: "ホストにつなげませんでした（\(String(describing: type(of: error)))）",
                             en: "Could not connect to the host (\(String(describing: type(of: error))))")
    }
}

/// SSH のあいさつの途中の様子（イベントループと Task の両方から触るので鍵をかける）
final class HandshakeState: @unchecked Sendable {
    private let lock = NSLock()
    private var _firstError: Error?
    private var _waitingForPerson = false

    /// 最初に起きた失敗（ホストの鍵の違いなど）。あとから来る「閉じた」より、こちらを返す
    func record(_ error: Error) {
        lock.withLock { if _firstError == nil { _firstError = error } }
    }

    var firstError: Error? { lock.withLock { _firstError } }

    func setWaitingForPerson() { lock.withLock { _waitingForPerson = true } }

    private var _completed = false

    /// ready を1回だけ終わらせる（失敗なら、最初に起きた失敗を優先する）
    func complete(_ ready: EventLoopPromise<Void>, error: Error?) {
        let first: Error?? = lock.withLock {
            if _completed { return nil }
            _completed = true
            return .some(_firstError)
        }
        guard let first else { return }
        if let error {
            ready.fail(first ?? error)
        } else {
            ready.succeed(())
        }
    }
    var waitingForPerson: Bool { lock.withLock { _waitingForPerson } }
}

/// 公開鍵（Secure Enclave の P-256）で入る。断られたら、ほかの方法は試さずにやめる
final class KeyAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let key: NIOSSHPrivateKey
    private let state: HandshakeState
    private var offered = false

    init(username: String, key: NIOSSHPrivateKey, state: HandshakeState) {
        self.username = username
        self.key = key
        self.state = state
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods, nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard !offered, availableMethods.contains(.publicKey) else {
            state.record(SSHTransportError.publicKeyRejected)
            nextChallengePromise.fail(SSHTransportError.publicKeyRejected)
            return
        }
        offered = true
        nextChallengePromise.succeed(.init(username: username, serviceName: "", offer: .privateKey(.init(privateKey: key))))
    }
}

/// ホストの鍵を確かめる
final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate {
    private let checker: HostKeyChecker
    private let state: HandshakeState

    init(checker: HostKeyChecker, state: HandshakeState) {
        self.checker = checker
        self.state = state
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let info = HostKeyInfo(hostKey)
        let checker = self.checker
        let state = self.state
        Task {
            do {
                try await checker.check(info) { state.setWaitingForPerson() }
                validationCompletePromise.succeed(())
            } catch {
                state.record(error)
                validationCompletePromise.fail(error)
            }
        }
    }
}

/// 認証が済んだ（UserAuthSuccessEvent）か、その前に失敗・切断したかを ready に伝える
final class HandshakeWatcher: ChannelInboundHandler {
    typealias InboundIn = Any

    private let ready: EventLoopPromise<Void>
    private let state: HandshakeState

    init(ready: EventLoopPromise<Void>, state: HandshakeState) {
        self.ready = ready
        self.state = state
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { finish(nil) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        state.record(error)
        finish(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(TransportError.connectionLost)
        context.fireChannelInactive()
    }

    private func finish(_ error: Error?) {
        state.complete(ready, error: error)
    }
}
