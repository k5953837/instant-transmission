// 產生 App 圖示：強色漸層圓角方塊 + 白色 SF Symbol hand.point.up.left.fill。
// 用法：swift app/make_icon.swift <輸出的 .icns 路徑>
// 做法：每個尺寸直接畫在指定像素的點陣圖上（不依賴螢幕 scale），組成 .iconset 後交給 iconutil。
import AppKit

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"
let iconset = NSTemporaryDirectory() + "AppIcon-\(ProcessInfo.processInfo.processIdentifier).iconset"
try? FileManager.default.removeItem(atPath: iconset)
try! FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)

func render(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)  // 1 點 = 1 像素
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(pixels)
    // macOS 圖示慣例：圖案外留約 10% 邊
    let box = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let path = NSBezierPath(roundedRect: box, xRadius: box.width * 0.2237, yRadius: box.width * 0.2237)
    NSGradient(starting: NSColor(red: 0.58, green: 0.27, blue: 0.98, alpha: 1),
               ending: NSColor(red: 0.98, green: 0.30, blue: 0.45, alpha: 1))!.draw(in: path, angle: -60)
    if let sym = NSImage(systemSymbolName: "hand.point.up.left.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .semibold)) {
        let white = NSImage(size: sym.size, flipped: false) { r in
            sym.draw(in: r); NSColor.white.set(); r.fill(using: .sourceAtop); return true }
        let w = sym.size.width, h = sym.size.height
        white.draw(in: NSRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h))
    } else {
        FileHandle.standardError.write(Data("找不到 SF Symbol hand.point.up.left.fill\n".utf8))
        try? FileManager.default.removeItem(atPath: iconset)
        exit(1)
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(pixels: base).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base).png"))
    try! render(pixels: base * 2).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset, "-o", outPath]
try! p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(atPath: iconset)
exit(p.terminationStatus)
