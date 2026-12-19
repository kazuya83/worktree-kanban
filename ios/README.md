# Worktree Kanban for iOS

PC 版の「RC設定」でつなぐクライアントの1台として、iPhone からボードを見て、承認・質問・計画に答えるアプリです（SwiftUI、iOS 17 以上）。
設計は docs/adr/0008 を見てください。

## 中身

| 場所 | 役割 |
| --- | --- |
| `KanbanCore/` | 土台の Swift Package。JSON の読み方（`JSONValue`・`Card`・`Board`）、通信の形（`BoardTransport`・`BoardEvent`・`RemoteWire`）、ボードの状態と再接続（`BoardStore`）、デモ（`DemoTransport`）、PC 版の JS を動かす `BoardRules` |
| `App/` | アプリ本体と、アプリに同梱した JS を確かめるテスト |
| `project.yml` | XcodeGen の設定（`.xcodeproj` はコミットしない） |
| `scripts/copy-board-rules.sh` | ビルドのたびに、PC 版の JS をリポジトリからアプリの `BoardRules/` にコピーする |
| `scripts/board-rules-golden.js` | 列の振り分けの「Node での答え」を作る（iOS のテストがこれとくらべる） |
| `scripts/make-board-cases.js` | そのくらべる入力を作る |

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

`renderer/board-columns.js`・`mobile/assets/board-model.js` などを変えたら、Node での答えを作り直してからテストを流します。

```sh
node ios/scripts/board-rules-golden.js           # 答えを書き直す
node ios/scripts/board-rules-golden.js --check   # 古くなっていないかだけ確かめる
```

列の振り分けなどの決まりは、iOS 側に複製しません。PC 版の JS を直せば、次のビルドで iOS にもそのまま入ります。
