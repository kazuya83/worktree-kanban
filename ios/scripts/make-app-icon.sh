#!/bin/zsh
# iOS のアプリのアイコン（1024×1024・透明なし）を ios/design/icon-ios.svg から作る。
# 元は PC 版の build/icon.svg（背景だけ余白なしの正方形にした）。SVG を直したら流し直す。
#   ios/scripts/make-app-icon.sh
set -eu
here=${0:A:h}
svg="$here/../design/icon-ios.svg"
out="$here/../App/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
tmp=$(mktemp -d)
chrome="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
print -r -- "<html><body style=\"margin:0;background:#000\"><img src=\"file://$svg\" width=1024 height=1024 style=\"display:block\"></body></html>" > "$tmp/icon.html"
"$chrome" --headless=new --disable-gpu --hide-scrollbars --allow-file-access-from-files \
  --window-size=1024,1024 --force-device-scale-factor=1 --screenshot="$tmp/shot.png" "file://$tmp/icon.html" >/dev/null 2>&1
# 透明なし（rgb24）で 1024×1024 にそろえる
ffmpeg -loglevel error -y -i "$tmp/shot.png" -vf "crop=1024:1024:0:0,format=rgb24" "$out"
print -r -- "$out"
