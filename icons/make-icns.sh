#!/bin/bash
# 用法：./make-icns.sh sender.png  → 生成 sender.icns（macOS 自带 sips + iconutil）
set -euo pipefail
src="$1"; base="${src%.png}"; set_dir="$(mktemp -d)/$base.iconset"
mkdir -p "$set_dir"
for s in 16 32 128 256 512; do
  sips -z $s $s "$src" --out "$set_dir/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$src" --out "$set_dir/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$set_dir" -o "$base.icns"
echo "已生成 $base.icns"
