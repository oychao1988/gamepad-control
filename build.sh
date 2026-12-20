#!/bin/bash
# 编译并打包成 .app（本机自用，ad-hoc 签名）
set -e
cd "$(dirname "$0")"

APP="手柄鼠标控制.app"
BIN="GamepadControl"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -parse-as-library "$BIN.swift" \
  -o "$APP/Contents/MacOS/$BIN" \
  -framework SwiftUI -framework AppKit -framework IOKit -framework Carbon -framework Network

cp assets/icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>手柄鼠标控制</string>
  <key>CFBundleDisplayName</key><string>手柄鼠标控制</string>
  <key>CFBundleExecutable</key><string>$BIN</string>
  <key>CFBundleIdentifier</key><string>local.oychao.gamepad-control</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

# 用本机自签证书签名：cdhash 不再随重编译变化，辅助功能授权可跨重建保留。
# 证书缺失时回退 ad-hoc（此时每次重建都要重新授权）。
IDENTITY="Oychao Local Code Signing"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  codesign --force --sign "$IDENTITY" --identifier local.oychao.gamepad-control "$APP"
else
  echo "warn: $IDENTITY 不在钥匙串，回退 ad-hoc 签名（重建后需重新授权）" >&2
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "built → $(pwd)/$APP"
