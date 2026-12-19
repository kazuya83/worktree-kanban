import Foundation

/// 最後に見たボードを、アプリ内のファイルに残す（切れている間も「最終更新 12:34」と付けて出すため）。
/// iOS のファイル保護（ロック中は読めない）をかけ、iCloud のバックアップには入れない。会話・差分は保存しない。
public struct BoardCache: Sendable {
    public struct Snapshot: Sendable, Hashable {
        public var board: JSONValue
        public var savedAt: Date
    }

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// 接続先ごとのファイル（Application Support/Boards/<profileId>.json）
    public static func forProfile(_ profileId: String) -> BoardCache {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let safe = profileId.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? String($0) : "_" }.joined()
        return BoardCache(fileURL: base.appendingPathComponent("Boards", isDirectory: true).appendingPathComponent("\(safe.isEmpty ? "default" : safe).json"))
    }

    public func save(_ board: JSONValue, at date: Date = Date()) throws {
        let wrapper: JSONValue = ["version": 1, "savedAt": .number(date.timeIntervalSince1970 * 1000), "board": board]
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(iOS)
        try wrapper.jsonData().write(to: fileURL, options: [.atomic, .completeFileProtection])
        #else
        try wrapper.jsonData().write(to: fileURL, options: [.atomic])
        #endif
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    public func load() -> Snapshot? {
        guard let data = try? Data(contentsOf: fileURL), let v = try? JSONValue(json: data),
              let board = v["board"], board.objectValue != nil else { return nil }
        let ms = v["savedAt"]?.doubleValue ?? 0
        return Snapshot(board: board, savedAt: Date(timeIntervalSince1970: ms / 1000))
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// 付けたファイル保護（テストで確かめる。iOS 以外は nil）
    public func protection() -> FileProtectionType? {
        #if os(iOS)
        return (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.protectionKey] as? FileProtectionType
        #else
        return nil
        #endif
    }
}
