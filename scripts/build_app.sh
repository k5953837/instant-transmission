#!/bin/bash
# 一鍵打包並安裝 瞬間移動.app：凍結引擎 → 編選單列外殼 → 引擎放進 Contents/Resources/engine/ →
# 由內而外 ad-hoc 簽章 → 嚴格驗證 → 安裝到 /Applications（會先請正在跑的舊版結束）。
#
# 用法：scripts/build_app.sh [--no-install] [--skip-engine]
#   --no-install   只建置、簽章、驗證，不安裝、不碰使用者資料夾
#   --skip-engine  沿用現有的 build/engine-dist（不重新跑 PyInstaller）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
NAME="瞬間移動"
BUNDLE_ID="local.instant-transmission"
BUNDLE="$ROOT/build/$NAME.app"
DEST="/Applications/$NAME.app"
ENGINE_DIST="$ROOT/build/engine-dist/engine"
DATA_DIR="$HOME/Library/Application Support/$NAME"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

INSTALL=1; BUILD_ENGINE=1
for arg in "$@"; do
  case "$arg" in
    --no-install) INSTALL=0 ;;
    --skip-engine) BUILD_ENGINE=0 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "不認得的參數：${arg}（可用 --no-install、--skip-engine）" >&2; exit 2 ;;
  esac
done

step() { echo; echo "=== $*"; }
die() { echo "錯誤：$*" >&2; exit 1; }

# ---------- 1. 引擎 ----------
if ((BUILD_ENGINE)); then
  step "凍結引擎（packaging/build_engine.sh）"
  packaging/build_engine.sh
else
  step "沿用現有引擎 build/engine-dist"
fi
[[ -x "$ENGINE_DIST/engine" ]] || die "找不到 $ENGINE_DIST/engine，不要加 --skip-engine 重跑"

# ---------- 2. 外殼 ----------
step "編譯外殼（app/build_shell.sh）"
app/build_shell.sh

# ---------- 3. 把引擎放進去 ----------
step "複製引擎到 Contents/Resources/engine/"
rm -rf "$BUNDLE/Contents/Resources/engine"
# ditto 保留 symlink（Python.framework 內的 Current、Python 都是 symlink）與權限
/usr/bin/ditto "$ENGINE_DIST" "$BUNDLE/Contents/Resources/engine"

# ---------- 4. 由內而外簽章 ----------
# codesign --deep 不會替 Resources 裡巢狀的 onedir 逐一簽名，所以先把每個 Mach-O（引擎執行檔、dylib、.so、
# Python.framework 的 Python）自己簽好，最後才簽整個 .app。不開 hardened runtime（不加 --options runtime）。
step "簽章（ad-hoc，由內而外）"
LIST="$(mktemp "${TMPDIR:-/tmp}/it-macho.XXXXXX")"
trap 'rm -f "$LIST"' EXIT
/usr/bin/python3 - "$BUNDLE/Contents/Resources/engine" > "$LIST" <<'PY'
import os, sys
MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
for dp, _dirs, files in os.walk(sys.argv[1]):
    for f in files:
        p = os.path.join(dp, f)
        if os.path.islink(p) or not os.path.isfile(p):
            continue
        with open(p, "rb") as fh:
            if fh.read(4) in MAGIC:
                sys.stdout.write(p + "\0")
PY
COUNT=$(tr -cd '\0' < "$LIST" | wc -c | tr -d ' ')
((COUNT > 0)) || die "引擎裡找不到任何 Mach-O，打包有問題"
xargs -0 -n 20 -P 8 codesign --force --sign - --timestamp=none < "$LIST" 2>&1 | { grep -v -e 'replacing existing signature' -e '^$' || true; }
echo "已簽 $COUNT 個 Mach-O"
codesign --force --sign - --timestamp=none "$BUNDLE"

# ---------- 5. 驗證 ----------
step "驗證簽章"
codesign --verify --deep --strict --verbose=2 "$BUNDLE"
# 簽章壞掉的 Mach-O 在 arm64 會被核心直接殺掉：實際用包裡的引擎跑一次 spawn 自我測試
OUT="$(IT_SELFTEST_SPAWN=1 "$BUNDLE/Contents/Resources/engine/engine" 2>&1)" || { echo "$OUT"; die "包內引擎 SELFTEST_SPAWN 失敗"; }
grep -q "SELFTEST_SPAWN OK" <<<"$OUT" || { echo "$OUT"; die "包內引擎沒有印出 SELFTEST_SPAWN OK"; }
echo "包內引擎 SELFTEST_SPAWN OK"

if ((!INSTALL)); then
  step "完成（--no-install）"
  echo "App：${BUNDLE}（$(du -sh "$BUNDLE" | cut -f1)）"
  exit 0
fi

# ---------- 6. 結束正在跑的舊版 ----------
installed_pids() { pgrep -f -- "$DEST/Contents/MacOS/$NAME" || true; }
wait_gone() { # wait_gone <秒>
  local i
  for ((i = 0; i < $1 * 10; i++)); do
    [[ -z "$(installed_pids)" ]] && return 0
    sleep 0.1
  done
  return 1
}
if [[ -n "$(installed_pids)" ]]; then
  step "結束正在執行的 $DEST"
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  if ! wait_gone 8; then
    echo "8 秒內沒結束，改送 SIGTERM（外殼會走正常的結束流程）"
    installed_pids | xargs kill -TERM 2>/dev/null || true
    wait_gone 12 || die "舊版 App 沒有結束（pid $(installed_pids | tr '\n' ' ')），先手動結束再重跑；不強制 SIGKILL 以免留下孤兒引擎"
  fi
  echo "舊版已結束"
fi

# ---------- 7. 原子替換 ----------
step "安裝到 $DEST"
STAGE="/Applications/.$NAME-installing.app"
rm -rf "$STAGE"
/usr/bin/ditto "$BUNDLE" "$STAGE"
if [[ -e "$DEST" ]]; then
  # RENAME_SWAP：一次系統呼叫把新舊兩個資料夾對調，任何時刻 /Applications 裡都有一份完整的 App
  /usr/bin/python3 - "$STAGE" "$DEST" <<'PY'
import ctypes, ctypes.util, sys
libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
RENAME_SWAP = 0x2
if libc.renamex_np(sys.argv[1].encode(), sys.argv[2].encode(), RENAME_SWAP) != 0:
    sys.exit("renamex_np 失敗：errno %d" % ctypes.get_errno())
PY
  rm -rf "$STAGE"   # 對調之後 STAGE 裡是舊版
else
  mv "$STAGE" "$DEST"
fi
codesign --verify --deep --strict "$DEST" || die "安裝後的簽章驗證失敗"
"$LSREGISTER" -f "$DEST"

# ---------- 8. 背景圖（只在不存在時放，絕不覆蓋） ----------
if [[ ! -e "$DATA_DIR/background.png" && -f "$ROOT/background.png" ]]; then
  mkdir -p "$DATA_DIR"
  cp "$ROOT/background.png" "$DATA_DIR/background.png"
  echo "已放入預設背景：$DATA_DIR/background.png"
fi

step "完成"
echo "安裝位置：$DEST"
echo "大小：$(du -sh "$DEST" | cut -f1)（引擎 $(du -sh "$DEST/Contents/Resources/engine" | cut -f1)，$COUNT 個 Mach-O 已簽）"
