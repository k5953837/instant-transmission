#!/bin/bash
# 由 SVG 母版匯出：README 用的 PNG、選單列 PDF／PNG、預覽圖（preview/）。
# 先跑 .venv/bin/python assets/logo/build_logo.py 產生 SVG；本腳本只做渲染（swift + magick，不開任何 GUI）。
set -euo pipefail
L="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
/usr/bin/swiftc -O "$L/render.swift" -o "$TMP/render"
R="$TMP/render"
mkdir -p "$L/preview" "$L/menubar"

# README／文件用
"$R" png "$L/mark.svg" "$L/mark-512.png" 512
"$R" png "$L/mark.svg" "$L/mark-1024.png" 1024

# 選單列：PDF（向量，18 pt）＋ 1x/2x PNG（保險用）
for s in standby live gone error; do
  "$R" pdf "$L/menubar/$s.svg" "$L/menubar/$s.pdf" 18
  "$R" png "$L/menubar/$s.svg" "$L/menubar/$s.png" 18
  "$R" png "$L/menubar/$s.svg" "$L/menubar/$s@2x.png" 36
done

# 預覽：app 圖示各尺寸（≤64 用簡化版，與 make_icon.swift 同規則），各自在淺／深底
for px in 16 32 64 128 256 512 1024; do
  svg="$L/mark.svg"; [[ $px -le 64 ]] && svg="$L/mark-simple.svg"
  "$R" png "$svg" "$L/preview/icon-$px.png" "$px"
done
"$R" sheet "$L/preview/menubar-glyphs.png" \
  "$L/menubar/standby.svg:standby" "$L/menubar/live.svg:live" "$L/menubar/gone.svg:gone" "$L/menubar/error.svg:error"

# 總覽：同一排 6 個尺寸 16～512（原尺寸，不縮放；1024 放不進 540 高的格子），上淺下深
rm -f "$TMP"/row-*.png
for bg in "#F2F2F7" "#1C1C1E"; do
  args=()
  for px in 16 32 64 128 256 512; do
    magick "$L/preview/icon-$px.png" -background "$bg" -gravity center -extent "$((px+32))x540" "$TMP/c-$px.png"
    args+=("$TMP/c-$px.png")
  done
  magick "${args[@]}" +append "$TMP/row-${bg#\#}.png"
done
magick "$TMP"/row-F2F2F7.png "$TMP"/row-1C1C1E.png -append "$L/preview/sheet-app-icon.png"
echo "OK"
