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

# 圖示產生要幾秒：快取在 build/AppIcon.icns，只有不存在、或渲染器（render.swift）／logo SVG 母版比較新才重做
ICON="$ROOT/build/AppIcon.icns"
LOGO_DIR="$ROOT/assets/logo"
icon_stale=0
[[ -f "$ICON" ]] || icon_stale=1
for src in "$LOGO_DIR/render.swift" "$LOGO_DIR/mark.svg" "$LOGO_DIR/mark-simple.svg"; do
  [[ "$src" -nt "$ICON" ]] && icon_stale=1
done
if [[ "$icon_stale" == 1 ]]; then
  /usr/bin/swift "$LOGO_DIR/render.swift" icns "$ICON" "$LOGO_DIR"
fi
cp "$ICON" "$BUNDLE/Contents/Resources/AppIcon.icns"
# 選單列 template 字形（待機／輸出中／消失／錯誤）：AppDelegate.updateStatusIcon 與 HUD 的漫畫分格都從 Resources 讀
for g in standby live gone error; do
  cp "$LOGO_DIR/menubar/$g.pdf" "$BUNDLE/Contents/Resources/$g.pdf"
done
cp "$APP_DIR/Info.plist" "$BUNDLE/Contents/Info.plist"
plutil -lint "$BUNDLE/Contents/Info.plist" >/dev/null

# IT_SKIP_SIGN=1：呼叫端（scripts/build_app.sh）之後會自己簽，這裡跳過簽章與驗證
if [[ "${IT_SKIP_SIGN:-0}" != 1 ]]; then
  codesign --force -s - "$BUNDLE"
  codesign --verify --deep --strict "$BUNDLE"
fi
echo "OK: $BUNDLE"
