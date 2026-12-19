# TestFlight で試す手順（Worktree Kanban for iOS 1.0）

TestFlight の「内部テスト」で、自分の iPhone に入れて試すまでの手順です。内部テストは審査なしで、上げてから数分〜30分で入れられます。

| だれが | 何をする | 時間の目安 |
| --- | --- | --- |
| 開発（済み） | 本番のアーカイブ・ストア用の書き出し・中身の確認（`ios/scripts/release.sh`） | ― |
| **あなた** | (A) App Store Connect にアプリを登録する | 3 分 |
| 開発 | (B) 登録を API で確かめてから上げる（`ios/scripts/release.sh --upload`） | 5〜30 分 |
| ― | (C) 輸出の申告（Info.plist で済ませたので、画面の作業はなし） | ― |
| **あなた** | (D) 内部テストのグループを作り、自分とビルドを入れる | 5 分 |
| **あなた** | (E) iPhone の TestFlight アプリで入れて、試す | ― |

## (A) アプリを登録する

https://appstoreconnect.apple.com/apps →「＋」→「新規 App」で、次の値を入れて「作成」を押します。

| 欄 | 入れる値 |
| --- | --- |
| プラットフォーム | iOS |
| 名前 | `Worktree Kanban` |
| プライマリ言語 | 日本語 |
| バンドル ID | `dev.agentkanban.ios`（プルダウンから選ぶ） |
| SKU | `worktree-kanban-ios` |
| ユーザアクセス | 制限なし |

- プルダウンにバンドル ID が出ないときは、少し待ってからページを開き直してください（書き出しのときに Xcode が登録しています）。
- 名前がほかのアプリに使われていると言われたら、`Worktree Kanban Remote` にしてください（ホーム画面の名前は、アプリの中の設定どおり「Worktree Kanban」のままです）。
- 登録できたら、知らせてください。ここで「審査に提出」は押しません。

## (B) 上げる（開発）

`GET /v1/apps?filter[bundleId]=dev.agentkanban.ios` で登録を確かめてから、`ios/scripts/release.sh --upload` で同じアーカイブを上げます。処理が終わる（VALID）まで API で見ます。

## (C) 輸出の申告

Info.plist で「iOS 以外の暗号を使わない」（`ITSAppUsesNonExemptEncryption = NO`）と申告しています（2026-12-20、持ち主の判断）。そのため TestFlight で輸出コンプライアンスの質問は出ず、画面の作業はありません。

- このアプリは SSH の暗号（SwiftNIO SSH）を含みます。はじめは `YES` で上げようとしましたが、App Store Connect の暗号化の書類のキーの値（`ITSEncryptionExportComplianceCode`）が無いためにアップロードを断られたので、`NO` にしました（1.0 (1) は上がっていません）。
- 申告を `YES` に戻すときは、App Store Connect の「App 情報」→「App の暗号化に関する書類」で書類を作り、出てきたキーの値を Info.plist の `ITSEncryptionExportComplianceCode` に入れてから上げます。

## (D) 内部テストのグループ

TestFlight →「内部テスト」の「＋」→ グループ名 `自分` → 作成 → テスターに自分を追加 → 「ビルド」に 1.0 (2) を追加。

## (E) iPhone で試す

- 招待のメールは Apple ID のメール（iCloud のアドレスのことが多い）に届きます。届かなければ、iPhone の TestFlight アプリを開くと出ています。
- 最初は「設定」の「デモモード」をオンにすると、PC なしで画面を一通り触れます。
- 本物の PC につなぐ手順は `docs/usage.ja.md` の「iPhone アプリ（iOS）」の節です（鍵の作成 → PC の「RC設定」で公開鍵を登録 →「ホストを開始」→ 6 桁のコード）。外から使うときは、iPhone と PC の両方で Tailscale を入れてください。

試してほしいこと（設計書の完了の条件から）:

1. デモで「あなた待ち」の承認・質問・計画に答えられる
2. 本物の PC とペアリングでき、ホストの鍵の指紋が PC の SSH の鍵と同じ
3. 機内モードの入り切り・背面からの復帰で、自動でつなぎ直す
4. マージ・PR の作成・「常に許可」の前に、確認画面と Face ID が出る
5. シートを開いたまま背面に回して戻すと、ロックの画面で全部が隠れる
6. タスクの作成中に PC でリポジトリを切り替えると、送る前に止まる
7. PC の「スマホから使う」の QR コードを、アプリの「QR コードを読み取る」で読み取ってつながる（マージ・PR・完了のボタンは出ず、案内が出る）
8. タスクの詳細の「ギャラリー」で、そのタスクの画像・GIF・動画が見られる（デモでは「ダークモード」のタスク）
