# iOS アプリの列の振り分けは同梱した PC 版の JS を JavaScriptCore で動かし、通信は1回の接続ごとに作り直す BoardTransport にそろえる

- 日付: 2026-12-19
- タスク: iOS 土台（KanbanCore）

## 背景
iOS アプリ（`ios/`）を作るにあたり、画面・SSH 接続より先に、共通の土台（JSON の読み方・通信の形・ボードの状態・再接続・デモ・列の振り分け）を決める必要があった。列の振り分けとバッジは、列の設定（`.worktree-kanban/board.json`）しだいで変わり、Swift で書き直すと PC 版とずれていく。

## 決めたこと
- 土台は Swift Package の `ios/KanbanCore` に置く。アプリは XcodeGen の `ios/project.yml` から作り、`.xcodeproj` はコミットしない（並行して進むサブタスクの衝突を避けるため）。
- 列の振り分け・バッジ・会話の並べ方・差分の読み方は、`renderer/i18n.js`・`renderer/board-columns.js`・`renderer/diff-parse.js`・`mobile/assets/board-model.js`・`mobile/assets/chat-model.js`（と英語などの `renderer/locales/*.js`）を、ビルドのたびに `ios/scripts/copy-board-rules.sh` でアプリの `BoardRules/` にコピーし、JavaScriptCore で呼ぶ。Swift とは JSON の文字列でやり取りし、つなぎは `KanbanCore/Resources/bridge.js` だけに書く。
- PC 版と一致することは、`ios/scripts/board-rules-golden.js` が Node で同じ `bridge.js` を動かして作った答え（`Fixtures/board-golden.json`）と、JavaScriptCore での結果をくらべて確かめる。
- 通信は `BoardTransport`（connect・invoke・events・close）にそろえ、1つの値は1回の接続にだけ使う。切れたら `BoardStore` が作り直す。行の分け方と id での対応付けは `RemoteWire`（`LineSplitter`・`PendingReplies`）にまとめ、SSH でも使う。
- `BoardStore`（actor）は、つなぐたびに auth → `board:get`、開いているタスクがあれば `card:logs` を読む。待ち時間は 0・2・5・10・20・30 秒（以後 30 秒）、回線が変わったら待たずに試す。`BAD_TOKEN` なら自動の再接続をやめてペアリングに戻す。返事の前に切れた操作は再送せず、`StoreError.outcomeUnknown` を返してつなぎ直し、ボードを読み直す。
- 最後のボードは接続先ごとのファイルに、ファイル保護（`.completeFileProtection`）をかけ、バックアップから外して保存する。会話と差分は保存しない。
- デモ（`DemoTransport`・`DemoHost`）は、承認・質問・計画・仕様の確認・レビュー待ち・完了・未着手と、別のリポジトリの承認を1つずつ持つ。状態は `DemoHost` が持ち、つなぎ直しても続く。

## 選ばなかった案とその理由
- 列の振り分けを Swift で書き直す: 設定の条件（needsYou・pr・ci・agents・titleIncludes など）や手で動かした置き場所の扱いが PC 版とずれていく。
- JS をリポジトリから `ios/` へ手でコピーしてコミットする: 直し忘れが起きる。ビルドのたびのコピーなら、PC 版を直せば iOS にもそのまま効く。
- SwiftPM のビルドプラグインでコピーする: パッケージの外のファイルを読む・出力を資源にする仕組みが込み入る。アプリのビルドの段階で1つのシェルでコピーするほうが簡単。
- 1つの通信の値を、つなぎ直しても使い回す: イベントの流れ（AsyncStream）が1回しか終われず、古い接続の返事が混ざる。

## 影響
- `renderer/board-columns.js`・`mobile/assets/board-model.js` などを変えたら、`node ios/scripts/board-rules-golden.js` で答えを作り直し、iOS のテストを流す（`--check` で古いかだけを確かめられる）。
- これらの JS には DOM や Node のモジュールを持ち込まない（JavaScriptCore で読めなくなる）。`TextEncoder`・`TextDecoder` は `bridge.js` が足している。
- このマシンでは CoreSimulator が Xcode 27.3 より古く、シミュレーターでのテストの実行はまだ確かめていない（ビルドとテストのビルドは通る。テストは macOS の `swift test` で通る）。
