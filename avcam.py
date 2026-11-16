"""用 AVFoundation 直接依「名稱」開鏡頭（OpenCV 的編號在裝了 OBS 後會亂掉，甚至會開到 OBS 自己）。"""
from __future__ import annotations

import threading

import AVFoundation as AV
import CoreMedia
import libdispatch
import numpy as np
import objc
import Quartz
from Foundation import NSObject

_Proto = objc.protocolNamed("AVCaptureVideoDataOutputSampleBufferDelegate")


class _Sink(NSObject, protocols=[_Proto]):
    def init(self):
        self = objc.super(_Sink, self).init()
        self.cond = threading.Condition()
        self.frame = None
        self.seq = 0
        return self

    def captureOutput_didOutputSampleBuffer_fromConnection_(self, _out, sbuf, _conn):
        pb = CoreMedia.CMSampleBufferGetImageBuffer(sbuf)
        if pb is None:
            return
        Quartz.CVPixelBufferLockBaseAddress(pb, 1)
        try:
            h = Quartz.CVPixelBufferGetHeight(pb)
            w = Quartz.CVPixelBufferGetWidth(pb)
            bpr = Quartz.CVPixelBufferGetBytesPerRow(pb)
            raw = Quartz.CVPixelBufferGetBaseAddress(pb).as_buffer(bpr * h)
            arr = np.frombuffer(raw, np.uint8).reshape(h, bpr)[:, : w * 4].reshape(h, w, 4)[..., :3].copy()
        finally:
            Quartz.CVPixelBufferUnlockBaseAddress(pb, 1)
        with self.cond:
            self.frame = arr
            self.seq += 1
            self.cond.notify_all()


def video_devices():
    return list(AV.AVCaptureDevice.devicesWithMediaType_(AV.AVMediaTypeVideo))


class AVCamera:
    """cap = AVCamera("MacBook")；ok, frame = cap.read()（BGR, 跟 cv2.VideoCapture 一樣的介面）"""

    def __init__(self, name_contains: str, width=1280, height=720):
        devs = [d for d in video_devices() if name_contains.lower() in str(d.localizedName()).lower()]
        if not devs:
            raise RuntimeError(f"找不到名稱含「{name_contains}」的鏡頭")
        self.device = devs[0]
        self.name = str(self.device.localizedName())
        inp, err = AV.AVCaptureDeviceInput.deviceInputWithDevice_error_(self.device, None)
        if inp is None:
            raise RuntimeError(f"開不了鏡頭 {self.name}：{err}")
        self.session = AV.AVCaptureSession.alloc().init()
        preset = AV.AVCaptureSessionPreset1280x720 if (width, height) == (1280, 720) else AV.AVCaptureSessionPresetHigh
        if self.session.canSetSessionPreset_(preset):
            self.session.setSessionPreset_(preset)
        self.session.addInput_(inp)
        out = AV.AVCaptureVideoDataOutput.alloc().init()
        out.setVideoSettings_({Quartz.kCVPixelBufferPixelFormatTypeKey: Quartz.kCVPixelFormatType_32BGRA})
        out.setAlwaysDiscardsLateVideoFrames_(True)
        self.sink = _Sink.alloc().init()
        self.queue = libdispatch.dispatch_queue_create(b"avcam", None)
        out.setSampleBufferDelegate_queue_(self.sink, self.queue)
        self.session.addOutput_(out)
        self.session.startRunning()
        self._last = 0

    def read(self, timeout=2.0):
        with self.sink.cond:
            ok = self.sink.cond.wait_for(lambda: self.sink.seq != self._last, timeout)
            if not ok or self.sink.frame is None:
                return False, None
            self._last = self.sink.seq
            return True, self.sink.frame

    def release(self):
        self.session.stopRunning()
