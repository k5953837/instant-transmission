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

# 共享記憶體排版（主程式與子程序共用，所以放在這個輕量模組）：
#   [0]      stop 旗標（主程式寫 1＝請子程序結束）
#   [8..16)  seq（uint64）：已發佈的最新一幀序號；最新幀在槽 seq & 1
#   [16..)   兩個畫面槽，各 w*h*3 bytes
# 完全不用跨程序的鎖或 Event：寫入端把新幀寫進「不是最新」的那一槽，寫完才把 seq 加一；
# 讀取端複製前後各讀一次 seq，不一致（寫入端剛好繞回來蓋掉這一槽）就重讀。
# 因此任何一邊被 kill -9 都不可能讓另一邊卡在鎖上。
SHM_HEADER = 16


def shm_size(w, h):
    return SHM_HEADER + 2 * w * h * 3


def shm_views(buf, w, h):
    """回傳 (stop, seq, slots)：stop 是 uint8[1]、seq 是 uint64[1]、slots 是 (2, h, w, 3) 的 uint8 陣列。"""
    stop = np.ndarray((1,), np.uint8, buffer=buf, offset=0)
    seq = np.ndarray((1,), np.uint64, buffer=buf, offset=8)
    slots = np.ndarray((2, h, w, 3), np.uint8, buffer=buf, offset=SHM_HEADER)
    return stop, seq, slots


def _vcam_worker(shm_name, w, h, fps, status):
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
    stop, seq, slots = shm_views(shm.buf, w, h)
    frame = np.empty((h, w, 3), np.uint8)
    try:
        cam = pyvirtualcam.Camera(w, h, fps, fmt=pyvirtualcam.PixelFormat.BGR, backend="obs")
    except Exception as e:  # noqa: BLE001
        status.put(("err", str(e)))
        del stop, seq, slots  # numpy 視圖還抓著 shm.buf，先放掉才能 close
        shm.close()
        return
    status.put(("ok", cam.device))
    parent = os.getppid()
    with cam:
        last = None  # 上一次複製的 seq：沒有新幀就不用再複製，直接重送 frame
        # 主程式掛掉（關終端機、被 kill）就自己結束，避免 Meet 上卡著一張凍結畫面
        while not stop[0] and os.getppid() == parent:
            for _ in range(3):  # 複製期間 seq 變了＝可能被寫入端蓋到，重讀；連續 3 次也只是畫面偶爾撕裂一幀，照送
                s = int(seq[0])
                if s == last:
                    break
                np.copyto(frame, slots[s & 1])
                if int(seq[0]) == s:
                    last = s
                    break
            cam.send(frame)
            cam.sleep_until_next_frame()
    # numpy 視圖還抓著 shm.buf，先放掉才能 close（否則 BufferError）
    del stop, seq, slots
    shm.close()
