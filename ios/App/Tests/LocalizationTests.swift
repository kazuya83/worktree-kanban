import XCTest

/// 画面の文言が、日本語と英語でそろっているか（String Catalog）
final class LocalizationTests: XCTestCase {
    /// テストはアプリの中で動く（TEST_HOST）ので、main がアプリ
    private var app: Bundle { .main }

    private func table(_ lang: String, _ name: String) throws -> [String: String] {
        let dir = try XCTUnwrap(app.url(forResource: lang, withExtension: "lproj"), "\(lang).lproj がありません")
        let url = dir.appendingPathComponent("\(name).strings")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
    }

    /// 画面のソースにある日本語の文言（コメントは除く。\(…) は %@ にする）
    static func sourceStrings() throws -> Set<String> {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var out = Set<String>()
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty, "画面のソースが見つかりません: \(sources.path)")
        for f in files {
            for s in literals(try String(contentsOf: f, encoding: .utf8)) where s.unicodeScalars.contains(where: isJapanese) {
                out.insert(s)
            }
        }
        return out
    }

    static func isJapanese(_ u: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(u.value) || (0x3400...0x9FFF).contains(u.value)
    }

    /// Swift のソースから文字列リテラルを取り出す（ios/scripts と node のテストと同じ読み方）
    static func literals(_ src: String) -> [String] {
        let c = Array(src)
        var i = 0
        var out: [String] = []
        func at(_ k: Int, _ s: String) -> Bool {
            let a = Array(s)
            guard k + a.count <= c.count else { return false }
            return Array(c[k..<(k + a.count)]) == a
        }
        while i < c.count {
            if at(i, "//") { while i < c.count && c[i] != "\n" { i += 1 }; continue }
            if at(i, "/*") { i += 2; while i < c.count && !at(i, "*/") { i += 1 }; i += 2; continue }
            if at(i, "\"\"\"") { i += 3; while i < c.count && !at(i, "\"\"\"") { i += 1 }; i += 3; continue }
            if c[i] == "\"" {
                i += 1
                var buf = ""
                while i < c.count && c[i] != "\"" {
                    if c[i] == "\\" && i + 1 < c.count && c[i + 1] == "(" {
                        var depth = 1
                        i += 2
                        while i < c.count && depth > 0 {
                            if c[i] == "(" { depth += 1 } else if c[i] == ")" { depth -= 1 } else if c[i] == "\"" {
                                i += 1
                                while i < c.count && c[i] != "\"" { i += c[i] == "\\" ? 2 : 1 }
                            }
                            i += 1
                        }
                        buf += "%@"
                        continue
                    }
                    if c[i] == "\\" && i + 1 < c.count {
                        switch c[i + 1] {
                        case "n": buf += "\n"
                        case "t": buf += "\t"
                        default: buf.append(c[i + 1])
                        }
                        i += 2
                        continue
                    }
                    buf.append(c[i])
                    i += 1
                }
                out.append(buf)
                i += 1
                continue
            }
            i += 1
        }
        return out
    }

    func testEveryScreenStringHasAnEnglishTranslation() throws {
        let en = try table("en", "Localizable")
        let keys = try Self.sourceStrings()
        XCTAssertGreaterThan(keys.count, 100)
        let missing = keys.filter { (en[$0] ?? "").isEmpty }.sorted()
        XCTAssertEqual(missing, [], "英語の訳がない文言")
        // 英語の訳に日本語が残っていない
        let untranslated = keys.filter { en[$0]?.unicodeScalars.contains(where: Self.isJapanese) == true }.sorted()
        XCTAssertEqual(untranslated, [], "英語の訳が日本語のまま")
    }

    func testPlaceholdersMatchBetweenLanguages() throws {
        let en = try table("en", "Localizable")
        for (key, value) in en {
            let k = key.components(separatedBy: "%").count
            let v = value.components(separatedBy: "%").count
            XCTAssertEqual(k, v, "埋め込みの数が違う: \(key) → \(value)")
        }
    }

    func testInfoPlistStringsAreLocalized() throws {
        for lang in ["ja", "en"] {
            let t = try table(lang, "InfoPlist")
            for key in ["NSFaceIDUsageDescription", "NSLocalNetworkUsageDescription", "CFBundleDisplayName"] {
                XCTAssertFalse((t[key] ?? "").isEmpty, "\(lang): \(key)")
            }
        }
        XCTAssertFalse(try table("en", "InfoPlist")["NSFaceIDUsageDescription"]!.unicodeScalars.contains(where: Self.isJapanese))
    }
}
