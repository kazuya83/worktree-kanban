# Worktree Kanban for iOS

PC 版の「RC設定」でつなぐクライアントの1台として、iPhone からボードを見て、承認・質問・計画に答えるアプリです（SwiftUI、iOS 17 以上）。
設計は docs/adr/0008（土台）・0009（SSH）・0010（つなぎ方と再接続）を見てください。使い方は docs/usage.ja.md の「iPhone アプリ（iOS）」にあります。

## 中身

| 場所 | 役割 |
| --- | --- |
| `KanbanCore/` | 土台の Swift Package。JSON の読み方（`JSONValue`・`Card`・`Board`）、通信の形（`BoardTransport`・`BoardEvent`・`RemoteWire`）、ボードの状態と再接続（`BoardStore`）、デモ（`DemoTransport`）、PC 版の JS を動かす `BoardRules`、Cloudflare 経由（PC の「スマホから使う」の `/api/v1`）の `HTTPTransport` と QR コードのリンク（`MobilePairLink`） |
| `KanbanSSH/` | SSH の接続と鍵の Swift Package。`SSHTransport`（SwiftNIO SSH の `direct-tcpip` でホストの 127.0.0.1:17831 につなぐ `BoardTransport`）、`WireClient`（1行1つの JSON・`id` での対応付け・イベント）、`Vault`（Secure Enclave の P-256 の鍵・`.pub` の書き出し・Keychain のトークンとホストの鍵） |
| `App/Sources/` | 画面（SwiftUI）。`Model/AppModel.swift` が BoardStore から届くボードを持ち、操作は BoardTransport を通して送る。通信の方式は `ConnectionBackend` で切り替え、画面は知らない。本番は `Model/SSHBackend.swift` の `AppBackend`（デモは DemoTransport、接続先は SSHTransport と Vault）。初めての接続の流れ・指紋の確認・プライバシーポリシー・なくしたときの手順は `Views/SettingsView.swift`・`Views/OnboardingViews.swift` |
| `App/Resources/` | 画面の文言の String Catalog（`Localizable.xcstrings`・`InfoPlist.xcstrings`。日本語が元で、英語の訳を持つ） |
| `App/Tests/` | 画面の状態（デモでの操作・Face ID・切れている間）、文言の訳、アプリに同梱した JS・Keychain（`VaultKeychainTests`）のテスト |
| `project.yml` | XcodeGen の設定（`.xcodeproj` はコミットしない） |
| `scripts/copy-board-rules.sh` | ビルドのたびに、PC 版の JS をリポジトリからアプリの `BoardRules/` にコピーする |
| `scripts/board-rules-golden.js` | 列の振り分けの「Node での答え」を作る（iOS のテストがこれとくらべる） |
| `scripts/make-board-cases.js` | そのくらべる入力を作る |
| `scripts/release.sh` | 本番のアーカイブ → ストア用の書き出し → 中身の確認（`--upload` で App Store Connect に上げる） |
| `scripts/upload-when-registered.sh` | App Store Connect の登録を待って上げ、処理が終わる（VALID）まで見る |
| `scripts/make-app-icon.sh` | アイコン（1024×1024・透明なし）を `design/icon-ios.svg` から作る |
| `scripts/make-agent-icons.js` | 会話の頭に出すエージェントのアイコンを、PC 版の `renderer/icons.js` から `Assets.xcassets/AgentIcons/` に書き出す（PC 版のアイコンを直したら動かす） |
| `store/testflight.md` | TestFlight で試すまでの手順（画面の作業と、試してほしいこと） |
| `scripts/sim-test.sh` | `xcodebuild test` がシミュレーターを使えないマシンで、アプリのテストをシミュレーターのアプリに差し込んで動かす |
| `scripts/mobile-server-harness.js` | KanbanCore の HTTPTransport のテストが立てる、本物の `MobileServer`（`src/mobile-server.js`）。操作だけを作り物にする |
| `scripts/remote-host-harness.js` | KanbanSSH のテストが立てる、本物の `RemoteHost`（`src/remote.js`）。操作だけを作り物にし、返事を 1〜7 バイトずつに切って送る中継も持つ |

## ビルドとテスト

```sh
cd ios
xcodegen generate                       # WorktreeKanban.xcodeproj を作る
(cd KanbanCore && swift test)           # 土台のテスト（macOS で動く）
(cd KanbanSSH && swift test)            # SSH と鍵のテスト（node が要る。sshd があれば SSH も通す）
xcodebuild build-for-testing -project WorktreeKanban.xcodeproj -scheme WorktreeKanban \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/dd CODE_SIGN_IDENTITY=-
xcodebuild test -project WorktreeKanban.xcodeproj -scheme WorktreeKanban \
  -destination 'platform=iOS Simulator,name=iPhone 17'   # シミュレーターで動かす
```

CoreSimulator が Xcode より古いマシンでは、`xcodebuild test` がシミュレーターを使えません（「CoreSimulator is out of date」）。そのときは `build-for-testing` のあと、次で動かします。

```sh
scripts/sim-test.sh <シミュレーターの UDID>
```

`CODE_SIGNING_ALLOWED=NO` でビルドすると、シミュレーターでも Keychain が使えず（-34018）、`VaultKeychainTests` が落ちます。上のように `CODE_SIGN_IDENTITY=-`（その場の署名）でビルドしてください。

## 画面

タブは「あなた待ち」（起動したら最初に出す）・「ボード」・「通知」・「設定」の4つです。タスクを開くと、会話・差分・ギャラリー・概要と、下に入力欄が出ます。

- マージ・PR の作成・「常に許可」は、確認画面のあと Face ID（使えなければパスコード）で確かめてから送ります。起動時と前面に戻ったときの Face ID は、初期値でオンです
- 切れている間は、最後のボードに「最終更新 12:34」を付けて出し、操作のボタンは押せません。アプリ切り替え画面ではボードを隠します
- 接続先もデモもないときは、はじめの画面（「PC につなぐ」・「デモで試す」）を出します。「PC につなぐ」は、鍵を作って `.pub` を共有 → 接続先・ユーザー名 → 6桁のコード → ホストの鍵の指紋の確認、を1枚のシートで進めます
- 公開鍵が未登録・ホストの鍵が違うなど、待っても直らない失敗では自動の再接続をやめ、帯に理由と「もう一度つなぐ」を出します。`BAD_TOKEN` ならコードの入力のシートを出します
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

## SSH の接続（KanbanSSH）

- `SSHTransport` は1回の接続に1つ作り、`SSHTransport.factory(...)` を `BoardStore` に渡す。iPhone の中に待ち受けのポートは作らず、SSH のチャネルの中で直接 JSON の行をやり取りする。
- ホストの鍵: 初めての接続では `confirmHostKey` に指紋（`SHA256:…`）が渡るので、人に見せて確かめてもらう。確かめた鍵は Vault に保存し、次から違う鍵なら `SSHTransportError.hostKeyMismatch` で止める（「続ける」は無い）。自動の再接続では `confirmHostKey` を渡さない。
- 鍵: `Vault().loadOrCreateClientKey()` が Secure Enclave の P-256 で作る（シミュレーターではふつうの P-256）。`writePublicKeyFile()` が `ecdsa-sha2-nistp256 … worktree-kanban-iphone` の `.pub` を書き出す。
- トークン・ホストの鍵は Keychain（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`・同期しない）。トークン・コード・会話の内容はログに書かない（`Credential`・`Session` は print しても伏せる）。

`swift test` は、`node` で `scripts/remote-host-harness.js` を立てて行の層を確かめ（ペアリング・無効なトークン・途中の切断・日本語が途中で切れた受信）、`/usr/sbin/sshd` があれば、テストのためだけの sshd（自分のユーザー・決めた鍵だけ・空いているポート）を立てて SSH を通して確かめる。sshd が無いマシンでは SSH のテストを飛ばす。macOS の `swift test` では Keychain と Secure Enclave の鍵を使えないので、Keychain はアプリのテスト（`App/Tests/VaultKeychainTests.swift`）で確かめる。

## TestFlight に出す

```sh
ios/scripts/release.sh            # アーカイブ・書き出し・確認だけ（上げない）
ios/scripts/release.sh --upload   # 同じアーカイブから App Store Connect に上げる
```

- 版（`MARKETING_VERSION`）は App Store Connect の版と文字まで同じにします。上げ直すときは `CURRENT_PROJECT_VERSION` を 1 つ上げます（同じ番号は上がりません）。
- 作業のファイルは外付け（`/Volumes/PHIXERO/tmp/wk-ios-release`、`WK_RELEASE_DIR` で替えられる）に置きます。Xcode → Settings → Accounts にサインインしていないと、書き出しが「No Accounts」で止まります。
- 画面の作業（アプリの登録・内部テスト）と輸出の申告の判断は `store/testflight.md` にあります。
