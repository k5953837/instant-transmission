"""PyInstaller 入口：凍結後的 engine 執行檔從這裡啟動。

freeze_support() 必須最先呼叫：vcam 子程序（multiprocessing spawn）會用同一個執行檔重新啟動，
freeze_support 偵測到子程序參數就直接跑子程序的工作並結束，不會往下跑 main()。
"""
import multiprocessing
import os
import sys


def _selftest_child(shm_name, size):
    # 定義在 freeze_support() 之前：子程序在 freeze_support 裡 unpickle target，
    # 此時 __main__ 必須已經有這個名字。
    from multiprocessing import shared_memory

    shm = shared_memory.SharedMemory(name=shm_name)
    shm.buf[0] = 42
    shm.close()


multiprocessing.freeze_support()


def _stub_matplotlib():
    """mediapipe 的 drawing_utils 在 import 時 `import matplotlib.pyplot`，但只有 plot_landmarks 會用到。
    engine 不畫圖，用空殼取代，省下約 20MB，也避免 PyInstaller 的 matplotlib runtime hook
    每次啟動把 MPLCONFIGDIR 指到新的暫存目錄、重建字型快取（實測每次啟動多約 7 秒）。"""
    import types

    for name in ("matplotlib", "matplotlib.pyplot"):
        sys.modules.setdefault(name, types.ModuleType(name))
    sys.modules["matplotlib"].pyplot = sys.modules["matplotlib.pyplot"]


def _selftest_spawn():
    """IT_SELFTEST_SPAWN=1：驗證凍結後的 spawn + shared_memory 可用（不碰任何鏡頭）。"""
    from multiprocessing import shared_memory

    ctx = multiprocessing.get_context("spawn")
    shm = shared_memory.SharedMemory(create=True, size=16)
    shm.buf[0] = 0
    try:
        p = ctx.Process(target=_selftest_child, args=(shm.name, 16))
        p.start()
        p.join(30)
        ok = p.exitcode == 0 and shm.buf[0] == 42
    finally:
        shm.close()
        shm.unlink()
    print("SELFTEST_SPAWN", "OK" if ok else "FAIL", flush=True)
    return 0 if ok else 1


if __name__ == "__main__":
    multiprocessing.set_start_method("spawn", force=True)
    if os.environ.get("IT_SELFTEST_SPAWN") == "1":
        sys.exit(_selftest_spawn())
    if getattr(sys, "frozen", False):
        _stub_matplotlib()
    from instant_transmission import main

    code = main()
    # main() 正常返回（含 Ctrl-C）後直接結束：避免直譯器收尾時 mediapipe 的 __del__ 噴
    # "Exception ignored ... TypeError" 雜訊（main 的 finally 已先關閉輸出與鏡頭）。
    sys.stdout.flush()
    sys.stderr.flush()
    os._exit(code or 0)  # 控制模式的結束代碼（2／3／1）要傳回外殼，見 docs/PROTOCOL.md
