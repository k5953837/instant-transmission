#!/bin/bash
# 編譯選單列外殼並組出可執行的 build/瞬間移動.app（ad-hoc 簽章、不開 hardened runtime）。
# 不含引擎；打包階段再把引擎放到 Contents/Resources/engine/engine。
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$APP_DIR")"
NAME="瞬間移動"
BUNDLE="$ROOT/build/$NAME.app"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

/usr/bin/swiftc -O -swift-version 5 \
  -target "$(uname -m)-apple-macos26.0" \
  -framework AppKit -framework AVFoundation -framework Carbon \
  "$APP_DIR"/Sources/*.swift \
  -o "$BUNDLE/Contents/MacOS/$NAME"

/usr/bin/swift "$APP_DIR/make_icon.swift" "$BUNDLE/Contents/Resources/AppIcon.icns"
cp "$APP_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"
plutil -lint "$BUNDLE/Contents/Info.plist" >/dev/null

codesign --force -s - "$BUNDLE"
codesign --verify --deep --strict "$BUNDLE"
echo "OK: $BUNDLE"
