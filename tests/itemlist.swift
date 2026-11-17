// 列出所有選單列圖示視窗（NSStatusItem；owner 是「控制中心」，視窗名 Item-N）的中繼資料，只印數字、不截圖。
// 用法：itemlist    每行：<視窗ID> <owner pid> <x> <y> <寬> <高> <onscreen 0|1>
// 選單列被擠滿時，App 的圖示視窗 x 是負的幾千、onscreen=0（截不到，screencapture -l 會失敗）。
// shots_ui.sh 啟動前後各列一次，多出來的那一個就是這次啟動的 App 圖示。
import CoreGraphics
import Foundation

let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]
for w in list {
    guard (w[kCGWindowName as String] as? String ?? "").hasPrefix("Item-") else { continue }
    let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
    let on = (w[kCGWindowIsOnscreen as String] as? Bool ?? false) ? 1 : 0
    print(w[kCGWindowNumber as String] ?? 0, w[kCGWindowOwnerPID as String] ?? 0,
          Int(b["X"] ?? 0), Int(b["Y"] ?? 0), Int(b["Width"] ?? 0), Int(b["Height"] ?? 0), on)
}
