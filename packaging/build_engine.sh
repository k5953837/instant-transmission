#!/usr/bin/env bash
# 產出 build/engine-dist/engine/（PyInstaller onedir，執行檔 engine）。
set -euo pipefail
cd "$(dirname "$0")/.."
PY=.venv/bin/python
if ! "$PY" -c "import PyInstaller" 2>/dev/null; then
  uv pip install -p "$PY" pyinstaller
fi
rm -rf build/engine-dist build/engine-work
"$PY" -m PyInstaller packaging/engine.spec --noconfirm --clean \
  --distpath build/engine-dist --workpath build/engine-work
echo "--- bundle size"
du -sh build/engine-dist/engine
