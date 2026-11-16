"""虛擬鏡頭子程序（獨立模組）。

刻意只 import os／fcntl／numpy／pyvirtualcam／shared_memory：spawn 出來的子程序 unpickle
target 時只會載入本模組，不用連帶載入 cv2／mediapipe／fx。
"""

from __future__ import annotations

import fcntl
import os
from multiprocessing import shared_memory

import numpy as np
import pyvirtualcam

# 子程序整個生命週期持有這把 flock，並把自己的 pid 寫在檔案裡。
# 不管子程序怎麼死（含 kill -9），核心都會放掉鎖，所以「鎖被持有」＝「虛擬鏡頭子程序還活著」，
# 不需要靠 pidfile、ps 指令列或 pid 重複使用來猜（見 instant_transmission 的 _kill_stale_worker）。
VCAM_LOCK = "/tmp/instant_transmission_vcam.lock"


def _vcam_worker(shm_name, w, h, fps, lock, stop, status):
    """獨立程序：從共享記憶體拿最新畫面送進 OBS Virtual Camera。

    送畫面的節奏（sleep_until_next_frame）跟鏡頭擷取、手勢偵測分開，主迴圈偶爾慢一點也不會讓 Meet 掉幀。
    """
    fd = os.open(VCAM_LOCK, os.O_RDWR | os.O_CREAT, 0o644)  # fd 刻意不關，直到程序結束
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        # 另一個子程序剛好搶先佔住（呼叫端清殘留與啟動之間的競爭）
        status.put(("err", "另一個虛擬鏡頭子程序正在執行"))
        return
    os.ftruncate(fd, 0)
    os.write(fd, str(os.getpid()).encode())

    shm = shared_memory.SharedMemory(name=shm_name)
    buf = np.ndarray((h, w, 3), np.uint8, buffer=shm.buf)
    frame = np.empty_like(buf)
    try:
        cam = pyvirtualcam.Camera(w, h, fps, fmt=pyvirtualcam.PixelFormat.BGR, backend="obs")
    except Exception as e:  # noqa: BLE001
        status.put(("err", str(e)))
        shm.close()
        return
    status.put(("ok", cam.device))
    parent = os.getppid()
    with cam:
        # 主程式掛掉（關終端機、被 kill）就自己結束，避免 Meet 上卡著一張凍結畫面
        while not stop.is_set() and os.getppid() == parent:
            # 有逾時：主程式若在握著鎖時被 kill -9，這裡才不會永遠卡住、跑不到上面的存活檢查
            if lock.acquire(timeout=0.2):
                try:
                    np.copyto(frame, buf)
                finally:
                    lock.release()
            cam.send(frame)
            cam.sleep_until_next_frame()
    shm.close()
