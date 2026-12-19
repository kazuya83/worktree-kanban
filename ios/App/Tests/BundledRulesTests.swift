import XCTest
import KanbanCore

/// アプリに同梱した JS（ビルドのときに copy-board-rules.sh がコピーしたもの）で、BoardRules が動くか
final class BundledRulesTests: XCTestCase {
    func testBundledScriptsAreCopiedFromTheRepository() throws {
        let dir = try XCTUnwrap(Bundle.main.url(forResource: BoardRules.bundleFolder, withExtension: nil), "アプリに BoardRules/ がありません")
        for f in BoardRules.scriptFiles {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(f).path), "\(f) が同梱されていません")
        }
        let locales = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("locales").path)
        XCTAssertTrue(locales.contains("mobile.js"))
    }

    func testBundledRulesLayOutTheDemoBoard() async throws {
        let rules = try BoardRules.bundled()
        let raw = await DemoHost(language: "en", replyDelay: 0).board()
        let board = try XCTUnwrap(Board(raw))
        try rules.setLanguage("en")
        let layout = try rules.layout(board: board)
        XCTAssertEqual(layout.columns.map(\.label), ["Todo", "Running", "Review", "Done"])
        XCTAssertEqual(layout.cards["demo-login"]?.badge.text, "Waiting for approval")
        try rules.setLanguage("ja")
        XCTAssertEqual(try rules.layout(board: board).cards["demo-login"]?.badge.text, "承認待ち")
    }

    /// アプリに同梱した JS の列の振り分けが、PC 版と同じ JS を Node で動かした結果と一致する
    func testBundledRulesMatchNodeResults() throws {
        let bundle = Bundle(for: Self.self)
        let cases = try Data(contentsOf: try XCTUnwrap(bundle.url(forResource: "board-cases", withExtension: "json")))
        let golden = try Data(contentsOf: try XCTUnwrap(bundle.url(forResource: "board-golden", withExtension: "json")))
        XCTAssertEqual(try BoardRulesConformance.mismatches(rules: try BoardRules.bundled(), casesJSON: cases, goldenJSON: golden), [])
    }

    func testLastBoardFileIsProtected() throws {
        // シミュレーターにはファイル保護（Data Protection）が無く、属性が返らない。実機でだけ確かめる
        #if targetEnvironment(simulator)
        let onSimulator = true
        #else
        let onSimulator = false
        #endif
        try XCTSkipIf(onSimulator, "シミュレーターではファイル保護を確かめられません")
        let cache = BoardCache(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("p-\(UUID().uuidString)/b.json"))
        try cache.save(["cards": []])
        XCTAssertEqual(cache.protection(), .complete)
        cache.clear()
    }
}
