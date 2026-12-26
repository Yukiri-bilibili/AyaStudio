#!/usr/bin/env bash
# sign-ipa.sh —— 用自己的开发者证书给未签名 ipa 重签（需要 macOS 或 linux 上的 ldid 方案）
#
#   ./sign-ipa.sh --ipa build/AyaStudio.ipa \
#                 --p12 ~/certs/dev.p12 --password 123456 \
#                 --profile ~/certs/dev.mobileprovision \
#                 --bundle-id com.yourname.ayastudio
#
# 没有证书就用 Sideloadly/AltStore，它们会用你的 Apple ID 自动签。
set -euo pipefail

IPA=""; P12=""; PASS=""; PROFILE=""; BUNDLE_ID=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ipa) IPA="$2"; shift 2 ;;
    --p12) P12="$2"; shift 2 ;;
    --password) PASS="$2"; shift 2 ;;
    --profile) PROFILE="$2"; shift 2 ;;
    --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done
[ -n "$IPA" ] && [ -f "$IPA" ] || { echo "缺 --ipa" >&2; exit 1; }
[ -f "$P12" ] && [ -f "$PROFILE" ] || { echo "缺 --p12 / --profile" >&2; exit 1; }
command -v codesign >/dev/null || { echo "codesign 只在 macOS 可用" >&2; exit 1; }

WORK="$(mktemp -d)"
KEYCHAIN="$WORK/sign.keychain-db"
KEYCHAIN_PASS="aya-$$"

cleanup() {
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "→ 解包"
unzip -q "$IPA" -d "$WORK"
APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
[ -d "$APP" ] || { echo "Payload 里没有 .app" >&2; exit 1; }

echo "→ 读取描述文件"
security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
security set-keychain-settings -lut 900 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign -T /usr/bin/security >/dev/null
security list-keychains -d user -s "$KEYCHAIN" $(security list-keychains -d user | tr -d '"')
security set-key-partition-list -S apple-tool:,apple: -k "$KEYCHAIN_PASS" "$KEYCHAIN" >/dev/null 2>&1 || true

IDENTITY="$(security find-identity -v -p codesigning "$KEYCHAIN" | head -1 | sed -E 's/.*"(.*)"/\1/')"
[ -n "$IDENTITY" ] || { echo "p12 里没有可用的 codesigning 身份" >&2; exit 1; }

cp "$PROFILE" "$APP/embedded.mobileprovision"
PLIST="$WORK/profile.plist"
security cms -D -i "$PROFILE" > "$PLIST"
TEAM="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "$PLIST" 2>/dev/null || true)"
PROFILE_BUNDLE="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:application-identifier' "$PLIST" | cut -d. -f2-)"
TARGET_BUNDLE="${BUNDLE_ID:-$PROFILE_BUNDLE}"

echo "→ 改 Bundle ID: $TARGET_BUNDLE （Team: ${TEAM:-unknown}）"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $TARGET_BUNDLE" "$APP/Info.plist"
/usr/bin/codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Frameworks/"* 2>/dev/null || true

/usr/libexec/PlistBuddy -c "Clear dict" "$WORK/ent.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -x -c "Print :Entitlements" "$PLIST" > "$WORK/ent.plist" 2>/dev/null || true

echo "→ codesign"
/usr/bin/codesign --force --sign "$IDENTITY" --entitlements "$WORK/ent.plist" --timestamp=none "$APP"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP"

OUT="${IPA%.ipa}-signed.ipa"
(cd "$WORK" && zip -qry "$OUT" Payload)
mv "$WORK/$OUT" "$(dirname "$IPA")/" 2>/dev/null || true
echo "✓ 完成: $(dirname "$IPA")/$(basename "$OUT")"
