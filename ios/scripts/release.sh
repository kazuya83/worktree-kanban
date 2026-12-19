#!/bin/zsh
# iOS アプリの本番のアーカイブ → ストア用の書き出し → 中身の確認（→ --upload なら App Store Connect に上げる）。
#   ios/scripts/release.sh            # アーカイブと書き出しと確認だけ（上げない）
#   ios/scripts/release.sh --upload   # 同じアーカイブから、続けて App Store Connect に上げる（TestFlight 用）
# 作業のファイルは外付け（WK_RELEASE_DIR、既定は /Volumes/PHIXERO/tmp/wk-ios-release）に置く。
# 上げる前に、App Store Connect にアプリ（バンドル ID dev.agentkanban.ios）を登録しておくこと。
set -eu
here=${0:A:h}
ios=${here:h}
team=Y9YNQSMN52
bundle=dev.agentkanban.ios
work=${WK_RELEASE_DIR:-/Volumes/PHIXERO/tmp/wk-ios-release}
upload=0
[[ "${1:-}" == "--upload" ]] && upload=1

mkdir -p "$work/tmp"
export TMPDIR="$work/tmp/"
export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8

cd "$ios"
version=$(grep -m1 'MARKETING_VERSION:' project.yml | sed -E 's/.*"(.*)".*/\1/')
build=$(grep -m1 'CURRENT_PROJECT_VERSION:' project.yml | sed -E 's/.*"(.*)".*/\1/')
tag="$version-$build"
archive="$work/WorktreeKanban-$tag.xcarchive"
print -r -- "== 版 $version (ビルド $build)"

# Xcode に Apple ID が入っていないと、書き出しが「No Accounts」で止まる
accounts=$(defaults read com.apple.dt.Xcode DVTDeveloperAccountManagerAppleIDLists 2>/dev/null || true)
if ! print -r -- "$accounts" | grep -q identifier; then
  print -r -- "!! Xcode にアカウントがありません。Xcode → Settings → Accounts でサインインしてください" >&2
  exit 2
fi

if [[ ! -d "$archive" ]]; then
  xcodegen generate --quiet
  xcodebuild -project WorktreeKanban.xcodeproj -scheme WorktreeKanban -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath "$work/DerivedData" -archivePath "$archive" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM=$team CODE_SIGN_STYLE=Automatic archive > "$work/archive-$tag.log" 2>&1 \
    || { tail -30 "$work/archive-$tag.log"; exit 1; }
  print -r -- "== アーカイブ: $archive"
else
  print -r -- "== 前に作ったアーカイブを使う: $archive"
fi

make_options() {  # $1 = export | upload
  local p="$work/ExportOptions-$1.plist"
  /usr/libexec/PlistBuddy -c "Clear dict" "$p" >/dev/null 2>&1 || true
  rm -f "$p"
  /usr/libexec/PlistBuddy -c "Add :method string app-store-connect" \
    -c "Add :destination string $1" -c "Add :teamID string $team" -c "Add :signingStyle string automatic" \
    -c "Add :manageAppVersionAndBuildNumber bool false" -c "Add :uploadSymbols bool true" "$p" >/dev/null
  print -r -- "$p"
}

# 1) 書き出し（上げない）。App ID とストア用のプロファイルも、ここで Xcode が作る
out="$work/export-$tag"
rm -rf "$out"
xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$(make_options export)" \
  -exportPath "$out" -allowProvisioningUpdates > "$work/export-$tag.log" 2>&1 \
  || { tail -30 "$work/export-$tag.log"; exit 1; }
ipa=$(ls "$out"/*.ipa)
print -r -- "== 書き出し: $ipa"

# 2) ipa の中身を確かめる
chk="$work/check-$tag"
rm -rf "$chk"; mkdir -p "$chk"
unzip -q "$ipa" -d "$chk"
app=$(ls -d "$chk"/Payload/*.app)
plist="$app/Info.plist"
ok=1
expect() {  # $1 = 名前, $2 = 実際, $3 = 期待
  if [[ "$2" == "$3" ]]; then print -r -- "  ○ $1: $2"; else print -r -- "  × $1: $2（期待 $3）"; ok=0; fi
}
expect "バンドル ID" "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" "$bundle"
expect "版" "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" "$version"
expect "ビルド番号" "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")" "$build"
expect "暗号の申告（project.yml の判断どおり NO）" "$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "$plist")" "false"
expect "アイコン" "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$plist" 2>/dev/null)" "AppIcon"
expect "カメラの説明（QR コードの読み取り）" "$([[ -n "$(/usr/libexec/PlistBuddy -c 'Print :NSCameraUsageDescription' "$plist" 2>/dev/null)" ]] && print yes || print no)" "yes"
expect "同梱の JS（board-columns.js）" "$([[ -f "$app/BoardRules/board-columns.js" ]] && print yes || print no)" "yes"
sig=$(codesign -dvv "$app" 2>&1)
authority=$(print -r -- "$sig" | grep -m1 '^Authority=' || true)
expect "署名" "$authority" "Authority=Apple Distribution: Kazuya Ishikawa ($team)"
# entitlements は 1 行で出てくるので、ファイルにしてから PlistBuddy で値を読む
codesign -d --entitlements :- "$app" > "$chk/entitlements.plist" 2>/dev/null
expect "get-task-allow（デバッグ用でない）" "$(/usr/libexec/PlistBuddy -c 'Print :get-task-allow' "$chk/entitlements.plist")" "false"
profile=$(security cms -D -i "$app/embedded.mobileprovision" 2>/dev/null)
expect "ストア用のプロファイル（端末の一覧なし）" "$(print -r -- "$profile" | grep -c ProvisionedDevices || true)" "0"
codesign --verify --deep --strict "$app" && print -r -- "  ○ codesign --verify --deep --strict" || { print -r -- "  × codesign --verify"; ok=0; }
# 撮影・確かめ用の起動引数は DEBUG だけ（本番の実行ファイルに名前が残っていない）
bin="$app/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")"
leaks=$(strings "$bin" | grep -cE 'WKDemo|WKNoLock|WKOffline|WKOpenCard|WKSheet' || true)
expect "撮影用の起動引数が本番に無い" "$leaks" "0"
print -r -- "$(xcrun assetutil --info "$app/Assets.car" 2>/dev/null | grep -c '"AppIcon"' || true) 件のアイコンの画像（Assets.car）"
(( ok )) || { print -r -- "!! 確認で × があるので、上げません" >&2; exit 1; }

(( upload )) || { print -r -- "== 上げずに終わり（--upload で上げる）"; exit 0; }

# 3) 上げる
xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$(make_options upload)" \
  -exportPath "$work/upload-$tag" -allowProvisioningUpdates > "$work/upload-$tag.log" 2>&1 \
  || { tail -30 "$work/upload-$tag.log"; exit 1; }
grep -E 'Upload succeeded|EXPORT SUCCEEDED' "$work/upload-$tag.log" | tail -2
print -r -- "== 上げました: $version ($build)。App Store Connect の処理に数分〜30分かかります"
