import Foundation

/// デモの最初のボード（承認・質問・計画・仕様の確認・レビュー待ち・完了・未着手が1つずつそろうように作る）
struct DemoSeed {
    let cards: [JSONValue]
    let logs: [String: [JSONValue]]
    let diffs: [String: String]
    let notifications: [JSONValue]

    init(ja: Bool, repos: [String], now: Double) {
        func L(_ j: String, _ e: String) -> String { ja ? j : e }
        let shop = repos[0]
        let blog = repos[1]
        let min = 60_000.0
        func t(_ minutesAgo: Double) -> JSONValue { .number(now - minutesAgo * min) }

        var cards: [JSONValue] = []
        var logs: [String: [JSONValue]] = [:]
        var diffs: [String: String] = [:]

        // 1. 承認待ち（実行中）
        cards.append([
            "id": "demo-login", "title": .string(L("ログイン画面の入力チェックを直す", "Fix validation on the login screen")),
            "prompt": .string(L("メールアドレスが空でもログインボタンが押せてしまう。直して、テストも足して。", "The login button works even with an empty email. Fix it and add tests.")),
            "status": "running", "agent": "claude", "repoPath": .string(shop), "branch": "agent/demo-login", "baseBranch": "main",
            "createdAt": t(40), "startedAt": t(38),
            "permissions": [[
                "id": "perm-1", "toolName": "Bash", "summary": "npm test -- login",
                "detail": "{\"command\":\"npm test -- login\",\"description\":\"Run the login tests\"}", "detailCut": false, "at": t(2),
            ]],
        ])
        logs["demo-login"] = [
            ["kind": "user", "text": .string(L("メールアドレスが空でもログインボタンが押せてしまう。直して、テストも足して。", "The login button works even with an empty email. Fix it and add tests.")), "t": t(38)],
            ["kind": "text", "text": .string(L("入力チェックの処理を確認します。", "Let me look at the validation code.")), "agent": "claude", "t": t(37)],
            ["kind": "tool", "text": "Read  src/screens/Login.tsx", "agent": "claude", "t": t(37)],
            ["kind": "tool_result", "text": "export function Login() { … }", "t": t(37)],
            ["kind": "tool", "text": "Edit  src/screens/Login.tsx", "agent": "claude", "t": t(30)],
            ["kind": "tool_result", "text": "ok", "t": t(30)],
            ["kind": "text", "text": .string(L("空のときはボタンを押せないようにしました。テストを動かします。", "The button is now disabled when the field is empty. Running the tests.")), "agent": "claude", "t": t(3)],
        ]

        // 2. 質問（実行中）
        cards.append([
            "id": "demo-readme", "title": .string(L("README に使い方を書く", "Write usage docs in the README")),
            "prompt": .string(L("README に、インストールと使い方を書いて。", "Add installation and usage to the README.")),
            "status": "running", "agent": "codex", "repoPath": .string(shop), "branch": "agent/demo-readme", "baseBranch": "main",
            "createdAt": t(30), "startedAt": t(29),
            "questions": [[
                "id": "q-1", "at": t(5),
                "questions": [[
                    "question": .string(L("README は何語で書きますか？", "Which language should the README use?")), "header": .string(L("言語", "Language")), "multiSelect": false,
                    "options": [
                        ["label": .string(L("日本語", "Japanese")), "description": .string(L("今の README に合わせる", "Match the current README"))],
                        ["label": .string(L("英語", "English")), "description": .string(L("海外の人にも読んでもらう", "Reach people abroad"))],
                    ],
                ]],
            ]],
        ])
        logs["demo-readme"] = [
            ["kind": "user", "text": .string(L("README に、インストールと使い方を書いて。", "Add installation and usage to the README.")), "t": t(29)],
            ["kind": "text", "text": .string(L("今の README を読みました。書く前に1つ確かめさせてください。", "I read the current README. One question before I write.")), "agent": "codex", "t": t(5)],
        ]

        // 3. 計画の確認（レビュー待ち）
        let plan = L("## 計画\n1. Webhook の受け口を `/api/webhooks/pay` にまとめる\n2. 署名を確かめる処理を足す\n3. 同じイベントを2回受けても1回だけ処理する\n4. テストを足す",
                     "## Plan\n1. Move the webhook endpoint to `/api/webhooks/pay`\n2. Verify the signature\n3. Process each event only once\n4. Add tests")
        cards.append([
            "id": "demo-webhook", "title": .string(L("決済の Webhook を作り直す", "Rebuild the payment webhook")),
            "prompt": .string(L("決済の Webhook が二重に処理されることがある。作り直して。", "The payment webhook sometimes runs twice. Rebuild it.")),
            "status": "review", "agent": "claude", "repoPath": .string(shop), "branch": "agent/demo-webhook", "baseBranch": "main",
            "createdAt": t(25), "startedAt": t(24), "finishedAt": t(10),
            "planGate": ["state": "pending", "text": .string(plan), "reason": .string(L("お金に関わる変更のため", "It touches payments")), "round": 0],
        ])
        logs["demo-webhook"] = [
            ["kind": "user", "text": .string(L("決済の Webhook が二重に処理されることがある。作り直して。", "The payment webhook sometimes runs twice. Rebuild it.")), "t": t(24)],
            ["kind": "text", "text": .string(plan), "agent": "claude", "t": t(10)],
        ]

        // 4. レビュー待ち（差分あり）
        cards.append([
            "id": "demo-dark", "title": .string(L("ダークモードの色を整える", "Tidy up dark mode colors")),
            "prompt": .string(L("ダークモードでボタンの文字が読みにくい。", "Button text is hard to read in dark mode.")),
            "status": "review", "agent": "claude", "repoPath": .string(shop), "branch": "agent/demo-dark", "baseBranch": "main",
            "createdAt": t(120), "startedAt": t(118), "finishedAt": t(90), "costUsd": 0.42,
        ])
        logs["demo-dark"] = [
            ["kind": "user", "text": .string(L("ダークモードでボタンの文字が読みにくい。", "Button text is hard to read in dark mode.")), "t": t(118)],
            ["kind": "tool", "text": "Edit  src/theme/colors.ts", "agent": "claude", "t": t(100)],
            ["kind": "tool_result", "text": "ok", "t": t(100)],
            ["kind": "text", "text": .string(L("ボタンの文字の色を、背景との差が 4.5:1 以上になるように変えました。", "Changed the button text color so the contrast is at least 4.5:1.")), "agent": "claude", "t": t(90)],
        ]
        diffs["demo-dark"] = DemoSeed.sampleDiff

        // 5. 仕様の確認（レビュー待ち）
        cards.append([
            "id": "demo-api", "title": .string(L("注文 API の仕様を決める", "Decide the order API spec")),
            "prompt": .string(L("注文の一覧を返す API を作りたい。", "I want an API that lists orders.")),
            "status": "review", "agent": "claude", "repoPath": .string(shop), "createdAt": t(15), "startedAt": t(14), "finishedAt": t(8),
            "specState": "pending",
            "specQuestions": [
                ["question": .string(L("1ページに何件返しますか？", "How many items per page?")), "options": [["label": "20"], ["label": "50"]]],
                ["question": .string(L("キャンセルした注文も含めますか？", "Include cancelled orders?")), "options": [["label": .string(L("含める", "Yes"))], ["label": .string(L("含めない", "No"))]]],
            ],
        ])
        logs["demo-api"] = [
            ["kind": "user", "text": .string(L("注文の一覧を返す API を作りたい。", "I want an API that lists orders.")), "t": t(14)],
            ["kind": "text", "text": .string(L("作る前に、仕様を2つ確かめさせてください。", "Two questions about the spec before I start.")), "agent": "claude", "t": t(8)],
        ]

        // 6. 未着手
        cards.append([
            "id": "demo-search", "title": .string(L("商品検索を速くする", "Speed up product search")),
            "prompt": .string(L("商品検索が遅い。索引を見直して。", "Product search is slow. Review the indexes.")),
            "status": "todo", "agent": "claude", "repoPath": .string(shop), "createdAt": t(5),
        ])
        logs["demo-search"] = []

        // 7. 完了（マージ済み）
        cards.append([
            "id": "demo-logs", "title": .string(L("ログの保存先を変える", "Change where logs are stored")),
            "status": "done", "agent": "claude", "repoPath": .string(shop), "createdAt": t(600), "startedAt": t(590), "finishedAt": t(500),
            "mergedInto": ["main"],
        ])
        logs["demo-logs"] = [["kind": "text", "text": .string(L("ログを logs/ に書くようにしました。", "Logs now go to logs/.")), "agent": "claude", "t": t(500)]]

        // 8. 別のリポジトリの承認（あなた待ちは全リポジトリから集める）
        cards.append([
            "id": "demo-blog", "title": .string(L("記事の一覧にタグを出す", "Show tags on the post list")),
            "status": "running", "agent": "claude", "repoPath": .string(blog), "createdAt": t(20), "startedAt": t(19),
            "permissions": [[
                "id": "perm-2", "toolName": "Write", "summary": "src/components/TagList.tsx",
                "detail": "{\"file_path\":\"src/components/TagList.tsx\"}", "detailCut": false, "at": t(1),
            ]],
        ])
        logs["demo-blog"] = []

        self.cards = cards
        self.logs = logs
        self.diffs = diffs
        notifications = [
            ["id": "demo-n-a", "t": t(90), "repoPath": .string(shop), "cardId": "demo-dark", "cardTitle": .string(L("ダークモードの色を整える", "Tidy up dark mode colors")),
             "kind": "review", "title": .string(L("レビュー待ちになりました", "Ready for review")), "body": "", "read": false],
            ["id": "demo-n-b", "t": t(500), "repoPath": .string(shop), "cardId": "demo-logs", "cardTitle": .string(L("ログの保存先を変える", "Change where logs are stored")),
             "kind": "merged", "title": .string(L("マージしました", "Merged")), "body": "main", "read": true],
        ]
    }

    static let sampleDiff = """
    diff --git a/src/theme/colors.ts b/src/theme/colors.ts
    index 3b18e51..a9c4f20 100644
    --- a/src/theme/colors.ts
    +++ b/src/theme/colors.ts
    @@ -10,9 +10,9 @@ export const dark = {
       background: '#121212',
       surface: '#1e1e1e',
    -  buttonText: '#777777',
    -  buttonBackground: '#2a2a2a',
    +  buttonText: '#f5f5f5',
    +  buttonBackground: '#3a3a3a',
       border: '#333333',
     };
    diff --git a/test/colors.test.ts b/test/colors.test.ts
    new file mode 100644
    index 0000000..5d1e2c3
    --- /dev/null
    +++ b/test/colors.test.ts
    @@ -0,0 +1,6 @@
    +import { dark } from '../src/theme/colors';
    +import { contrast } from './helpers';
    +
    +test('button text is readable in dark mode', () => {
    +  expect(contrast(dark.buttonText, dark.buttonBackground)).toBeGreaterThanOrEqual(4.5);
    +});

    """
}
