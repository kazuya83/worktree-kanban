# Worktree Kanban for iOS

PC 版の「RC設定」でつなぐクライアントの1台として、iPhone からボードを見て、承認・質問・計画に答えるアプリです（SwiftUI、iOS 17 以上）。
設計は docs/adr/0008 を見てください。

## 中身

| 場所 | 役割 |
| --- | --- |
| `KanbanCore/` | 土台の Swift Package。JSON の読み方（`JSONValue`・`Card`・`Board`）、通信の形（`BoardTransport`・`BoardEvent`・`RemoteWire`）、ボードの状態と再接続（`BoardStore`）、デモ（`DemoTransport`）、PC 版の JS を動かす `BoardRules` |
| `App/Sources/` | 画面（SwiftUI）。`Model/AppModel.swift` が BoardStore から届くボードを持ち、操作は BoardTransport を通して送る。通信の方式は `ConnectionBackend` で切り替え、画面は知らない |
| `App/Resources/` | 画面の文言の String Catalog（`Localizable.xcstrings`・`InfoPlist.xcstrings`。日本語が元で、英語の訳を持つ） |
| `App/Tests/` | 画面の状態（デモでの操作・Face ID・切れている間）、文言の訳、アプリに同梱した JS のテスト |
| `project.yml` | XcodeGen の設定（`.xcodeproj` はコミットしない） |
| `scripts/copy-board-rules.sh` | ビルドのたびに、PC 版の JS をリポジトリからアプリの `BoardRules/` にコピーする |
| `scripts/board-rules-golden.js` | 列の振り分けの「Node での答え」を作る（iOS のテストがこれとくらべる） |
| `scripts/make-board-cases.js` | そのくらべる入力を作る |
| `scripts/sim-test.sh` | `xcodebuild test` がシミュレーターを使えないマシンで、アプリのテストをシミュレーターのアプリに差し込んで動かす |

## ビルドとテスト

```sh
cd ios
xcodegen generate                       # WorktreeKanban.xcodeproj を作る
(cd KanbanCore && swift test)           # 土台のテスト（macOS で動く）
xcodebuild build-for-testing -project WorktreeKanban.xcodeproj -scheme WorktreeKanban \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project WorktreeKanban.xcodeproj -scheme WorktreeKanban \
  -destination 'platform=iOS Simulator,name=iPhone 17'   # シミュレーターで動かす
```

CoreSimulator が Xcode より古いマシンでは、`xcodebuild test` がシミュレーターを使えません（「CoreSimulator is out of date」）。そのときは `build-for-testing` のあと、次で動かします。

```sh
scripts/sim-test.sh <シミュレーターの UDID>
```

## 画面

タブは「あなた待ち」（起動したら最初に出す）・「ボード」・「通知」・「設定」の4つです。タスクを開くと、会話・差分・概要と、下に入力欄が出ます。

- マージ・PR の作成・「常に許可」は、確認画面のあと Face ID（使えなければパスコード）で確かめてから送ります。起動時と前面に戻ったときの Face ID は、初期値でオンです
- 切れている間は、最後のボードに「最終更新 12:34」を付けて出し、操作のボタンは押せません。アプリ切り替え画面ではボードを隠します
- リポジトリの切り替え（`repo:switchTab`）は PC の画面にも効くので、切り替える前に確かめます。「あなた待ち」は切り替えずに全リポジトリに答えられます

画面に文言を足したら、`App/Resources/Localizable.xcstrings` に英語の訳を足します（キーは日本語の文言。`\(…)` は `%@`）。`npm test` の `test/ios-strings.test.js` と、アプリの `LocalizationTests` が、訳の抜けを見つけます。

デバッグ版は、起動の引数で画面を決めて開けます（スクリーンショット用。製品の版では効きません）。

```sh
xcrun simctl launch <UDID> dev.agentkanban.ios -WKDemo YES -WKNoLock YES -WKOpenCard demo-dark -WKDetailMode diff
#   -WKTab board|notifications|settings  -WKSheet merge|pr|newTask  -WKOffline YES（切れた様子）
#   英語: -AppleLanguages '("en")' -AppleLocale en_US
```

`renderer/board-columns.js`・`mobile/assets/board-model.js` などを変えたら、Node での答えを作り直してからテストを流します。

```sh
node ios/scripts/board-rules-golden.js           # 答えを書き直す
node ios/scripts/board-rules-golden.js --check   # 古くなっていないかだけ確かめる
```

列の振り分けなどの決まりは、iOS 側に複製しません。PC 版の JS を直せば、次のビルドで iOS にもそのまま入ります。
