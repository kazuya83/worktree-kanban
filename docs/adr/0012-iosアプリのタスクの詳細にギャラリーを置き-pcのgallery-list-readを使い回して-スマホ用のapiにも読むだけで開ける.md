# iOS アプリのタスクの詳細にギャラリーを置き、PC の gallery:list・gallery:read を使い回して、スマホ用の API にも読むだけで開ける

- 日付: 2026-12-20
- タスク: iOS アプリ（タスクごとのメディアギャラリー）

## 背景
PC 版のタスクの詳細には「ギャラリー」タブがあり（ADR 0007）、そのタスクの画像・GIF・動画・エージェントが撮った画面を見られる。持ち主から「iPhone アプリでもタスクごとのメディアギャラリーを見たい」と頼まれた。SSH の入口（`src/remote.js`）は `gallery:list`・`gallery:read` を転送できるが、Cloudflare 経由のスマホ用の API（`src/mobile-server.js` の `MOBILE_CHANNELS`、ADR 0011）には入っていなかった。

## 決めたこと
- iOS アプリのタスクの詳細の表示に「ギャラリー」を足し、「会話・差分・ギャラリー・概要」の4つにする。PC と同じく、そのタスクの成果物を新しい順に並べ、種類（画像・GIF・動画・画面）で絞り込み、全画面で左右にめくれる。成果物が無いときは「このタスクにはまだ成果物がありません」と出す。
- 成果物の集め方・読み方は PC の `src/gallery.js` をそのまま使う（`gallery:list` に カードの id を渡して絞る、`gallery:read` で1つずつ base64 を読む。ADR 0007 の「取得の段階で絞る」と同じ）。KanbanCore に `GalleryItem`・`GalleryMedia` と `BoardStore.galleryList`・`galleryRead` を足した。
- 一覧のマスは画像を縮小して出し、動画は中身を読まずに印だけ出す（大きい動画を一覧のために読まない）。GIF はコマを並べて動かす。動画は見ているあいだだけ一時ファイル（ファイル保護つき）にして AVPlayer で流し、閉じたら消す。20MB を超えるもの（PC が `tooBig` で返す）は「PC のギャラリーで見てください」と出す。
- 中身は端末に保存しない（会話・差分と同じ）。読んだものはメモリの NSCache（80MB まで）にだけ持ち、接続先を替えたら捨てる。
- PC 側の `MOBILE_CHANNELS` に `gallery:list`・`gallery:read` を足し、QR コード（Cloudflare 経由）でつないでも見られるようにする。どちらも読むだけで、タスクの作業フォルダの中のメディアだけを返す（`safeRel`・`inside` で外へ出ない）。差分（`card:diff`）と同じくらいの公開範囲。PC の Finder を開くだけの `gallery:reveal` は入れない。
- 古い PC（スマホ用の API にギャラリーが無い）に QR コードでつないだときは、`allows("gallery:list")` が false になるので、「PC のアプリを新しくするか、SSH でつないでください」と出す。

## 選ばなかった案とその理由
- iOS だけで成果物を集める（差分やログから画像を探す）: PC と同じ処理が2つになり、片方だけ直し忘れる（ADR 0007 と同じ理由）。
- 一覧を出すときに全部の中身を読む: 動画や大きな画像で通信量とメモリが増える。見えているマスの画像だけを縮小して持つ。
- PC 側はそのままにして、QR コードでつないだときはギャラリーを出さない: 持ち主は今 QR コードでつないで使っている。読むだけの2つを足すだけで済み、スマホのブラウザ版（`mobile/`）の動きは変わらない。
- 写真に保存・共有のボタンを付ける: 共有シートの「画像を保存」には写真の書き込みの許可（`NSPhotoLibraryAddUsageDescription`）が要り、無いと落ちる。まずは見るだけにした。

## 影響
- QR コードでギャラリーを見るには、PC の Worktree Kanban をこの変更の入った版にする必要がある（SSH ではすぐ見られる）。
- `src/gallery.js` の成果物の形を変えるときは、iOS の `GalleryItem`・`GalleryMedia`（`ios/KanbanCore/Sources/KanbanCore/Gallery.swift`）と、テスト用の `ios/scripts/mobile-server-harness.js` も見る。
- 実機での見た目・動画の再生・大きな GIF のメモリは、人が確かめる。
