import XCTest
@testable import KanbanCore

final class BoardRulesTests: XCTestCase {
    static var shared: BoardRules?

    func rules() throws -> BoardRules {
        if let r = Self.shared { return r }
        let r = try BoardRules(scriptsDirectory: try boardRulesDirectory())
        Self.shared = r
        return r
    }

    override func tearDown() {
        _ = try? Self.shared?.setLanguage("ja")
        super.tearDown()
    }

    /// 列の振り分けが、PC 版と同じ JS を Node で動かした結果（board-golden.json）と一致する
    func testColumnsMatchNodeResults() throws {
        let problems = try BoardRulesConformance.mismatches(rules: try rules(), casesJSON: try fixture("board-cases.json"), goldenJSON: try fixture("board-golden.json"))
        XCTAssertEqual(problems, [])
        let cases = try JSONValue(json: try fixture("board-cases.json")).arrayValue ?? []
        XCTAssertGreaterThanOrEqual(cases.count, 6)
    }

    func testTypedLayout() throws {
        let r = try rules()
        try r.setLanguage("ja")
        let cards: JSONValue = [
            ["id": "a", "status": "todo", "title": "A", "createdAt": 1],
            ["id": "b", "status": "running", "permissions": [["id": "p", "toolName": "Bash"]], "createdAt": 2],
            ["id": "c", "status": "review", "createdAt": 3],
            ["id": "d", "status": "done", "mergedInto": ["main"], "createdAt": 4],
            ["id": "chat", "status": "review", "kind": "chat"],
        ]
        let layout = try r.layout(cards: cards, config: nil)
        XCTAssertEqual(layout.columns.map(\.key), ["todo", "running", "review", "done"])
        XCTAssertEqual(layout.columns.map(\.label), ["Todo", "実行中", "レビュー", "完了"])
        XCTAssertEqual(layout.columns[1].cards.map(\.id), ["b"])
        XCTAssertFalse(layout.columns.flatMap(\.cards).contains { $0.id == "chat" })
        XCTAssertEqual(layout.cards["b"]?.badge.kind, "waiting")
        XCTAssertEqual(layout.cards["b"]?.badge.text, "承認待ち")
        XCTAssertEqual(layout.cards["b"]?.needsYou, true)
        XCTAssertEqual(layout.cards["b"]?.composer, .btw)
        XCTAssertEqual(layout.cards["c"]?.composer, .send)
        XCTAssertEqual(layout.cards["a"]?.moves, ["running"])
        XCTAssertEqual(layout.cards["c"]?.moves, ["done"])
        let places = try r.places(cards: cards, config: nil)
        XCTAssertEqual(places["d"]??.col, "done")

        try r.setLanguage("en")
        XCTAssertEqual(try r.layout(cards: cards, config: nil).cards["b"]?.badge.text, "Waiting for approval")
        XCTAssertEqual(try r.tr("実行中"), "Running")
        XCTAssertEqual(try r.stageLabel("review"), "Review")
        XCTAssertEqual(try r.language(), "en")
    }

    func testDiffParsing() throws {
        let r = try rules()
        let files = try r.parseDiff(DemoSeed.sampleDiff + "diff --git \"a/\\346\\227\\245.txt\" \"b/\\346\\227\\245.txt\"\n--- \"a/\\346\\227\\245.txt\"\n+++ \"b/\\346\\227\\245.txt\"\n@@ -1 +1 @@\n-a\n+b\n")
        // フォルダの順（src/ → test/ → 一番上のファイル）
        XCTAssertEqual(files.map(\.path), ["src/theme/colors.ts", "test/colors.test.ts", "日.txt"])
        let colors = files[0]
        XCTAssertEqual(colors.add, 2)
        XCTAssertEqual(colors.del, 2)
        XCTAssertEqual(colors.hunks.first?.lines.first?.type, "ctx")
        // 消した行と足した行は、左右の組になる
        let pair = try XCTUnwrap(colors.hunks.first?.rows.first { $0.left?.type == "del" })
        XCTAssertEqual(pair.right?.type, "add")
        XCTAssertEqual(files[1].add, 6)
    }

    func testChatItems() throws {
        let r = try rules()
        let logs: [JSONValue] = [
            ["kind": "user", "text": "直して"],
            ["kind": "text", "text": "見ます", "agent": "claude"],
            ["kind": "tool", "text": "Edit  src/a.ts"],
            ["kind": "tool_result", "text": "ok"],
            ["kind": "text", "text": "直しました"],
        ]
        let chat = try r.chatItems(logs: logs, defaultAgent: "claude", mode: .chat)
        XCTAssertEqual(chat.compactMap { $0["type"]?.stringValue }, ["user", "assistant", "assistant"])
        let log = try r.chatItems(logs: logs, defaultAgent: "claude", mode: .log)
        XCTAssertEqual(log.compactMap { $0["type"]?.stringValue }, ["user", "assistant", "tool", "assistant"])
        XCTAssertEqual(log[2]["result"]?["text"], "ok")
        let split = try r.splitTool("Edit  src/a.ts")
        XCTAssertEqual(split.name, "Edit")
        XCTAssertEqual(split.args, "src/a.ts")
    }

    func testAgentChoicesAndSpecMessage() throws {
        let r = try rules()
        try r.setLanguage("ja")
        let choices = try r.agentChoices(settings: ["enabledAgents": ["claude", "codex"], "defaultAgent": "codex"])
        XCTAssertEqual(choices.groups.first?.options.map(\.value), ["claude", "codex"])
        XCTAssertEqual(choices.value, "codex")
        let msg = try r.specAnswerMessage(questions: [Question(question: "何件？")], answers: ["何件？": "20"], note: "")
        XCTAssertTrue(msg.contains("1. 何件？"))
        XCTAssertTrue(msg.contains("→ 20"))
    }

    func testMissingScriptsAreReported() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString)")
        XCTAssertThrowsError(try BoardRules(scriptsDirectory: dir)) { e in
            XCTAssertEqual(e as? BoardRules.RulesError, .missingScript("i18n.js"))
        }
    }
}
