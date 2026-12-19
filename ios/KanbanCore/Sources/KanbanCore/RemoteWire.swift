import Foundation

// ホストの遠隔操作（src/remote.js）の、1行に1つの JSON を送り合う決まり。
// SSHTransport（と、あとで足す別の通信）は、ここで行を作り・分け・返事を id で対応付ける。
//
//   → {"id":1,"type":"pair","code":"123456"}
//   ← {"id":1,"type":"result","ok":true,"data":{"token":"…","port":17831}}
//   → {"id":2,"type":"auth","token":"…"}
//   ← {"id":2,"type":"result","ok":false,"code":"BAD_TOKEN","error":"…"}
//   → {"id":3,"type":"invoke","channel":"card:permission","arg":{…}}
//   ← {"type":"event","channel":"board:changed","payload":{…}}
public enum RemoteWire {
    /// ホストへ送る1行（末尾の改行つき）
    public static func requestLine(id: Int, type: String, fields: [String: JSONValue]) -> Data {
        var obj = fields
        obj["id"] = .number(Double(id))
        obj["type"] = .string(type)
        var data = JSONValue.object(obj).jsonData()
        data.append(0x0A)
        return data
    }

    public static func pairLine(id: Int, code: String) -> Data {
        requestLine(id: id, type: "pair", fields: ["code": .string(code)])
    }

    public static func authLine(id: Int, token: String) -> Data {
        requestLine(id: id, type: "auth", fields: ["token": .string(token)])
    }

    public static func invokeLine(id: Int, channel: String, arg: JSONValue?) -> Data {
        var f: [String: JSONValue] = ["channel": .string(channel)]
        if let arg { f["arg"] = arg }
        return requestLine(id: id, type: "invoke", fields: f)
    }

    /// ホストから届いた1行の中身
    public enum Incoming: Sendable, Hashable {
        case result(id: Int, outcome: Result<JSONValue, TransportError>)
        case event(channel: String, payload: JSONValue?)
    }

    /// 1行を読む。形の合わない行は nil（読み捨てる）
    public static func parse(line: Data) -> Incoming? {
        guard let v = try? JSONValue(json: line), v.objectValue != nil else { return nil }
        switch v["type"]?.stringValue {
        case "event":
            guard let ch = v["channel"]?.stringValue else { return nil }
            return .event(channel: ch, payload: v["payload"])
        case "result":
            guard let id = v["id"]?.intValue else { return nil }
            if v["ok"]?.boolValue == true { return .result(id: id, outcome: .success(v["data"] ?? .null)) }
            let message = v["error"]?.stringValue ?? CoreText.pick(ja: "ホストが操作を断りました", en: "The host refused the request")
            if v["code"]?.stringValue == "BAD_TOKEN" { return .result(id: id, outcome: .failure(.badToken(message))) }
            return .result(id: id, outcome: .failure(.remote(message)))
        default:
            return nil
        }
    }
}

/// 届いたバイト列を改行で行に分ける。日本語（UTF-8 の複数バイト）が途中で切れて届いても、行がそろうまで待つ
public struct LineSplitter: Sendable {
    private var buffer = Data()
    /// 改行を探し終えたところ（細かく切れて届いても、前に見た所を探し直さない）
    private var scanned = 0
    /// 1行の上限（これを超えたら捨てる。壊れた相手でメモリを使い切らないように）
    public var maxLineBytes: Int

    public init(maxLineBytes: Int = 64 * 1024 * 1024) {
        self.maxLineBytes = maxLineBytes
    }

    /// 足したバイト列で、そろった行を返す（改行は含まない。空行は飛ばす）
    public mutating func append(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        var start = buffer.startIndex
        var from = buffer.startIndex + scanned
        while let nl = buffer[from...].firstIndex(of: 0x0A) {
            var line = buffer[start..<nl]
            if line.last == 0x0D { line = line.dropLast() }
            if !line.isEmpty { lines.append(Data(line)) }
            start = buffer.index(after: nl)
            from = start
        }
        if start != buffer.startIndex { buffer = Data(buffer[start...]) }
        scanned = buffer.count
        if buffer.count > maxLineBytes {
            buffer = Data()
            scanned = 0
        }
        return lines
    }

    /// まだ改行の来ていないバイト数
    public var pendingBytes: Int { buffer.count }
}

/// 送った要求と返事を id で対応付ける（返事は順不同で届き、その間にイベントが割り込む）
public actor PendingReplies {
    private var nextId = 1
    private var waiting: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var closed = false

    public init() {}

    /// 次の id を取る
    public func allocate() -> Int {
        defer { nextId += 1 }
        return nextId
    }

    /// 返事を待つ。send は行を送る処理（id を登録してから呼ぶので、早く返事が来ても取りこぼさない）
    public func wait(id: Int, send: @escaping @Sendable () async throws -> Void) async throws -> JSONValue {
        if closed { throw TransportError.connectionLost }
        return try await withCheckedThrowingContinuation { cont in
            waiting[id] = cont
            Task {
                do { try await send() } catch { self.fail(id: id, error: error) }
            }
        }
    }

    /// 返事が届いた
    public func resolve(id: Int, outcome: Result<JSONValue, TransportError>) {
        guard let cont = waiting.removeValue(forKey: id) else { return }
        switch outcome {
        case .success(let v): cont.resume(returning: v)
        case .failure(let e): cont.resume(throwing: e)
        }
    }

    public func fail(id: Int, error: Error) {
        waiting.removeValue(forKey: id)?.resume(throwing: error)
    }

    /// 接続が切れた。待っているものは全部「返事の前に切れた」にする
    public func closeAll() {
        closed = true
        let all = waiting
        waiting.removeAll()
        for (_, c) in all { c.resume(throwing: TransportError.connectionLost) }
    }

    public var count: Int { waiting.count }
}
