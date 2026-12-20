# iOS アプリは「スマホから使う」の QR コードを読み取り、Cloudflare 経由の /api/v1 にもつなぎ、使えない操作はホストの一覧で隠す

- 日付: 2026-12-20
- タスク: iOS アプリ（スマホアプリから QR を読み込む導線）

## 背景
PC の「スマホから使う」は、スマホのブラウザ向けに QR コード（`https://<トンネル>/#pair=<8文字のコード>`）を出している。持ち主から「スマホアプリからこの QR を読み込む導線が欲しい」と頼まれた。iOS アプリは SSH の入口（RC のホスト、`127.0.0.1:17831`）にしかつなげず（ADR 0010）、この QR は SSH ではなく Cloudflare Tunnel 経由のスマホ用 API（`src/mobile-server.js` の `/api/v1`）のもの。設計書では、Cloudflare 経由は「通信の部品を差し替えられる形にしておき、後から足す」としていた。

## 決めたこと
- KanbanCore に `HTTPTransport`（`BoardTransport` を守る）を足し、`/api/v1/pair`・`/api/v1/session`・`/api/v1/invoke`・`/api/v1/poll` で話す。PC 側のコードは変えない。
  - イベントは待ち受け型のポーリング（`/api/v1/poll`）で受ける。Quick Tunnel は SSE の本文を通さず、Web 版も届かなければポーリングに切り替えているため、初めからポーリングにする。取りこぼし（`reset`）があれば `board:get` を読み直して届ける。切れたらイベントを終え、つなぎ直しは `BoardStore` に任せる（SSH と同じ）。
  - 401 は `badToken`（ペアリングに戻す）、ホストが断った操作は `remote`（ホストの言葉）、返事の前に切れたら `connectionLost`（再送しない）。トークンは Keychain（Vault）に置く。
- QR コードの読み取りは VisionKit の `DataScannerViewController`（QR だけ）。カメラを使えないとき（シミュレーター・許可なし）は、同じ画面で URL と8文字のコードを入れられる。読み取ったら、接続先（`ConnectionProfile.tunnelURL`）を足してすぐペアリングし、つなげなければ足した接続先を消す。同じ URL の接続先があれば使い回す。トークンが無効になったときの画面（ペアリングし直す）から読み取ると、その接続先の URL を新しいものに替える（Quick Tunnel は PC のアプリを起動し直すたびに URL が変わるため）。
- （ADR 0013 で変更: 今はスマホ用の API でもマージ・PR・完了を受け付ける）Cloudflare 経由では、ホストが `card:merge`・`card:pr`・`card:prDraft`・`card:complete` を受け付けない（スマホ用 API の操作の一覧に無い）。`Session.channels`（`/api/v1/session` の `channels`）を `BoardSnapshot.availableChannels` に持ち、画面は `allows(_:)` で、使えないボタン（マージ・PR・完了）を出さずに「PC で行うか、SSH でつなぐ」と出す。SSH・デモでは一覧が無い（nil）ので全部使える。
- はじめの画面と設定に「QR コードを読み取る」を、SSH の接続（「SSH でつなぐ」）より先に置く。手軽さはこちらが上で、できることの違い（マージ・PR・完了）を同じ画面で説明する。
- 画面の言葉は、PC の画面の名前に合わせて「スマホから使う」と書く（持ち主は「スマホから繋ぐ」と呼んでいたが、PC の画面の見出しは「スマホから使う」）。
- テストは、Node で本物の `MobileServer` を立てる `ios/scripts/mobile-server-harness.js` とつなぐ（ADR 0009 の SSH と同じ考え方）。iOS のシミュレーター向けの組み立てでは `Process` が無いので、この部分は macOS だけで動かす。

## 選ばなかった案とその理由
- PC 側に SSH 用の QR コード（接続先・ユーザー名・ホストの鍵の指紋・6桁のコード）を足し、アプリはそれを読む（設計書の v1.1 の案）: 持ち主が頼んだのは、今 PC に出ている QR を読むこと。SSH の QR は PC 側の変更と公開鍵の登録が要り、「読み取るだけでつながる」にならない。v1.1 の案として残す。
- QR を読んだら Safari（Web 版）を開く: アプリのロック・Face ID・通知の一覧などが使えず、アプリを入れた意味が無い。
- SSE（`/api/v1/events`）を使う: Quick Tunnel では本文が届かず、届くかを数秒待ってからポーリングに切り替える仕組みが要る。ポーリングだけなら作りが小さく、届く速さもホストの待ち（最大 25 秒）の範囲で足りる。
- マージ・PR をボタンだけ出して、押したらエラーを出す: 押してから断られるのは分かりにくい。ホストが返す一覧で、出す前に隠す。

## 影響
- 新しい操作を画面に足すときは、Cloudflare 経由で使えるか（`src/mobile-server.js` の `MOBILE_CHANNELS`）を見て、使えなければ `model.allows(...)` で隠す。
- QR の読み取りには `NSCameraUsageDescription` が要る（日本語と英語の説明を持つ）。App Store に出すときは「App のプライバシー」は変わらない（写真・動画は保存せず、送らない）。
- 実機のカメラでの読み取りと、本物の Cloudflare Tunnel（Quick Tunnel・名前付き）でのつなぎは、人が確かめる。
