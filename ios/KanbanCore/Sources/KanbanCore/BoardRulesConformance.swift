import Foundation

/// 同梱した JS を JavaScriptCore で動かした結果が、PC 版と同じ JS を Node で動かした結果（ios/scripts/board-rules-golden.js が作る
/// board-golden.json）と一致するかをくらべる。KanbanCore のテストと、アプリに同梱したものを確かめるテストの両方から使う
public enum BoardRulesConformance {
    /// 一致しなかったところの説明（全部一致すれば空）
    public static func mismatches(rules: BoardRules, casesJSON: Data, goldenJSON: Data) throws -> [String] {
        let cases = try JSONValue(json: casesJSON).arrayValue ?? []
        let golden = try JSONValue(json: goldenJSON).arrayValue ?? []
        let before = try rules.language()
        defer { _ = try? rules.setLanguage(before) }
        var out: [String] = []
        if cases.isEmpty { out.append("くらべる入力がありません") }
        if cases.count != golden.count {
            out.append("入力 \(cases.count) 件と答え \(golden.count) 件の数が違います。node ios/scripts/board-rules-golden.js で答えを作り直してください")
        }
        for (c, g) in zip(cases, golden) {
            let name = c["name"]?.stringValue ?? "?"
            if g["name"]?.stringValue != name { out.append("\(name): 答えの並びが違います"); continue }
            try rules.setLanguage(c["language"]?.stringValue ?? "ja")
            let cards = c["cards"]?.jsonString() ?? "[]"
            let config = (c["config"]?.isNull ?? true) ? "" : (c["config"]?.jsonString() ?? "")
            let layout = try JSONValue(json: try rules.rawCall("layout", [cards, config]))
            let places = try JSONValue(json: try rules.rawCall("places", [cards, config]))
            if layout != g["layout"] { out.append("\(name): 列・バッジが Node の結果と違います") }
            if places != g["places"] { out.append("\(name): 置き場所が Node の結果と違います") }
        }
        return out
    }
}
