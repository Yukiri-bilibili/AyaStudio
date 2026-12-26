#!/usr/bin/env bash
# extract.sh —— 把 Aya Studio 网页包解到 ./site（serve.py 的根目录）
#
#   ./extract.sh /path/to/Roblox-studio-web.zip
#   ./extract.sh /path/to/already-unzipped-folder
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${1:-}"
DEST="${2:-$HERE/site}"

if [ -z "$SRC" ]; then
  echo "用法: ./extract.sh <Roblox-studio-web.zip | 已解压目录> [目标目录]" >&2
  exit 1
fi

mkdir -p "$DEST"
rm -rf "$DEST"/*

if [ -d "$SRC" ]; then
  echo "→ 复制目录 $SRC"
  # shellcheck disable=SC2046
  cp -R "$SRC"/. "$DEST"/
else
  echo "→ 解压 $SRC"
  unzip -q -o "$SRC" -d "$DEST"
fi

# 必须存在的四个文件
for f in index.html Aya.Studio.js Aya.Studio.wasm Aya.Studio.data; do
  [ -f "$DEST/$f" ] || { echo "缺少 $f，包不完整" >&2; exit 1; }
done

echo "✓ 资源就绪: $DEST ($(du -sh "$DEST" | cut -f1))"
echo "  下一步: python3 serve.py --lan"
