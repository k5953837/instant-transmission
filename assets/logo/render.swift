// 把 SVG 渲染成 PNG／PDF（只給預覽與匯出用；app 圖示由 app/make_icon.swift 在建置時渲染）。
// 用法：
//   render png <svg> <out.png> <像素> [背景 #RRGGBB，省略＝透明]
//   render pdf <svg> <out.pdf> <邊長 pt>
//   render sheet <out.png> <svg:標題>...   （把多個 svg 在淺／深底各排一次，用來看選單列字形）
import AppKit

func load(_ p: String) -> NSImage {
    guard let i = NSImage(contentsOf: URL(fileURLWithPath: p)) else { fputs("讀不到 \(p)\n", stderr); exit(1) }
    return i
}
func bitmap(_ w: Int, _ h: Int) -> NSBitmapImageRep {
    NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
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
    guard let ctx = CGContext(URL(fileURLWithPath: a[3]) as CFURL, mediaBox: &box, nil) else { exit(1) }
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
default:
    fputs("用法：render png|pdf|sheet …\n", stderr); exit(2)
}
