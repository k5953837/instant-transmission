// 產生 App 圖示：直接讀 assets/logo 的 SVG 母版，用 NSImage（CoreSVG）渲染成 .icns。
// 用法：swift app/make_icon.swift <輸出的 .icns 路徑> [logo 資料夾，預設 <repo>/assets/logo]
//
// 渲染路徑：SVG → NSImage（_NSSVGImageRep，macOS 26 實測可用）→ 逐尺寸畫進指定像素的點陣圖。
// 沒有另外用 CoreGraphics 重畫一份幾何，所以改 logo 只需要改 SVG（assets/logo/build_logo.py 產生）。
// 尺寸分流：像素 ≤ 64 用 mark-simple.svg（粗框、少線、人像放大，16／32 px 才看得清），其餘用 mark.svg。
// SVG 母版本身就含 macOS 圖示格線：1024 畫布、圓角方塊本體 824 px、四周各留 100 px 透明邊。
// 組成 .iconset 後交給 iconutil。
import AppKit

let args = CommandLine.arguments
let outPath = args.count > 1 ? args[1] : "AppIcon.icns"
let defaultLogoDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("assets/logo").path
let logoDir = args.count > 2 ? args[2] : defaultLogoDir

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}

func loadSVG(_ name: String) -> NSImage {
    let path = "\(logoDir)/\(name)"
    guard let img = NSImage(contentsOf: URL(fileURLWithPath: path)),
          img.representations.contains(where: { String(describing: type(of: $0)).contains("SVG") })
    else { fail("讀不到 SVG 母版或 CoreSVG 無法解析：\(path)") }
    return img
}
let full = loadSVG("mark.svg")
let simple = loadSVG("mark-simple.svg")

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
    NSGraphicsContext.current?.imageInterpolation = .high
    (pixels <= 64 ? simple : full).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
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
