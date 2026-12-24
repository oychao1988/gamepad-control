#!/bin/bash
# 构建通用 App：默认同时编译 arm64 与 x86_64，最低 macOS 13.0。
# 可用环境变量覆盖：ARCHS、MACOS_MIN、VERSION、BUILD_NUMBER。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

APP="手柄鼠标控制.app"
BIN="GamepadControl"

if [ -z "${VERSION:-}" ]; then
  if [ -f VERSION ]; then
    VERSION="$(tr -d '[:space:]' < VERSION)"
  else
    VERSION="$(git describe --tags --match 'v*' --abbrev=0 2>/dev/null || true)"
    VERSION="${VERSION#v}"
  fi
fi
VERSION="${VERSION:-0.0.0}"

if [ -z "${BUILD_NUMBER:-}" ]; then
  BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
fi
BUILD_NUMBER="${BUILD_NUMBER:-1}"

ARCHS="${ARCHS:-arm64 x86_64}"
MACOS_MIN="${MACOS_MIN:-13.0}"

echo "版本 $VERSION ($BUILD_NUMBER)，架构：${ARCHS}，最低系统：macOS $MACOS_MIN"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/gamepad-control-build.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

for arch in $ARCHS; do
  swiftc -O -parse-as-library "$BIN.swift" \
    -target "${arch}-apple-macos${MACOS_MIN}" \
    -o "$TMP/$BIN-$arch" \
    -framework SwiftUI -framework AppKit -framework IOKit -framework Carbon -framework Network
done

LIPO_INPUTS=()
for arch in $ARCHS; do
  LIPO_INPUTS+=("$TMP/$BIN-$arch")
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

lipo -create "${LIPO_INPUTS[@]}" -output "$APP/Contents/MacOS/$BIN"
lipo "$APP/Contents/MacOS/$BIN" -verify_arch $ARCHS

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
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>$MACOS_MIN</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

plutil -lint "$APP/Contents/Info.plist" >/dev/null

# iCloud/FileProvider 可能在 App 目录上附加 Finder 信息，导致 codesign 失败。
xattr -cr "$APP"

# 用稳定的本地代码签名身份：重建后签名要求不变，辅助功能授权可跨重建保留。
# 优先使用 certs/ 专用的 GamepadControl 身份；其次兼容旧的 Oychao 身份；
# 都没有时才回退 ad-hoc（此时每次重建都要重新授权）。
IDENTITY="${SIGN_IDENTITY:-GamepadControl Local Code Signing}"
LEGACY_IDENTITY="Oychao Local Code Signing"
SIGN_KEYCHAIN="${SIGN_KEYCHAIN:-$ROOT/certs/signing.keychain-db}"
SIGN_PASS_FILE="${SIGN_KEYCHAIN_PASS_FILE:-$ROOT/certs/keychain.pass}"

SIGNED=0
if [ -f "$SIGN_KEYCHAIN" ] && security find-identity -p codesigning "$SIGN_KEYCHAIN" 2>/dev/null | grep -qF "\"$IDENTITY\""; then
  if [ -f "$SIGN_PASS_FILE" ]; then
    security unlock-keychain -p "$(cat "$SIGN_PASS_FILE")" "$SIGN_KEYCHAIN" >/dev/null
    codesign --force --keychain "$SIGN_KEYCHAIN" --sign "$IDENTITY" \
      --identifier local.oychao.gamepad-control "$APP"
    SIGNED=1
  else
    echo "warn: 找到 $SIGN_KEYCHAIN，但缺少密码文件 $SIGN_PASS_FILE" >&2
  fi
fi

if [ "$SIGNED" -eq 0 ] && security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$IDENTITY\""; then
  codesign --force --sign "$IDENTITY" --identifier local.oychao.gamepad-control "$APP"
  SIGNED=1
fi

if [ "$SIGNED" -eq 0 ] && [ -z "${SIGN_IDENTITY:-}" ] && \
   security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$LEGACY_IDENTITY\""; then
  IDENTITY="$LEGACY_IDENTITY"
  codesign --force --sign "$IDENTITY" --identifier local.oychao.gamepad-control "$APP"
  SIGNED=1
fi

if [ "$SIGNED" -eq 0 ]; then
  echo "warn: 没有可用的稳定签名身份（$IDENTITY），回退 ad-hoc 签名（重建后需重新授权）" >&2
  codesign --force --sign - --identifier local.oychao.gamepad-control "$APP" >/dev/null 2>&1 || true
fi
echo "signed with: $IDENTITY"
echo "built → $(pwd)/$APP"
