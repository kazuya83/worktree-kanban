import Foundation

// タスクの成果物のギャラリー（PC の src/gallery.js の gallery:list・gallery:read。ADR 0007・0012）。
// 一覧は軽い情報だけで、中身（base64）は1つずつ gallery:read で読む。

/// 成果物の種類（PC の gallery.js の KINDS）
public enum GalleryKind: String, Sendable, Hashable, CaseIterable {
    case image, gif, video, screen
}

/// ギャラリーの1つ（gallery:list の items の1つ）
public struct GalleryItem: Hashable, Sendable, Decodable, Identifiable {
    /// "<カードの id>|<src>|<key>"。gallery:read に渡す
    public var id: String
    public var cardId: String
    public var name: String
    /// リポジトリの中の場所（ファイルのとき）
    public var path: String
    public var kind: GalleryKind
    public var mediaType: String
    /// 作った・変えた時刻（ミリ秒）
    public var at: Double
    /// バイト数（分からなければ nil）
    public var size: Int?

    enum CodingKeys: String, CodingKey { case id, cardId, name, path, kind, mediaType, at, size }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        cardId = c.lenient(String.self, .cardId, default: "")
        name = c.lenient(String.self, .name, default: "")
        path = c.lenient(String.self, .path, default: "")
        // 知らない種類は画像として扱う（版が進んで種類が増えても一覧から落とさない）
        kind = GalleryKind(rawValue: c.lenient(String.self, .kind, default: "")) ?? .image
        mediaType = c.lenient(String.self, .mediaType, default: "")
        at = c.lenient(Double.self, .at, default: 0)
        size = c.lenientOptional(Int.self, .size)
    }
}

/// 1つ分の中身（gallery:read）。大きすぎるもの（PC で 20MB を超えるもの）は中身が無く tooBig
public struct GalleryMedia: Sendable, Hashable {
    public var mediaType: String
    public var kind: GalleryKind
    public var size: Int
    public var data: Data?
    public var tooBig: Bool

    public init?(_ raw: JSONValue) {
        guard raw.objectValue != nil else { return nil }
        mediaType = raw["mediaType"]?.stringValue ?? ""
        kind = GalleryKind(rawValue: raw["kind"]?.stringValue ?? "") ?? .image
        size = raw["size"]?.intValue ?? 0
        tooBig = raw["tooBig"]?.boolValue ?? false
        data = raw["data"]?.stringValue.flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
        if data == nil && !tooBig { return nil }
    }
}

public extension BoardStore {
    /// そのタスクの成果物（新しい順）。PC が一覧を切り詰めたら truncated
    func galleryList(cardId: String) async throws -> (items: [GalleryItem], truncated: Bool) {
        let r = try await perform("gallery:list", .string(cardId))
        let items = (r["items"]?.arrayValue ?? []).compactMap { try? $0.decode(GalleryItem.self) }
            .filter { $0.cardId.isEmpty || $0.cardId == cardId }
            .sorted { $0.at > $1.at }
        return (items, r["truncated"]?.boolValue ?? false)
    }

    /// 1つ分の中身を読む（保存はしない。画面が持つだけ）
    func galleryRead(id: String) async throws -> GalleryMedia {
        let r = try await perform("gallery:read", .string(id))
        guard let m = GalleryMedia(r) else {
            throw TransportError.remote(CoreText.pick(ja: "成果物を読めませんでした", en: "Could not read the file"))
        }
        return m
    }
}
