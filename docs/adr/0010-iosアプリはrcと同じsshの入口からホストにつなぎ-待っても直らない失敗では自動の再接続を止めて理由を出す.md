# iOS アプリは RC と同じ SSH の入口からホストにつなぎ、待っても直らない失敗では自動の再接続を止めて理由を出す

- 日付: 2026-12-20
- タスク: つないで仕上げ・文書（iOS アプリ）

## 背景
iOS アプリの土台（ADR 0008）・SSH 接続（ADR 0009）・画面は別々に作られ、画面はデモ（DemoTransport）でしか動いていなかった。最後に SSH を画面につなぎ、初めての接続の流れ・再接続・人の手が要る失敗の見せ方・プライバシーの説明を決める必要があった。

## 決めたこと
- iOS アプリは、別の PC からの RC と同じ入口（SSH で入り、ホストの `127.0.0.1:17831` の遠隔操作につなぐ）を使う。PC 側のコードは変えない。プッシュ通知・QR コード・Cloudflare 経由は v1.1 以降に回す。
- 列の振り分け・会話・差分の読み方は、ADR 0008 のとおり PC 版の JS を JavaScriptCore で使い回す（Swift で書き直さない）。
- 本番の通信は `AppBackend`（`App/Sources/Model/SSHBackend.swift`）で作る。デモは `DemoTransport`、接続先は `SSHTransport.factory(endpoint:vault:confirmHostKey:)`。SSH の鍵はつなぐたびに Vault から読み、無ければ `noClientKey` で失敗する（接続先を足したあとに鍵を作っても、そのまま使える）。
- 初めての接続は1枚のシートにまとめる: 1. 鍵を作り `.pub` を共有 → 2. 接続先・ポート・ユーザー名 → 3. 6桁のコード →「つなぐ」→ ホストの鍵の指紋の確認。鍵を作るまで「つなぐ」は押せない。失敗はシートの中に出す（シートの上には全体のアラートが出ないため）。つなげないまま閉じたら、足した接続先は消す。接続先もデモもないときは、はじめの画面（PC につなぐ・デモで試す）を出す。
- ホストの鍵の指紋は `HostKeyPrompt` が聞く。人がペアリングしている間（`AppModel.pair` の中）だけ聞き、自動の再接続では聞かずに断る（ADR 0009 の「初回だけ人に確かめる」を、同じ factory のまま守る）。確認の文には、鍵の種類に合わせて PC で指紋を出すコマンド（`ssh-keygen -lf /etc/ssh/ssh_host_*_key.pub`）を出す。
- KanbanCore に `UserActionRequiredError` と `ConnectionState.stopped(message:)` を足した。`requiresUserAction` が true の失敗（公開鍵が未登録・ホストの鍵が違う・指紋を断った・鍵が無い・鍵が読めない）では、`BoardStore` は自動の再接続をやめ、理由を帯に出し、「もう一度つなぐ」（`retryNow`）か前面に戻ったとき（`resume`）に試し直す。「ホストを開始」していない（`tunnelRejected`）・時間切れは、そのうち直るので試し続ける。試し直している間は、最後の失敗の理由（`BoardSnapshot.lastError`）を帯に出す。
- `BAD_TOKEN` でペアリングに戻ったら、6桁のコードの入力のシートを自動で出す。
- 回線が変わったとき（NWPathMonitor）: つながっていない間は待たずに試す（`networkChanged`）。つながっていても回線の種類（Wi-Fi・携帯の回線など）が変わったら、前の接続は黙って届かなくなるので張り直す（`reconnectNow`）。
- アプリ内に、プライバシーポリシー（開発者のサーバーにデータを送らない・端末に残すもの・残さないもの）と、iPhone をなくしたときの手順（PC の authorized_keys から `worktree-kanban-iphone` の行を消し、「RC設定」で「ペアを破棄」）を置く。Info.plist の説明（ローカルネットワーク・Face ID）は日本語と英語を持つ。

## 選ばなかった案とその理由
- 公開鍵が未登録・ホストの鍵が違うときも、間隔をあけて試し続ける（ADR 0009 の時点の動き）: 何度試しても直らず、画面には「つながっていません」しか出ないので、人が何をすればよいか分からない。
- 失敗の種類を KanbanCore の `TransportError` に足す: KanbanCore が SSH の事情を知ることになる。印（プロトコル）だけを KanbanCore に置き、SSH 側の失敗の型が守る形にした。
- ホストの鍵の確認を、一度 `hostKeyUnknown` で失敗させてから別の画面で確かめて保存する: ペアリングのコードを送る前の、同じ接続の中で確かめたい（ADR 0009）。
- 最初の接続の流れを、鍵・接続先・コードの3画面に分ける: 行き来が増える。1枚のフォームに番号を振って並べるほうが、どこまで済んだかが見える。

## 影響
- 新しい失敗の型を足すときは、`UserActionRequiredError` を守らせ、待って直るかどうかで `requiresUserAction` を決める。
- 画面に文言を足したら `App/Resources/Localizable.xcstrings` に英語の訳を足す（`npm test` の `test/ios-strings.test.js` とアプリの `LocalizationTests` が抜けを見つける）。
- 実機の Secure Enclave の鍵でのログイン・実際のホスト（Tailscale）での接続・App Store への提出は、人が確かめる。App Store に出すときは、プライバシーポリシーの URL と「App のプライバシー」（データを集めない）を App Store Connect に入れる。
