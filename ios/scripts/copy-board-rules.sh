#!/bin/sh
# 列の振り分けなどに使う PC 版の JS を、リポジトリからアプリへコピーする（ビルドのたびに Xcode が呼ぶ）。
# 手で複製しないこと。決まりを変えるときは renderer/・mobile/assets/ のほうを直す。
#   使い方: copy-board-rules.sh [コピー先のフォルダ]
#   コピー先を省くと、Xcode のビルドの中で呼ばれたものとして、アプリの BoardRules/ に置く
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

if [ "$#" -ge 1 ]; then
  dest="$1"
else
  : "${TARGET_BUILD_DIR:?Xcode のビルドの外では、コピー先のフォルダを渡してください}"
  dest="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/BoardRules"
fi

rm -rf "$dest"
mkdir -p "$dest/locales"
for f in renderer/i18n.js renderer/board-columns.js renderer/diff-parse.js mobile/assets/board-model.js mobile/assets/chat-model.js; do
  if [ ! -f "$repo/$f" ]; then
    echo "error: $f がありません（BoardRules に要るファイルです）" >&2
    exit 1
  fi
  cp "$repo/$f" "$dest/"
done
# 日本語以外の言葉（英語にしたときに読む）
cp "$repo"/renderer/locales/*.js "$dest/locales/"
echo "BoardRules: copied to $dest"
