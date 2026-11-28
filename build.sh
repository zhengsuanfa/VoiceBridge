#!/bin/bash
# 用 Xcode 命令行工具编译两个 app，输出到 dist/。不需要任何第三方包。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
DIST="$ROOT/dist"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
mkdir -p "$DIST"

# 用固定的本机证书签名：系统权限（辅助功能、输入监控）认证书不认每次编译的内容，更新后不用重新授权。
# 没有这张证书时退回临时签名（每次更新都要重新授权）。
SIGN_NAME="VoiceBridge Local Signing"
SIGN_ID="$(security find-identity -p codesigning 2>/dev/null | grep -F "\"$SIGN_NAME\"" | head -1 | awk '{print $2}')"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="-"
  echo "⚠️  没找到证书「$SIGN_NAME」，使用临时签名（更新后需要重新授权）"
else
  echo "使用证书「$SIGN_NAME」签名（$SIGN_ID）"
fi

build() { # 名字 源文件 bundle-id 图标名 框架...
  local name="$1" src="$2" bid="$3" icon="$4"; shift 4
  local app="$DIST/$name.app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  local iconkey=""
  if [ -f "$ROOT/icons/$icon.icns" ]; then
    cp "$ROOT/icons/$icon.icns" "$app/Contents/Resources/AppIcon.icns"
    iconkey="<key>CFBundleIconFile</key><string>AppIcon</string>"
  fi
  local fw=(); for f in "$@"; do fw+=(-framework "$f"); done
  # 通用二进制：Apple 芯片（arm64）+ Intel（x86_64）各编一份再合并
  local tmp; tmp="$(mktemp -d)"
  for arch in arm64 x86_64; do
    xcrun swiftc -O -swift-version 5 -sdk "$SDK" -target "$arch-apple-macosx13.0" \
      "$ROOT/Sources/$src" -o "$tmp/$arch" "${fw[@]}"
  done
  lipo -create "$tmp/arm64" "$tmp/x86_64" -output "$app/Contents/MacOS/$name"
  rm -rf "$tmp"
  cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$bid</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION:-0.1.0}</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  $iconkey
  <key>NSLocalNetworkUsageDescription</key><string>VoiceBridge 需要通过局域网或 Tailscale 在两台 Mac 之间传送听写文字。</string>
</dict></plist>
PLIST
  codesign --force --sign "$SIGN_ID" --identifier "$bid" "$app"
  echo "已构建：$app"
}

build "VoiceBridge Receiver" Receiver.swift local.voicebridge.receiver receiver AppKit ApplicationServices
build "VoiceBridge" Sender.swift local.voicebridge.sender sender AppKit Carbon Network

# 打包安装包：主控（你操作的 Mac）装 VoiceBridge，被控（被远程的 Mac）装 VoiceBridge Receiver
VERSION="${VERSION:-0.1.0}"
(cd "$DIST" && rm -f *.zip \
  && ditto -c -k --keepParent "VoiceBridge.app" "VoiceBridge-Sender-$VERSION.zip" \
  && ditto -c -k --keepParent "VoiceBridge Receiver.app" "VoiceBridge-Receiver-$VERSION.zip")
echo "安装包："; ls -1 "$DIST"/*.zip
