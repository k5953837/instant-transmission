"""用原片測試：整段應該剛好觸發 2 次（消失＋出現）。
用法：.venv/bin/python tests/test_reel.py <reel.mp4>"""
import sys
from pathlib import Path
import cv2
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from instant_transmission import Detector

cap = cv2.VideoCapture(sys.argv[1])
fps = cap.get(cv2.CAP_PROP_FPS)
det = Detector(hold=0.4, radius=0.9)  # 原片第二次手勢只撐約 0.45 秒
fires, i = [], 0
while True:
    ok, f = cap.read()
    if not ok or i > fps * 9:          # 前 9 秒是同一個機位
        break
    i += 1
    if i % 2:
        continue
    crop = f[920:1507, 267:1253]       # 影片裡的 webcam 視窗
    small = cv2.cvtColor(cv2.resize(crop, (640, 381)), cv2.COLOR_BGR2RGB)
    fire, _ = det.update(small, i / fps)
    if fire:
        fires.append(round(i / fps, 2))
print("觸發時間點:", fires)
assert len(fires) == 2, f"預期 2 次，得到 {len(fires)}"
print("PASS")
