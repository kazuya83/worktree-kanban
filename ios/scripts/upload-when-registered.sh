#!/bin/zsh
# App Store Connect にアプリ（dev.agentkanban.ios）が登録されるのを 1 分ごとに API で見て、
# 登録されたら release.sh --upload で上げ、処理が終わる（VALID）まで見る。
#   ios/scripts/upload-when-registered.sh [待つ分（既定 120）]
# この見張りが動いている間は、手で上げない（二重になる）。
set -eu
here=${0:A:h}
asc=(python3 -I /Volumes/PHIXERO/git/test/apps/tools/asc.py)
bundle=dev.agentkanban.ios
minutes=${1:-120}

app_id() {
  # asc.py は 1 行目にステータスコード、JSON は長いと切れるので、欄をしぼって id を抜く
  local j
  j=$(cd /tmp && "${asc[@]}" GET "/v1/apps?filter[bundleId]=$bundle&fields[apps]=bundleId" 2>/dev/null || true)
  print -r -- "$j" | grep -q "\"bundleId\": \"$bundle\"" || return 1
  print -r -- "$j" | grep -m1 -oE '"id": "[0-9]+"' | grep -oE '[0-9]+'
}

id=""
for i in $(seq 1 $minutes); do
  if id=$(app_id) && [[ -n "$id" ]]; then break; fi
  id=""
  sleep 60
done
[[ -n "$id" ]] || { print -r -- "!! ${minutes} 分待っても登録されませんでした"; exit 3; }
print -r -- "== 登録を確かめました（app id $id）$(date '+%H:%M')"

if pgrep -x xcodebuild >/dev/null; then
  print -r -- "== ほかの xcodebuild が動いています。終わるのを待ちます"
  while pgrep -x xcodebuild >/dev/null; do sleep 15; done
fi
"$here/release.sh" --upload
print -r -- "== 上げました $(date '+%H:%M')。処理の終わり（VALID）を待ちます"

for i in $(seq 1 40); do
  j=$(cd /tmp && "${asc[@]}" GET "/v1/apps/$id/builds?fields[builds]=version,processingState,usesNonExemptEncryption" 2>/dev/null || true)
  state=$(print -r -- "$j" | grep -m1 -oE '"processingState": "[A-Z_]+"' | grep -oE '[A-Z_]+$' || true)
  [[ -n "$state" ]] && print -r -- "  $(date '+%H:%M') $state"
  [[ "$state" == "VALID" || "$state" == "FAILED" || "$state" == "INVALID" ]] && break
  sleep 60
done
print -r -- "== 終わり: ${state:-まだ出てこない}"
