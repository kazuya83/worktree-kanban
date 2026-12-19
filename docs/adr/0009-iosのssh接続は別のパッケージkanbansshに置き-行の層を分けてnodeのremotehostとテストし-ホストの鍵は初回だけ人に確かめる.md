# iOS の SSH 接続は別のパッケージ KanbanSSH に置き、行の層を分けて Node の RemoteHost とテストし、ホストの鍵は初回だけ人に確かめる

- 日付: 2026-12-19
- タスク: SSH 接続と鍵（SSHTransport・Vault）

## 背景
iOS アプリは、ホストの遠隔操作（`src/remote.js` の `RemoteHost`、127.0.0.1:17831 の改行区切り JSON）に SSH を通してつなぐ（ADR 0008 の `BoardTransport` の実装）。PC 側のコードは変えない。SSH の秘密鍵・トークン・ホストの鍵を安全に置き、偽のホストにつながらないようにする必要がある。

## 決めたこと
- SSH の部分は `ios/KanbanSSH`（KanbanCore とは別の Swift Package）に置く。SwiftNIO SSH（apple/swift-nio-ssh）と、iOS の回線に合う SwiftNIO Transport Services（Network.framework）を使う。Citadel は使わない。KanbanCore は SSH のライブラリを知らないまま、DemoTransport とテストを軽く保つ。
- 3つの層に分ける。
  - `ByteChannel`: バイトの通り道。本番は SSH の `direct-tcpip` チャネル（iPhone に待ち受けのポートは作らない）、テストはふつうの TCP。
  - `WireClient`: 1行1つの JSON。`LineSplitter`（日本語が途中で切れても行がそろうまで待つ）と `PendingReplies`（`id` での対応付け）を使い、イベントは割り込みで流す。pair・auth は 30 秒で時間切れ（ホストは 30 秒で認証していない接続を切る）。ペアリングの失敗は `pairingFailed`、`BAD_TOKEN` は `badToken` で返し、`BoardStore` が自動の再接続をやめてコードの入力に戻す。
  - `SSHTransport`: SSH でつなぎ、ホストの鍵を確かめ、公開鍵で入り、チャネルを1本開いて `WireClient` に渡す。1回の接続に1つ。
- ホストの鍵: 保存した鍵が無ければ、`confirmHostKey` に指紋（`SHA256:…`。`ssh-keygen -lf` と同じ）を渡して人に確かめてもらい、OK なら保存する。確かめる人がいなければ `hostKeyUnknown(指紋)` で止まる。保存した鍵と違えば `hostKeyMismatch` で止め、人には聞かない（「続ける」は無い）。ペアリングのコードは、ホストの鍵を確かめたあとにしか送らない。
- 公開鍵を断られたら、ほかの方法（パスワードなど）は試さずに `publicKeyRejected` で止める。トンネルを断られたら `tunnelRejected`（「ホストを開始」していない）。つなげないときは Network.framework で待たずにすぐ失敗にし、待ち時間は `BoardStore` の再接続の間隔に任せる。
- Vault: SSH の鍵は Secure Enclave の P-256 で作る。Keychain に置くのは、この端末の Secure Enclave でしか開けない包んだ形（`dataRepresentation`）だけ。Secure Enclave の無いシミュレーターは、ふつうの P-256 の鍵を Keychain に置く。公開鍵は `ecdsa-sha2-nistp256 … worktree-kanban-iphone` の `.pub` に書き出す。トークン（接続先ごと）とホストの鍵（`host:port` ごと）は Keychain の `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、同期しない。保存のたびに消してから足し、守り方を必ずそろえる。
- ログ: トークン・コード・会話の内容は書かない。`Credential`・`Session` は print しても伏せる（KanbanCore）。エラーの説明には指紋とホストの言葉だけを入れる。
- テスト: `ios/scripts/remote-host-harness.js` で本物の `RemoteHost` を Node で立て、操作だけを作り物にする。返事を 1〜7 バイトずつに切って送る中継で、日本語が途中で切れた受信を作る。`/usr/sbin/sshd` があれば、テストのためだけの sshd（root なし・自分のユーザー・決めた鍵だけ）を立てて SSH を通す。無ければ SSH のテストだけ飛ばす。

## 選ばなかった案とその理由
- Citadel: 手軽だが SwiftNIO SSH のフォークに依存する（設計書のとおり）。
- iPhone の中でローカルのポートを開いて転送する（`ssh -L` と同じ形）: 待ち受けのポートは同じ端末のほかのアプリから届きうる。チャネルの中で直接やり取りすれば要らない。
- SSHTransport を KanbanCore に入れる: デモ・画面のテストまで SwiftNIO を引き込み、ビルドが重くなる。
- ホストの鍵が違うときに「それでも続ける」を出す: 偽のホストにペアリングのコードやトークンを渡すおそれがある。PC の SSH の鍵を作り直したときは、接続先を消して登録し直す。
- 初回の確認を、一度失敗させてからやり直す形だけにする: ペアリングのコードを送る前に確かめたいので、接続の途中で人に聞く（`confirmHostKey`）。人がいない自動の再接続のためだけに `hostKeyUnknown` を返す。

## 影響
- `BoardStore` は `TransportError.badToken` 以外の失敗をつなぎ直すので、`hostKeyMismatch`・`publicKeyRejected` でも間隔をあけて試し続ける（何も送らないので安全）。画面に理由を出す・止めるのは「つないで仕上げ」のサブタスクで行う。
- `LineSplitter` は、前に改行を探し終えた所から探すようにした（細かく切れて届く大きなボードで、探し直しが O(n²) になっていた）。
- macOS の `swift test` では Keychain（-34018）と Secure Enclave の鍵を使えないので、それぞれ飛ばし、Keychain はアプリのテスト（`App/Tests/VaultKeychainTests.swift`）で確かめる。Secure Enclave の鍵でのログインは実機で確かめる。
- テストで `Process.waitUntilExit` を async のテストから呼ぶと止まることがあるので、`terminationHandler` とセマフォで待つ。
