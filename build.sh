#!/bin/bash
# 构建通用 App：默认同时编译 arm64 与 x86_64，最低 macOS 13.0。
# 可用环境变量覆盖：ARCHS、MACOS_MIN、VERSION、BUILD_NUMBER。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

APP="手柄鼠标控制.app"
BIN="GamepadControl"
# 默认仍输出到仓库根目录；打包脚本会把它指向临时隔离目录。
OUTPUT_APP="${OUTPUT_APP:-$ROOT/$APP}"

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
# 构建、签名和严格校验都在同步目录之外完成。iCloud/FileProvider 会在
# 同步目录里的 .app 上反复附加 com.apple.FinderInfo 等 xattr，导致
# codesign 报 "resource fork, Finder information, or similar detritus"。
BUILD_APP="$TMP/$APP"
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

rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

lipo -create "${LIPO_INPUTS[@]}" -output "$BUILD_APP/Contents/MacOS/$BIN"
lipo "$BUILD_APP/Contents/MacOS/$BIN" -verify_arch $ARCHS

cp assets/icon/AppIcon.icns "$BUILD_APP/Contents/Resources/AppIcon.icns"

cat > "$BUILD_APP/Contents/Info.plist" <<PLIST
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

plutil -lint "$BUILD_APP/Contents/Info.plist" >/dev/null

# 清理临时副本上的扩展属性；不触碰同步目录里的旧 App。
xattr -cr "$BUILD_APP"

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
      --identifier local.oychao.gamepad-control "$BUILD_APP"
    SIGNED=1
  else
    echo "warn: 找到 $SIGN_KEYCHAIN，但缺少密码文件 $SIGN_PASS_FILE" >&2
  fi
fi

if [ "$SIGNED" -eq 0 ] && security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$IDENTITY\""; then
  codesign --force --sign "$IDENTITY" --identifier local.oychao.gamepad-control "$BUILD_APP"
  SIGNED=1
fi

if [ "$SIGNED" -eq 0 ] && [ -z "${SIGN_IDENTITY:-}" ] && \
   security find-identity -v -p codesigning 2>/dev/null | grep -qF "\"$LEGACY_IDENTITY\""; then
  IDENTITY="$LEGACY_IDENTITY"
  codesign --force --sign "$IDENTITY" --identifier local.oychao.gamepad-control "$BUILD_APP"
  SIGNED=1
fi

if [ "$SIGNED" -eq 0 ]; then
  echo "warn: 没有可用的稳定签名身份（$IDENTITY），回退 ad-hoc 签名（重建后需重新授权）" >&2
  codesign --force --sign - --identifier local.oychao.gamepad-control "$BUILD_APP" >/dev/null 2>&1 || true
fi

# 签名后立即在隔离目录严格验证，确保产物本身没有失效的签名或附加数据。
codesign --verify --deep --strict --verbose=2 "$BUILD_APP"

# Canonicalise OUTPUT_APP: resolve symlinks and .. components, reject path traversal.
# Allow the path if it ends up under $ROOT or under the system /tmp directory tree,
# which is where package.sh places its isolated build output.
CANONICAL_OUTPUT="$(cd "$(dirname "$OUTPUT_APP")" 2>/dev/null && pwd)/$(basename "$OUTPUT_APP")" || {
  echo "error: cannot canonicalize OUTPUT_APP=$OUTPUT_APP" >&2
  exit 1
}

# Reject any path component that is ".." – this prevents traversal outside the
# intended area regardless of the base directory.
comp="${CANONICAL_OUTPUT//\// }"
is_safe=true
for part in $comp; do
  if [ "$part" = ".." ]; then
    is_safe=false
    break
  fi
done

if [ "$is_safe" = false ]; then
  echo "error: OUTPUT_APP contains path traversal ('..'), got $OUTPUT_APP" >&2
  exit 1
fi

# Accept the path if it's under $ROOT, /tmp, /private/tmp, or /var/folders (macOS mktemp default).
ALLOWED=false
case "$CANONICAL_OUTPUT" in
  "$ROOT"/*) ALLOWED=true ;;
  /tmp/* | /private/tmp/* | /var/folders/* ) ALLOWED=true ;;
esac

if [ "$ALLOWED" = false ]; then
  echo "error: OUTPUT_APP must be under \$ROOT, /tmp, /private/tmp, or /var/folders, got $OUTPUT_APP" >&2
  exit 1
fi

# When OUTPUT_APP is in /tmp (package.sh isolation mode), redirect build output to a
# staging subdirectory under $ROOT so the workspace stays under control while still
# allowing package.sh to produce the DMG from the /tmp location.
BUILD_TARGET="$CANONICAL_OUTPUT"
if [[ "$CANONICAL_OUTPUT" == "/tmp/"* ]] || [[ "$CANONICAL_OUTPUT" == "/private/tmp/"* ]]; then
  BUILD_TARGET="$ROOT/staging_$$.app"
  mkdir -p "$(dirname "$BUILD_TARGET")"
  rm -rf "$BUILD_TARGET"
  ditto --norsrc --noqtn "$BUILD_APP" "$BUILD_TARGET"
else
  BUILD_TARGET="$CANONICAL_OUTPUT"
fi

mkdir -p "$(dirname "$BUILD_TARGET")"
rm -rf "$BUILD_TARGET"
# --norsrc 避免把临时目录里的资源叉/扩展属性带到产物上；同步服务之后
# 仍可能自行给工作区内的 .app 附加 FinderInfo，这不影响 DMG 内的干净副本。
ditto --norsrc --noqtn "$BUILD_APP" "$BUILD_TARGET"

# 非同步目录的最终副本也再校验一次，确保交付文件签名完整。
codesign --verify --deep --strict "$BUILD_TARGET"mkdir -p "$(dirname "$BUILD_TARGET")"
rm -rf "$BUILD_TARGET"
# --norsrc 避免把临时目录里的资源叉/扩展属性带到产物上；同步服务之后
# 仍可能自行给工作区内的 .app 附加 FinderInfo，这不影响 DMG 内的干净副本。
ditto --norsrc --noqtn "$BUILD_APP" "$BUILD_TARGET"

# 非同步目录的最终副本也再校验一次，确保交付文件签名完整。
codesign --verify --deep --strict "$BUILD_TARGET"

echo "signed with: $IDENTITY"
echo "verified → $BUILD_APP"
echo "built → $OUTPUT_APP"
