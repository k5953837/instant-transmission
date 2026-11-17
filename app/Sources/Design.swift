import AppKit

// MARK: - 設計語彙
//
// 原則：選單與 HUD 的底都是系統原生（毛玻璃、系統字型）；漫畫感只放在 HUD 左邊那一格「漫畫分格」（MangaTileView）。
// 其他地方只用不透明的深／淺文字色，不依賴毛玻璃底下是什麼（視窗截圖時底下沒有桌布，背景會變成灰色，
// 半透明的 labelColor 對比會掉到 3:1 以下）。

enum Palette {
    /// 依淺／深色外觀取色。
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }
    static func hex(_ v: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
    }

    /// 墨黑與紙白：與 logo、fx_manga.py 的 INK／PAPER 同值；漫畫分格在淺／深色模式都是同一組，不隨外觀變。
    static let ink = hex(0x000000)
    static let paper = hex(0xFFFFFF)

    /// HUD：毛玻璃上再蓋一層薄薄的底色，讓文字對比不取決於桌布。
    static let hudScrim = dynamic(light: hex(0xFFFFFF, alpha: 0.42), dark: hex(0x000000, alpha: 0.46))
    static let hudText = dynamic(light: hex(0x111114), dark: hex(0xF5F5F7))
    static let hudSubtext = dynamic(light: hex(0x34343A), dark: hex(0xD8D8DE))
    static let keycapFill = dynamic(light: hex(0x000000, alpha: 0.08), dark: hex(0xFFFFFF, alpha: 0.14))
    static let keycapStroke = dynamic(light: hex(0x000000, alpha: 0.28), dark: hex(0xFFFFFF, alpha: 0.34))

    /// 選單裡自己畫的說明列（錯誤的下一步、底部提示）：不透明，主要資訊與次要資訊靠字級區分、不靠變淡。
    static let noteText = dynamic(light: hex(0x1D1D1F), dark: hex(0xF2F2F7))
    static let footerText = dynamic(light: hex(0x2C2C30), dark: hex(0xDADADF))
}

// MARK: - 不吃毛玻璃的 view／label

/// 毛玻璃（NSVisualEffectView）裡的文字預設會被「vibrancy」處理成半透明的亮色，
/// 換了桌布對比就跟著變。要保證對比的文字一律用這兩個類別關掉。
final class FlatLabel: NSTextField {
    override var allowsVibrancy: Bool { false }

    /// 單行、不吃毛玻璃的標籤（字型與顏色一次設好）。
    static func single(_ text: String, font: NSFont, color: NSColor) -> FlatLabel {
        let l = FlatLabel(labelWithString: text)
        l.font = font
        l.textColor = color
        return l
    }
}
final class FlatStackView: NSStackView {
    override var allowsVibrancy: Bool { false }
}

// MARK: - 選單列字形（template）與 HUD 共用

enum MenubarGlyph: String, CaseIterable {
    case standby, live, gone, error

    /// 測試／離屏渲染時沒有 app bundle，可指到 assets/logo/menubar。
    static var resourceDirOverride: URL?

    private static var cache: [MenubarGlyph: NSImage] = [:]
    private static var fallbackCache: [MenubarGlyph: NSImage] = [:]

    /// 讀 Contents/Resources/<名稱>.pdf（向量，18×18 pt）。找不到時回 nil，呼叫端退回 SF Symbol。
    var image: NSImage? {
        if let c = Self.cache[self] { return c }
        let url = Self.resourceDirOverride?.appendingPathComponent("\(rawValue).pdf")
            ?? Bundle.main.url(forResource: rawValue, withExtension: "pdf")
        guard let url, let img = NSImage(contentsOf: url) else { return nil }
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = true
        Self.cache[self] = img
        return img
    }

    /// 所有畫字形的地方都用這個：找不到 PDF（例如沒打包資源）時退回同語意的 SF Symbol，不會畫成空白。
    var imageOrFallback: NSImage? {
        if let img = image { return img }
        if let c = Self.fallbackCache[self] { return c }
        let name: String
        switch self {
        case .standby: name = "person"
        case .live: name = "person.fill"
        case .gone: name = "person.crop.circle.dashed"
        case .error: name = "exclamationmark.triangle"
        }
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        img.isTemplate = true
        Self.fallbackCache[self] = img
        return img
    }
}

// MARK: - 漫畫分格（HUD 唯一的漫畫重點）

/// 一格漫畫：紙白底、放射狀集中線、中間一圈留白托住 logo 字形、粗墨框。
/// 集中線是固定角度表（不是亂數），每次畫都一樣；字形直接用選單列的 PDF（同一份資產）。
final class MangaTileView: NSView {
    static let side: CGFloat = 84
    private let glyph: MenubarGlyph

    init(glyph: MenubarGlyph) {
        self.glyph = glyph
        super.init(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }
    override var allowsVibrancy: Bool { false }

    /// 每條集中線：(中心角偏移 0…1 個間距, 半寬角度)。長短交錯，看起來像手畫、其實固定。
    static let wedges: [(offset: CGFloat, half: CGFloat)] = [
        (0.00, 0.085), (0.12, 0.050), (-0.10, 0.100), (0.05, 0.060), (-0.04, 0.090), (0.14, 0.055),
        (-0.12, 0.095), (0.02, 0.070), (0.10, 0.100), (-0.06, 0.050), (0.08, 0.085), (-0.14, 0.065),
        (0.04, 0.095), (-0.02, 0.055), (0.12, 0.090), (-0.08, 0.070),
    ]

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        let radius: CGFloat = 19
        let clip = NSBezierPath(roundedRect: b, xRadius: radius, yRadius: radius)

        ctx.saveGState()
        clip.addClip()
        Palette.paper.setFill()
        b.fill()

        // 集中線：尖端朝中心，往外變寬
        let c = NSPoint(x: b.midX, y: b.midY)
        let n = Self.wedges.count
        let tip: CGFloat = 30, far: CGFloat = 80
        Palette.ink.setFill()
        for (i, w) in Self.wedges.enumerated() {
            let a = (CGFloat(i) + w.offset) / CGFloat(n) * 2 * .pi + 0.2
            let p = NSBezierPath()
            p.move(to: NSPoint(x: c.x + cos(a) * tip, y: c.y + sin(a) * tip))
            p.line(to: NSPoint(x: c.x + cos(a - w.half) * far, y: c.y + sin(a - w.half) * far))
            p.line(to: NSPoint(x: c.x + cos(a + w.half) * far, y: c.y + sin(a + w.half) * far))
            p.close()
            p.fill()
        }

        // 中間留白，字形放在上面
        let halo: CGFloat = 31
        Palette.paper.setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - halo, y: c.y - halo, width: halo * 2, height: halo * 2)).fill()
        ctx.restoreGState()

        if let img = glyph.imageOrFallback {
            let g: CGFloat = 54
            img.draw(in: NSRect(x: c.x - g / 2, y: c.y - g / 2, width: g, height: g),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }

        // 粗墨框（畫在最後，壓住集中線的邊緣）
        let frame = NSBezierPath(roundedRect: b.insetBy(dx: 1.75, dy: 1.75), xRadius: radius - 1.75, yRadius: radius - 1.75)
        frame.lineWidth = 3.5
        Palette.ink.setStroke()
        frame.stroke()
    }
}

// MARK: - 平衡換行

/// 回傳讓 `text` 在不增加行數的前提下最窄的寬度（最大不超過 maxWidth）：兩行的說明會被均分成兩行差不多長，
/// 不會出現最後一行只剩一個字（孤字）。單行文字直接回傳 maxWidth。
func balancedWidth(for text: String, font: NSFont, maxWidth: CGFloat) -> CGFloat {
    let attrs: [NSAttributedString.Key: Any] = [.font: font]
    func height(_ w: CGFloat) -> CGFloat {
        (text as NSString).boundingRect(with: NSSize(width: w, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs).height
    }
    let oneLine = height(100_000)
    guard oneLine > 0 else { return maxWidth }
    let lines = Int((height(maxWidth) / oneLine).rounded())
    guard lines > 1 else { return maxWidth }
    var lo = maxWidth / CGFloat(lines), hi = maxWidth
    for _ in 0..<14 {
        let mid = (lo + hi) / 2
        if Int((height(mid) / oneLine).rounded()) <= lines { hi = mid } else { lo = mid }
    }
    return min(maxWidth, ceil(hi) + 8)   // +6：留一點餘裕，避免 NSTextField 與 boundingRect 的換行位置差一點點就多出一行
}

extension NSTextField {
    /// 會換行、不可選取的說明文字（HUD、選單說明行、引導共用）。wrappingLabelWithString 預設可選取：
    /// 選單裡滑過會變 I 字游標、點了會反白，所以一律關掉。
    static func wrappingLabel(_ text: String, font: NSFont, color: NSColor, width: CGFloat,
                              alignment: NSTextAlignment = .natural, maxLines: Int = 0) -> NSTextField {
        let l = FlatLabel(wrappingLabelWithString: text)
        l.font = font
        l.textColor = color
        l.alignment = alignment
        l.maximumNumberOfLines = maxLines
        l.preferredMaxLayoutWidth = width
        l.isSelectable = false
        return l
    }

    /// 平衡斷行：把 preferredMaxLayoutWidth 縮到「不增加行數的最窄寬度」（最大 maxWidth），並量出文字在那個寬度下的大小。
    /// width＝平衡後的寬度、size＝文字實際大小；各呼叫端自己決定怎麼取整與擺放。
    @discardableResult
    func fitBalanced(maxWidth: CGFloat) -> (width: CGFloat, size: NSSize) {
        let f = font ?? .systemFont(ofSize: 14)
        let bw = balancedWidth(for: stringValue, font: f, maxWidth: maxWidth)
        preferredMaxLayoutWidth = bw
        let size = cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: bw, height: .greatestFiniteMagnitude)) ?? NSSize(width: bw, height: 17)
        return (bw, size)
    }
}
