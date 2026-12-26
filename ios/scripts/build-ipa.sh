#!/usr/bin/env bash
# build-ipa.sh —— 在 macOS 上打一个未签名 .ipa（给 Sideloadly / AltStore / Esign 自签）
#
#   ./build-ipa.sh                    # Release，输出 build/AyaStudio.ipa
#   ./build-ipa.sh --debug            # Debug 构建
#
# 前置：Xcode 15+（xcode-select -p 指向 Xcode 而非 CLT），资源已 prepare-assets.sh 就位。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$HERE/.." && pwd)"
cd "$IOS_DIR"

CONFIG="Release"
if [ "${1:-}" = "--debug" ]; then CONFIG="Debug"; fi

command -v xcodebuild >/dev/null || { echo "没有 xcodebuild，请先安装 Xcode。" >&2; exit 1; }

if [ ! -f AyaStudio/Web/index.html ]; then
  echo "→ Web 资源缺失，先执行 prepare-assets.sh"
  "$HERE/prepare-assets.sh"
fi

BUILD_DIR="$IOS_DIR/build"
ARCHIVE="$BUILD_DIR/AyaStudio.xcarchive"
APP="$ARCHIVE/Products/Applications/AyaStudio.app"
IPA="$BUILD_DIR/AyaStudio.ipa"

rm -rf "$ARCHIVE" "$BUILD_DIR/Payload" "$IPA"
mkdir -p "$BUILD_DIR"

echo "→ xcodebuild archive ($CONFIG, unsigned)"
xcodebuild \
  -project AyaStudio.xcodeproj \
  -scheme AyaStudio \
  -configuration "$CONFIG" \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" \
  EXPANDED_CODE_SIGN_IDENTITY="" \
  archive | tee "$BUILD_DIR/xcodebuild.log" | tail -40

[ -d "$APP" ] || { echo "归档里没有 AyaStudio.app，看 build/xcodebuild.log" >&2; exit 1; }

# 去掉可能残留的 _CodeSignature / 嵌入描述文件，避免自签工具报冲突
rm -rf "$APP/_CodeSignature" "$APP/embedded.mobileprovision" "$APP/SC_Info"

echo "→ 打包 Payload/"
mkdir -p "$BUILD_DIR/Payload"
cp -R "$APP" "$BUILD_DIR/Payload/"
(cd "$BUILD_DIR" && zip -qry "$(basename "$IPA")" Payload)

SIZE="$(du -h "$IPA" | cut -f1)"
echo "✓ 完成: $IPA ($SIZE)"
echo
echo "安装（三选一）："
echo "  1) Sideloadly：拖入 ipa，填 Apple ID，装到设备（免费账号 7 天有效）"
echo "  2) AltStore / SideStore：走 AltServer，可自动续签"
echo "  3) 有开发者证书：./scripts/sign-ipa.sh 用 codesign + 描述文件重签后安装"
