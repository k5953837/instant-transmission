// logo 渲染工具（唯一一份）：SVG 母版 → PNG／PDF／預覽圖／App 圖示（.icns）。
// 放在 assets/logo 是因為 SVG 母版在這裡、build_shell.sh 與 export.sh 都從這裡取用。
// 用法：
//   render png <svg> <out.png> <像素> [背景 #RRGGBB，省略＝透明]
//   render pdf <svg> <out.pdf> <邊長 pt>
//   render sheet <out.png> <svg:標題>...   （把多個 svg 在淺／深底各排一次，用來看選單列字形）
//   render appicon <像素> <out.png> [logo 資料夾]   （單一尺寸的 app 圖示，與 icns 同一條渲染路徑）
//   render icns <out.icns> [logo 資料夾]            （整組 iconset 交給 iconutil；logo 資料夾預設＝本檔所在資料夾）
//
// 渲染路徑：SVG → NSImage（_NSSVGImageRep，macOS 26 實測可用）→ 畫進指定像素的點陣圖。
// 沒有另外用 CoreGraphics 重畫一份幾何，所以改 logo 只需要改 SVG（build_logo.py 產生）。
// 尺寸分流（唯一一處，pickMark）：像素 ≤ 64 用 mark-simple.svg（粗框、少線、人像放大，16／32 px 才看得清），其餘用 mark.svg。
// SVG 母版本身就含 macOS 圖示格線：1024 畫布、圓角方塊本體 824 px、四周各留 100 px 透明邊。
import AppKit

func bitmap(_ w: Int, _ h: Int) -> NSBitmapImageRep {
    NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
}
func fail(_ msg: String) -> Never {
    fputs(msg + "\n", stderr)
    exit(1)
}
// 讀 SVG；CoreSVG 解析不了時 NSImage 會退成空的點陣表示、畫出來是一張空白圖，所以要確認真的有 SVG 表示
func load(_ p: String) -> NSImage {
    guard let i = NSImage(contentsOf: URL(fileURLWithPath: p)),
          i.representations.contains(where: { String(describing: type(of: $0)).contains("SVG") })
    else { fail("讀不到 SVG 或 CoreSVG 無法解析：\(p)") }
    return i
}
let defaultLogoDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
// 依像素挑母版：≤ 64 用簡化版，其餘用完整版
func pickMark(_ pixels: Int, _ logoDir: String) -> NSImage {
    load("\(logoDir)/" + (pixels <= 64 ? "mark-simple.svg" : "mark.svg"))
}
// 把 app 圖示畫成 pixels×pixels 的 PNG 資料（1 點 = 1 像素）
func renderAppIcon(_ pixels: Int, _ logoDir: String) -> Data {
    let rep = bitmap(pixels, pixels)
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    pickMark(pixels, logoDir).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
func color(_ hex: String) -> NSColor {
    let v = UInt32(hex.dropFirst(), radix: 16)!
    return NSColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
}
func png(_ rep: NSBitmapImageRep, _ path: String) {
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
func draw(_ img: NSImage, in r: NSRect, tint: NSColor? = nil) {
    if let t = tint {   // 模擬 template：用 alpha 當遮罩上色
        let m = NSImage(size: r.size, flipped: false) { rr in
            img.draw(in: rr); t.set(); rr.fill(using: .sourceAtop); return true }
        m.draw(in: r)
    } else { img.draw(in: r) }
}

let a = CommandLine.arguments
switch a.count > 1 ? a[1] : "" {
case "png":
    let px = Int(a[4])!
    let rep = bitmap(px, px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    if a.count > 5 { color(a[5]).set(); NSRect(x: 0, y: 0, width: px, height: px).fill() }
    draw(load(a[2]), in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    png(rep, a[3])
case "pdf":
    let pt = CGFloat(Double(a[4])!)
    var box = CGRect(x: 0, y: 0, width: pt, height: pt)
    guard let ctx = CGContext(URL(fileURLWithPath: a[3]) as CFURL, mediaBox: &box, nil) else { fail("無法建立 PDF：\(a[3])") }
    ctx.beginPDFPage(nil)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    load(a[2]).draw(in: NSRect(x: 0, y: 0, width: pt, height: pt))
    NSGraphicsContext.restoreGraphicsState()
    ctx.endPDFPage(); ctx.closePDF()
case "sheet":
    // 每個字形：@1x(18px)、@2x(36px)，淺底／深底，並放大 8 倍給人看細節
    let items = a[3...].map { s -> (NSImage, String) in let p = s.split(separator: ":", maxSplits: 1); return (load(String(p[0])), String(p[1])) }
    let cell = 160, W = cell * items.count, H = cell * 2 + 0
    let rep = bitmap(W, H)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    for (row, (bg, fg)) in [("#ECECEC", "#1C1C1E"), ("#2A2A2C", "#F2F2F7")].enumerated() {
        let y0 = CGFloat(H - (row + 1) * cell)
        color(bg).set(); NSRect(x: 0, y: y0, width: CGFloat(W), height: CGFloat(cell)).fill()
        for (i, (img, _)) in items.enumerated() {
            let x0 = CGFloat(i * cell)
            draw(img, in: NSRect(x: x0 + 16, y: y0 + 50, width: 96, height: 96), tint: color(fg))   // 放大 ≈5.3 倍
            draw(img, in: NSRect(x: x0 + 20, y: y0 + 14, width: 18, height: 18), tint: color(fg))   // 1x
            draw(img, in: NSRect(x: x0 + 60, y: y0 + 8, width: 36, height: 36), tint: color(fg))    // 2x（實際 36 px）
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    png(rep, a[2])
case "appicon":
    let px = Int(a[2])!
    try! renderAppIcon(px, a.count > 4 ? a[4] : defaultLogoDir).write(to: URL(fileURLWithPath: a[3]))
case "icns":
    let outPath = a[2], logoDir = a.count > 3 ? a[3] : defaultLogoDir
    let iconset = NSTemporaryDirectory() + "AppIcon-\(ProcessInfo.processInfo.processIdentifier).iconset"
    try? FileManager.default.removeItem(atPath: iconset)
    try! FileManager.default.createDirectory(atPath: iconset, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: iconset) }
    // 每個不同的像素尺寸只渲染一次（32 既是 16@2x 也是 32@1x，其餘同理），再以 @1x／@2x 兩個名字各寫一份
    var cache: [Int: Data] = [:]
    func data(_ px: Int) -> Data {
        if let d = cache[px] { return d }
        let d = renderAppIcon(px, logoDir); cache[px] = d; return d
    }
    for base in [16, 32, 128, 256, 512] {
        try! data(base).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base).png"))
        try! data(base * 2).write(to: URL(fileURLWithPath: "\(iconset)/icon_\(base)x\(base)@2x.png"))
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    p.arguments = ["-c", "icns", iconset, "-o", outPath]
    try! p.run(); p.waitUntilExit()
    if p.terminationStatus != 0 { fail("iconutil 失敗（\(p.terminationStatus)）") }
default:
    fputs("用法：render png|pdf|sheet|appicon|icns …\n", stderr); exit(2)
}
