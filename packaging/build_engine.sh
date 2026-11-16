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
echo "--- spawn self-test（凍結後的 spawn + shared_memory + vcam_worker 可用）"
OUT=$(IT_SELFTEST_SPAWN=1 build/engine-dist/engine/engine 2>&1) || { echo "$OUT"; echo "SELFTEST_SPAWN 失敗，建置視為失敗" >&2; exit 1; }
echo "$OUT"
grep -q "SELFTEST_SPAWN OK" <<<"$OUT" || { echo "SELFTEST_SPAWN 沒有印出 OK，建置視為失敗" >&2; exit 1; }
