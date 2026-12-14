#!/bin/bash
# 构建并打包成可安装的 DMG
set -e
cd "$(dirname "$0")"

APP="手柄鼠标控制.app"
VERSION="1.1"
NAME="手柄鼠标控制-$VERSION"
DMG="$NAME.dmg"
STAGE="$(mktemp -d)"

./build.sh

cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/使用说明.txt" <<'TXT'
手柄鼠标控制 1.1

1. 把「手柄鼠标控制」拖进 Applications 文件夹。
2. 首次打开如果提示“来自身份不明的开发者”，请右键 App 选择「打开」。
3. 首次启动会请求「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能，打开开关。
4. 运行后菜单栏会出现手柄图标，点击可以启用/暂停、切模式、打开控制面板。
5. 全局暂停/恢复快捷键：⌃⌥⌘G。

说明：本程序为本机自签证书签名，未经过 Apple 公证，仅自用。
TXT

rm -f "$DMG"
hdiutil create -volname "手柄鼠标控制" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "packaged → $(pwd)/$DMG"
