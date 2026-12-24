#!/bin/bash
# 构建并打包成可安装的通用 DMG（arm64 + x86_64）
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

if [ -z "${VERSION:-}" ]; then
  if [ -f VERSION ]; then
    VERSION="$(tr -d '[:space:]' < VERSION)"
  else
    VERSION="$(git describe --tags --match 'v*' --abbrev=0 2>/dev/null || true)"
    VERSION="${VERSION#v}"
  fi
fi
VERSION="${VERSION:-0.0.0}"

APP="手柄鼠标控制.app"
NAME="GamepadMouseControl-$VERSION-universal"
DMG="$NAME.dmg"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/gamepad-control-package.XXXXXX")"
MOUNT=""
cleanup() {
  if [ -n "$MOUNT" ]; then hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true; fi
  rm -rf "$STAGE"
}
trap cleanup EXIT

# 直接在临时隔离目录构建、签名并严格校验，整个流程不经过同步目录里的 .app。
# 这样 iCloud/FileProvider 反复附加 FinderInfo 也不会破坏签名。
VERSION="$VERSION" OUTPUT_APP="$STAGE/$APP" ./build.sh
codesign --verify --deep --strict --verbose=2 "$STAGE/$APP"

ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/使用说明.txt" <<TXT
手柄鼠标控制 ${VERSION}（通用版：Apple 芯片 + Intel）

1. 把「手柄鼠标控制」拖进 Applications 文件夹。
2. 首次打开如果提示“来自身份不明的开发者”，请右键 App 选择「打开」。
3. 首次启动会请求「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能，打开开关。
4. 运行后菜单栏会出现手柄图标，点击可以启用/暂停、切模式、打开控制面板。
5. 全局暂停/恢复快捷键：⌃⌥⌘G。

最低系统：macOS 13.0。
说明：本程序为本机自签证书签名，未经过 Apple 公证，仅自用。
TXT

rm -f "$DMG"
hdiutil create -volname "手柄鼠标控制 $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null

# 挂载最终 DMG 并校验其中的 App，确认交付文件本身没问题。
MOUNT="$STAGE/mount"
mkdir -p "$MOUNT"
hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT" "$DMG" >/dev/null
codesign --verify --deep --strict --verbose=2 "$MOUNT/$APP"

# 必须显式检查 detach 退出状态；若失败则 -force 重试，否则 mount-point 目录会泄露。
if ! hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1; then
  hdiutil detach "$MOUNT" -quiet -force >/dev/null 2>&1 || true
fi
MOUNT=""

echo "packaged → $(pwd)/$DMG"
