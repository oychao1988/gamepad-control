#!/bin/bash
# 首次生成稳定的本地代码签名身份：自签证书 + 专用钥匙串。
# 产物在 certs/（已被 .gitignore 忽略），不要把私钥提交到 Git。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
CERT_DIR="$ROOT/certs"
KEYCHAIN="$CERT_DIR/signing.keychain-db"
PASS_FILE="$CERT_DIR/keychain.pass"
CERT="$CERT_DIR/cert.pem"
KEY="$CERT_DIR/key.pem"
IDENTITY="${SIGN_IDENTITY:-GamepadControl Local Code Signing}"

mkdir -p "$CERT_DIR"
chmod 700 "$CERT_DIR"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/gamepad-control-signing.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

if [ ! -f "$CERT" ] || [ ! -f "$KEY" ]; then
  if [ -e "$CERT" ] || [ -e "$KEY" ]; then
    echo "error: $CERT_DIR 里只存在 cert/key 之一，请先确认并修复后再运行" >&2
    exit 1
  fi

  cat > "$TMP/openssl.cnf" <<EOF
[ req ]
distinguished_name = dn
x509_extensions = code_signing
prompt = no
[ dn ]
CN = $IDENTITY
[ code_signing ]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF

  openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
    -keyout "$KEY" -out "$CERT" -config "$TMP/openssl.cnf" >/dev/null 2>&1
  chmod 600 "$KEY"
  chmod 644 "$CERT"
  echo "generated certificate: $CERT"
fi

if [ ! -f "$PASS_FILE" ]; then
  umask 077
  openssl rand -hex 24 > "$PASS_FILE"
  chmod 600 "$PASS_FILE"
fi
KEY_PASS="$(cat "$PASS_FILE")"

if [ ! -f "$KEYCHAIN" ]; then
  security create-keychain -p "$KEY_PASS" "$KEYCHAIN"
  security unlock-keychain -p "$KEY_PASS" "$KEYCHAIN"
  P12_PASS="$(openssl rand -hex 24)"
  openssl pkcs12 -export -inkey "$KEY" -in "$CERT" -name "$IDENTITY" \
    -out "$TMP/identity.p12" -passout "pass:$P12_PASS" >/dev/null 2>&1
  security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$P12_PASS" \
    -T /usr/bin/codesign -T /usr/bin/security >/dev/null
  chmod 600 "$KEYCHAIN"
  echo "generated keychain: $KEYCHAIN"
fi

security unlock-keychain -p "$KEY_PASS" "$KEYCHAIN" >/dev/null
if ! security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null | grep -qF "\"$IDENTITY\""; then
  echo "error: 钥匙串里找不到签名身份 $IDENTITY" >&2
  exit 1
fi

echo "signing identity: $IDENTITY"
echo "keychain: $KEYCHAIN"
echo "build.sh 会自动优先使用这个签名身份。"
