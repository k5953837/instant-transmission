#!/bin/zsh
# 瞬間移動虛擬鏡頭啟動器。參數會原封不動傳給程式，例如 ./run.sh --new-bg
cd "${0:A:h}"
pkill -x OBS 2>/dev/null   # OBS 開著會搶走虛擬鏡頭
exec .venv/bin/python -u instant_transmission.py "$@" 2> >(command grep -vE "^(W0000|I0000)|inference_feedback|XNNPACK" >&2)
