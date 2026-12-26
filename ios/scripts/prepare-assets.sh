#!/usr/bin/env bash
# prepare-assets.sh —— 把 Aya Studio 网页资源放进 Xcode 工程的 AyaStudio/Web（蓝色文件夹引用）
#
# 三种来源，按顺序自动尝试：
#   1. 参数指定：./prepare-assets.sh --zip /path/Roblox-studio-web.zip
#                ./prepare-assets.sh --dir /path/已解压目录
#   2. 仓库里的 web/site（先跑过 web/extract.sh）
#   3. 上游站点（默认 https://studio.nodium.lol，可用 AYA_ASSET_BASE 覆盖）
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$HERE/.." && pwd)"
REPO_DIR="$(cd "$IOS_DIR/.." && pwd)"
DEST="$IOS_DIR/AyaStudio/Web"
BASE="${AYA_ASSET_BASE:-https://studio.nodium.lol}"
ASSETS=(index.html Aya.Studio.js Aya.Studio.wasm Aya.Studio.data qtloader.js coi-serviceworker.js aya-studio.png)

SRC_ZIP=""
SRC_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --zip) SRC_ZIP="$2"; shift 2 ;;
    --dir) SRC_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 1 ;;
  esac
done

echo "→ 目标: $DEST"
mkdir -p "$DEST"
mkdir -p "$DEST/inject"

if [ -n "$SRC_ZIP" ]; then
  echo "→ 从 zip 解压: $SRC_ZIP"
  unzip -q -o "$SRC_ZIP" -d "$DEST"
elif [ -n "$SRC_DIR" ]; then
  echo "→ 从目录复制: $SRC_DIR"
  cp -R "$SRC_DIR"/. "$DEST"/
elif [ -f "$REPO_DIR/web/site/index.html" ]; then
  echo "→ 从 web/site 复制"
  cp -R "$REPO_DIR/web/site"/. "$DEST"/
else
  echo "→ 从上游下载: $BASE"
  for name in "${ASSETS[@]}"; do
    echo "   • $name"
    curl -fL --retry 3 --retry-delay 2 -A "Mozilla/5.0 (Macintosh)" \
      -o "$DEST/$name" "$BASE/$name" || {
        echo "下载 $name 失败。改用本地包: ./prepare-assets.sh --zip <zip>" >&2
        exit 1
      }
  done
fi

# 注入脚本 + 自带欢迎页必须跟着走
cp "$REPO_DIR/web/inject/ios-shim.js" "$DEST/inject/ios-shim.js"
cp "$REPO_DIR/web/inject/welcome.html" "$DEST/inject/welcome.html"

for name in index.html Aya.Studio.js Aya.Studio.wasm Aya.Studio.data inject/ios-shim.js inject/welcome.html; do
  [ -f "$DEST/$name" ] || { echo "缺少 $name —— 资源不完整，构建出来的 App 会白屏" >&2; exit 1; }
done

echo "✓ 资源就绪: $(du -sh "$DEST" | cut -f1)"
echo "  下一步: ./scripts/build-ipa.sh   （或直接用 Xcode 打开 AyaStudio.xcodeproj 运行）"
