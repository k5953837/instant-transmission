"""建置期用的 matplotlib 空殼（只在 packaging/engine.spec 的 pathex 放在最前面時才會被打包）。

mediapipe 的 drawing_utils 在 import 時 `import matplotlib.pyplot`，但只有 plot_landmarks 會用到，
engine 不畫圖。打包空殼而不是真的 matplotlib：省下約 20MB，也避免 PyInstaller 的 matplotlib
runtime hook 每次啟動把 MPLCONFIGDIR 指到新的暫存目錄、重建字型快取（實測每次啟動多約 7 秒）。
"""
