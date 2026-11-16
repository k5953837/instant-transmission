# PyInstaller spec：engine（onedir、console）。
# 由 packaging/build_engine.sh 呼叫；SPECPATH 是本檔所在目錄（packaging/）。
import os
from PyInstaller.utils.hooks import collect_all, collect_submodules

ROOT = os.path.abspath(os.path.join(SPECPATH, ".."))

datas, binaries, hiddenimports = [], [], []
for pkg in ("mediapipe", "pyvirtualcam", "cv2"):
    d, b, h = collect_all(pkg)
    datas += d
    binaries += b
    hiddenimports += h

# avcam.py 用到的 pyobjc framework（實際 import 的 + 它們的相依）
for pkg in ("AVFoundation", "CoreMedia", "libdispatch", "Quartz", "Foundation", "objc", "CoreAudio"):
    hiddenimports += collect_submodules(pkg)

# instant_transmission.py 以 HERE / "models" 找模型，HERE 是 module 的 __file__ 所在目錄
# （凍結後 = _internal/），所以 models 放在 _internal/models。
datas += [(os.path.join(ROOT, "models"), "models")]
hiddenimports += ["PIL", "PIL.Image", "PIL.ImageDraw", "PIL.ImageFont"]

a = Analysis(
    [os.path.join(SPECPATH, "engine_main.py")],
    # stubs 放最前面：打包 matplotlib 空殼（packaging/stubs/matplotlib），不是 venv 裡真的那個
    pathex=[os.path.join(SPECPATH, "stubs"), ROOT],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    excludes=["tkinter", "sounddevice", "PyQt5", "PyQt6", "PySide2", "PySide6"],
    noarchive=False,
)
# PyInstaller 內建的 matplotlib hook 一看到「matplotlib」就會從 venv 收進 mpl-data（約 10MB）並加上
# MPLCONFIGDIR runtime hook；空殼都用不到，濾掉。
a.datas = [d for d in a.datas if not d[0].startswith("matplotlib/")]
a.scripts = [s for s in a.scripts if "mplconfig" not in s[0] and "mpldata" not in s[0]]
pyz = PYZ(a.pure)
exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name="engine",
    console=True,
    upx=False,
    target_arch=None,  # 原生（本機 arm64）
    codesign_identity=None,
    entitlements_file=None,
)
coll = COLLECT(exe, a.binaries, a.datas, strip=False, upx=False, name="engine")
