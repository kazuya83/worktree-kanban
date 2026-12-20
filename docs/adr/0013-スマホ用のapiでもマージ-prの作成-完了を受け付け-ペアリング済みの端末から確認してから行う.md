# スマホ用の API でもマージ・PR の作成・完了を受け付け、ペアリング済みの端末から確認してから行う

- 日付: 2026-12-20
- タスク: スマホでマージや PR が作れるようにする
- ADR 0011 の「Cloudflare 経由ではマージ・PR・完了を受け付けない」を変える

## 背景
持ち主から「スマホでマージや PR が作れるようにしてほしい」と頼まれた。SSH でつないだ iPhone アプリ（`src/remote.js`）ではもともとできたが、Cloudflare 経由のスマホ用 API（`src/mobile-server.js` の `MOBILE_CHANNELS`）には `card:merge`・`card:pr`・`card:prDraft`・`card:complete` が無かった。そのため、QR コードでつないだ iPhone アプリ（ADR 0011）とスマホのブラウザ版（`mobile/`）では、この4つを使えなかった。持ち主はふだん QR コードでつないでいる。

## 決めたこと
- `MOBILE_CHANNELS` に `card:merge`・`card:pr`・`card:prDraft`・`card:complete` を足す。PC で許可を切り替える設定は足さない。理由は次のとおり。
  - 使えるのは、PC に出た1回だけのコードでペアリングした端末（トークンは 30 日で切れ、PC からいつでも無効にできる）だけ。
  - もっと強い権限のターミナル（`terminal:*`）でさえ、PC で許可すればスマホから使える。
  - マージは git の操作なので、間違えても戻せる。
- タスクの破棄（`card:discard`。worktree とブランチを消して戻せない）・マージの順番待ち・設定の変更は、今までどおり PC だけで行う。
- iPhone アプリは、ホストの一覧（`Session.channels`）に4つが入るので、`allows(...)` でボタンが出る。マージ・PR は、今までどおり確認画面と Face ID を通る。完了は、今までどおり確認画面だけにする（「レビュー」の列へ戻せば続けられ、戻せない操作ではないため。設定の画面と ios/README の「マージ・PR の作成・「常に許可」は Face ID」とも合う）。開いている PR があるタスクには「PR を更新…」を足す（確認と Face ID のあと、`card:pr` に id だけを送って push する）。古い PC のアプリにつないだときだけ、ボタンを出さずに「PC のアプリを新しくするか、SSH でつなぐ」と出す。
- スマホのブラウザ版のタスクの詳細（`mobile/assets/app.js`）に、次のボタンを足す。出すかどうかは `BoardModel.canMerge`・`canCreatePr` で決め、最後の確かめはホストに任せる。
  - 「マージする」: 確認が出る。マージ先はタスクのマージ先（ベースブランチ）。
  - 「PR を作る」: 確認が出る。PR のマージ先は `prBase` か、なければベースブランチ。題名と本文は、PC と同じく PR のテンプレートとルールに従って自動で書く（`card:pr` に本文を渡さないときの動き）。
  - 開いている PR があるときは「PR を更新」にする（追加の修正を push して PR に反映する。PC の「PR を更新…」と同じ `card:pr`）。PR の状態（`prState`）が閉じた・マージ済みなら「PR を作る」にして、新しい PR になることを確認に書く。状態をまだ確かめていないときは、PC と同じく開いているとみなす。
  - マージでコンフリクトしたら、スマホでは解消できないので、PC のアプリで解消するよう知らせる。
  - 送る中身・確認の文・結果の知らせは `mobile/assets/board-model.js`（`mergeRequest`・`prRequest`・`confirmAndSend`）で作り、`test/mobile-view.test.js` で確かめる。
  - 「PR を開く」: PR があるときに出す。
  - 完了は、今までどおり「完了にする」（`card:move` で done へ）を使う。
- push するかは、スマホのブラウザ版では選ばせず、PC のマージで最後に選んだ値（`pushAfterMerge`）を確認に出す。押したら、確認に出した値を `push` に入れ、`rememberPush: false` を付けて送る。確認しているあいだに PC の設定が変わっても、確認した値で行う。
  - ホストは `src/merge-push.js` の `mergePushFor` で決める。`rememberPush: false` のときと `push` を渡さないときは、覚えている値を書き換えず、origin が無ければ push しない。PC・iPhone アプリが選んだ値は、今までどおり次のマージの初期値として覚える。

- 「PR を更新」（スマホのブラウザ版・iPhone アプリ）は `card:pr` に `updateOnly: true` を付けて送る。ホスト（`AgentManager.createPullRequest`）は push の前に PR がまだ開いているかを GitHub に聞き（聞けなければ覚えている状態で決め）、閉じている・マージ済みなら止める。開いていれば push だけして終わり、PR を作る操作（`gh pr create` など）は呼ばない。そのため、状態を取れなかったときや、確かめたあとに PR が閉じられたときも、更新のつもりで新しい PR はできない。PR の状態も、GitHub から取り直すまで変えない。
- 前の PR が閉じている・マージ済みのときの新しい PR も、本文を渡されなければ PR のテンプレートとルールに従って書く（`prDraft`）。今までは `prUrl` が残っていると既定の文面になっていた。
- iPhone アプリのマージでコンフリクトしたら、シートを閉じずに「PC の Worktree Kanban で解消してください」と出す（`MergeOutcome.conflicted`）。

## 選ばなかった案とその理由
- PC に「スマホからのマージ・PR を許可」の設定を足し、既定はオフにする: 持ち主が頼んだのは、スマホでマージや PR を作れるようにすること。既定がオフだと、使う前に PC で設定を探す手間が増える。ペアリング済みの端末に限ることと確認の画面で足りると判断した。
- スマホのブラウザ版にも、PC と同じマージの画面（マージ先の選択・push・worktree を残すか）と PR の画面（題名・本文の編集）を作る: スマホでは、決まった行き先へのマージと自動の文面で足りることが多い。細かく決めたいときは PC か iPhone アプリ（PR の文面を直せる）を使う。
- `card:discard` も足す: 戻せない操作なので、PC だけに残す。

## 影響
- push の決め方は `test/merge-push.test.js` で確かめる（設定のオン・オフ、origin の有無、覚えている値が変わらないこと）。
- `MOBILE_CHANNELS` の数のテスト（`test/mobile-server.test.js`）を 43 にした。iOS のテスト（`HTTPTransportTests`）とテスト用の `ios/scripts/mobile-server-harness.js` は、マージ・PR が通り、`card:discard` が断られることを確かめる。
- Cloudflare の Quick Tunnel は、返事までにおよそ 100 秒より長くかかると切ることがある。PR の文面をエージェントに書いてもらうと時間がかかり、スマホにはエラーが出ても PC では PR ができていることがある。そのときは、ボードの更新で PR のリンクが出る。
- 新しくスマホに操作を足すときも、戻せない操作（破棄など）は PC だけに残す。
