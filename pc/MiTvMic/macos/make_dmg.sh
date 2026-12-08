#!/bin/bash
# 把 build.sh 生成的 .app 打成 dmg：左边是 app，右边是「应用程序」快捷方式，拖过去即可安装。
set -euo pipefail
cd "$(dirname "$0")"

app_name="MiTvMic for Mac"
app="dist/$app_name.app"
dmg="dist/MiTvMic-for-Mac.dmg"
if [[ ! -d "$app" ]]; then
    echo "先运行 build.sh 生成 $app" >&2
    exit 1
fi

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
cp -R "$app" "$stage/"
rm -f "$dmg"

# create-dmg 通过 Finder 摆放图标，没有图形会话时可能失败，失败就退回无排版的 dmg（图标由系统自动排列）。
if command -v create-dmg > /dev/null && create-dmg \
    --volname "$app_name" \
    --window-pos 200 120 --window-size 540 360 \
    --icon-size 96 \
    --icon "$app_name.app" 140 170 \
    --hide-extension "$app_name.app" \
    --app-drop-link 400 170 \
    --no-internet-enable \
    "$dmg" "$stage"; then
    exit 0
fi

echo "create-dmg 不可用或失败，改用 hdiutil 打包" >&2
rm -f "$dmg" dist/rw.*.dmg
ln -s /Applications "$stage/Applications"
hdiutil create -volname "$app_name" -srcfolder "$stage" -ov -format UDZO "$dmg"
