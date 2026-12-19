import Foundation
import KanbanCore
import NIOCore
import NIOTransportServices
import XCTest
@testable import KanbanSSH

/// リポジトリの一番上
let repoRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent() // KanbanSSHTests
    .deletingLastPathComponent() // Tests
    .deletingLastPathComponent() // KanbanSSH
    .deletingLastPathComponent() // ios
    .deletingLastPathComponent()

/// 子プロセスを動かし、終わるのを待てるようにする。
/// Process.waitUntilExit はメインのランループで終わりを待つので、XCTest の async のテストから呼ぶと止まることがある。
/// 代わりに terminationHandler（別のキューで呼ばれる）とセマフォで待つ
final class ChildProcess: @unchecked Sendable {
    let process = Process()
    private let exited = DispatchSemaphore(value: 0)

    init(_ executable: String, _ args: [String]) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.terminationHandler = { [exited] _ in exited.signal() }
    }

    func run() throws { try process.run() }

    /// 終わるまで待つ（timeout 秒で諦めて SIGKILL）。終わったときの状態を返す
    @discardableResult
    func wait(timeout: TimeInterval = 10) -> Int32 {
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 2)
            return -1
        }
        exited.signal() // 2回目の wait もすぐ返るように
        return process.terminationStatus
    }

    func stop() {
        if process.isRunning { process.terminate() }
        wait(timeout: 5)
    }
}

/// 子プロセスの標準出力を1行ずつ受け取る
final class LineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []

    init(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.lock.withLock {
                self.buffer.append(d)
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: self.buffer[self.buffer.startIndex..<nl], as: UTF8.self)
                    self.buffer = Data(self.buffer[self.buffer.index(after: nl)...])
                    self.lines.append(line)
                }
            }
        }
    }

    func next(timeout: TimeInterval = 10) async throws -> String {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let l: String = lock.withLock({ lines.isEmpty ? nil : lines.removeFirst() }) { return l }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "LineReader", code: 1, userInfo: [NSLocalizedDescriptionKey: "子プロセスから返事がありません"])
    }
}

/// Node で立てた本物の RemoteHost（ios/scripts/remote-host-harness.js）
final class NodeHost: @unchecked Sendable {
    private let child = ChildProcess("/usr/bin/env", [])
    var process: Process { child.process }
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let reader: LineReader
    private(set) var port = 0
    private(set) var choppyPort = 0
    private(set) var pairCode = ""

    init() throws {
        reader = LineReader(stdout.fileHandleForReading)
        let p = child.process
        p.arguments = ["node", repoRoot.appendingPathComponent("ios/scripts/remote-host-harness.js").path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin"
        p.environment = env
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        try child.run()
    }

    static func start() async throws -> NodeHost {
        let h: NodeHost
        do { h = try NodeHost() } catch { throw XCTSkip("node を起動できません: \(error)") }
        let first: String
        do { first = try await h.reader.next() } catch {
            h.stop()
            throw XCTSkip("node で RemoteHost を立てられません")
        }
        let v = try JSONValue(json: Data(first.utf8))
        h.port = v["port"]?.intValue ?? 0
        h.choppyPort = v["choppyPort"]?.intValue ?? 0
        h.pairCode = v["pairCode"]?.stringValue ?? ""
        return h
    }

    /// 新しい6桁のコードを出してもらう
    func newCode() async throws -> String {
        try send("code")
        let v = try JSONValue(json: Data(try await reader.next().utf8))
        pairCode = v["pairCode"]?.stringValue ?? ""
        return pairCode
    }

    /// ペアを全部破棄する（つながっている接続も切れる）
    func clearPairs() async throws {
        try send("clear")
        _ = try await reader.next()
    }

    private func send(_ cmd: String) throws {
        try stdin.fileHandleForWriting.write(contentsOf: Data((cmd + "\n").utf8))
    }

    func stop() {
        try? stdin.fileHandleForWriting.close()
        child.stop()
    }
}

/// テストの間、1つの Node を使い回す（このマシンでは node の起動に数秒かかるため）。
/// テストのプロセスが終わると標準入力が閉じ、node も終わる
actor SharedNodeHost {
    static let instance = SharedNodeHost()
    private var host: NodeHost?

    /// 使い回しの RemoteHost。呼ぶたびに新しい6桁のコードを出しておく
    func get() async throws -> NodeHost {
        if host == nil || host?.process.isRunning == false {
            host = try await NodeHost.start()
        } else {
            _ = try await host!.newCode()
        }
        return host!
    }
}

/// テスト用: ふつうの TCP の ByteChannel（SSH の代わりに、RemoteHost に直接つなぐ）
enum TCPByteChannel {
    static func open(port: Int, host: String = "127.0.0.1") async throws -> NIOByteChannel {
        let (incoming, sink) = AsyncStream<Data>.makeStream()
        let channel = try await NIOTSConnectionBootstrap(group: NIOTSEventLoopGroup.singleton)
            .channelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    try ch.pipeline.syncOperations.addHandler(InboundStreamHandler(sink))
                }
            }
            .connect(host: host, port: port).get()
        return NIOByteChannel(channel: channel, incoming: incoming)
    }
}

/// テスト用: TCP で RemoteHost に直接つなぐ BoardTransport（BoardStore と組み合わせて確かめる）
final class TCPTransport: BoardTransport, @unchecked Sendable {
    let port: Int
    let events: AsyncStream<BoardEvent>
    private let sink: AsyncStream<BoardEvent>.Continuation
    private let lock = NSLock()
    private var wire: WireClient?

    init(port: Int) {
        self.port = port
        (events, sink) = AsyncStream<BoardEvent>.makeStream()
    }

    func connect(_ credential: Credential) async throws -> Session {
        let ch = try await TCPByteChannel.open(port: port)
        let w = WireClient(channel: ch, events: sink)
        lock.withLock { wire = w }
        w.start()
        return try await w.authenticate(credential, timeout: 5)
    }

    func invoke(_ channel: String, _ arg: JSONValue?) async throws -> JSONValue {
        guard let w = lock.withLock({ wire }) else { throw TransportError.notConnected }
        return try await w.invoke(channel, arg)
    }

    func close() async {
        let w = lock.withLock { wire }
        await w?.close()
        sink.finish()
    }
}

/// テスト用: 届いたことにするバイト列を、こちらで決める ByteChannel
final class ScriptedByteChannel: ByteChannel, @unchecked Sendable {
    let incoming: AsyncStream<Data>
    let feed: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var _written: [Data] = []

    init() {
        (incoming, feed) = AsyncStream<Data>.makeStream()
    }

    var written: [Data] { lock.withLock { _written } }

    func write(_ data: Data) async throws {
        lock.withLock { _written.append(data) }
    }

    func close() async {
        feed.finish()
    }
}

/// 条件がそろうまで待つ
func eventually(timeout: Double = 5, _ check: @escaping () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await check() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return await check()
}

/// イベントを集める
actor EventLog {
    private(set) var events: [BoardEvent] = []
    private(set) var finished = false
    func add(_ e: BoardEvent) { events.append(e) }
    func finish() { finished = true }

    nonisolated func collect(_ stream: AsyncStream<BoardEvent>) -> Task<Void, Never> {
        Task {
            for await e in stream { await self.add(e) }
            await self.finish()
        }
    }
}

/// 失敗の種類を確かめる
func assertThrows<T>(_ body: () async throws -> T, file: StaticString = #filePath, line: UInt = #line, _ check: (Error) -> Bool) async {
    do {
        _ = try await body()
        XCTFail("失敗するはずが成功した", file: file, line: line)
    } catch {
        XCTAssertTrue(check(error), "思っていない失敗: \(error)", file: file, line: line)
    }
}
