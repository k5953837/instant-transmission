// 列出某個 pid 擁有的視窗（CGWindowList，不需要輔助使用權限）。
// 用法：winlist <pid>    每行：<視窗ID> <layer> <onscreen 0|1> <ondisplay 0|1> <x> <y> <寬> <高>
// ondisplay：視窗範圍與任一顯示器相交（選單列圖示被擠出螢幕時，圖示視窗 x 是負的幾千，ondisplay=0）。
import CoreGraphics
import Foundation

let pid = Int32(CommandLine.arguments.dropFirst().first ?? "") ?? -1
var ids = [CGDirectDisplayID](repeating: 0, count: 16)
var n: UInt32 = 0
CGGetActiveDisplayList(16, &ids, &n)
let displays = ids.prefix(Int(n)).map { CGDisplayBounds($0) }
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as! [[String: Any]]
for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
    let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
    let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
    let on = (w[kCGWindowIsOnscreen as String] as? Bool ?? false) ? 1 : 0
    let disp = displays.contains { $0.intersects(r) } ? 1 : 0
    print(w[kCGWindowNumber as String] as? Int ?? 0, w[kCGWindowLayer as String] as? Int ?? 0, on, disp,
          Int(r.minX), Int(r.minY), Int(r.width), Int(r.height))
}
