import AppKit
import Synchronization

// MARK: - 原生預覽
//
// 引擎在控制模式把「虛擬鏡頭輸出的那一幀」縮小後寫進記憶體映射檔（docs/PROTOCOL.md「預覽共享檔」），這裡是讀取端與畫面：
//   PreviewReader  —— mmap 唯讀、雙槽＋seq 前後驗證（撕裂就丟）。不依賴 AppKit 視窗、TestHooks 或 AppDelegate，
//                      離屏渲染測試與「真引擎讀取檢查」用的是同一份程式。
//   PreviewFeed    —— 15 fps 計時器（.common 模式：選單開著、視窗縮放時也照走），把新的一幀推給所有已登記的畫面。
//   PreviewPanelView —— 畫面＋狀態列（狀態字、字形、集氣進度條）；預覽視窗與第一次使用引導共用同一個 view。
//   PreviewWindowController —— 標題「瞬間移動 預覽」的原生視窗：可縮放、保持畫面比例；不啟動 App、不留 Dock 圖示。
//
// 視覺：視窗本身是系統原生（標題列、系統字型、不透明文字色）；畫面外沒有任何裝飾。
// 漫畫感只留給引導第 3 步「成功」的那一個瞬間（BurstBackdropView），預覽視窗本身不放。

// MARK: - 狀態碼（docs/PROTOCOL.md 槽內 state）

enum PreviewStatus {
    /// 狀態碼 → (狀態字, 字形)。字形沿用選單列的語彙：輸出中＝live、消失＝gone、倒數／等待＝standby。
    static func describe(state: UInt32, countdown: UInt32) -> (text: String, glyph: MenubarGlyph) {
        switch state {
        case 0: return ("輸出中", .live)
        case 1: return ("集氣中", .live)
        case 2: return ("消失中", .gone)
        case 3: return ("已消失", .gone)
        case 4: return ("出現中", .live)
        case 5: return (countdown > 0 ? "倒數 \(countdown)" : "拍攝背景中", .standby)
        default: return ("輸出中", .live)
        }
    }
    static let waiting = "等待畫面…"
}

// MARK: - 一幀

struct PreviewFrame {
    let seq: UInt64
    let state: UInt32
    let progress: Float
    let countdown: UInt32
    let tsMs: UInt64
    let width: Int
    let height: Int
    let image: CGImage
}

// MARK: - 讀取端（mmap）

final class PreviewReader {
    let path: String
    let width: Int
    let height: Int
    private let stride: Int
    private let slotSize: Int
    private let headerSize: Int
    private let base: UnsafeMutableRawPointer
    private let length: Int
    private let inode: UInt64
    /// 最後一次接受的 seq；seq 沒增加就沒有新畫面。
    private(set) var lastSeq: UInt64 = 0
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// 開檔、驗證檔頭（magic／版本／格式／尺寸與檔案大小互相吻合）、mmap。任何一項不對回 nil，且不會留下映射。
    init?(path: String) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }   // mmap 之後不需要保留 fd；檔案被引擎 unlink 後映射仍有效
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 64 else { return nil }
        let len = Int(st.st_size)
        guard let p = mmap(nil, len, PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else { return nil }

        func u32(_ off: Int) -> Int { Int(p.load(fromByteOffset: off, as: UInt32.self)) }
        let ok = u32(0) == 0x5650_5449          // 'I','T','P','V'（little-endian）
            && u32(4) == 1                      // version
            && u32(20) == 1                     // BGRA8888
        let w = u32(8), h = u32(12), stride = u32(16), slot = u32(24), header = u32(28)
        guard ok, w > 0, h > 0, w <= 8192, h <= 8192, stride == w * 4, slot == 32 + stride * h,
              header == 64, len >= header + 2 * slot else {
            munmap(p, len)
            return nil
        }
        self.path = path
        base = p
        length = len
        width = w; height = h; self.stride = stride; slotSize = slot; headerSize = header
        inode = UInt64(st.st_ino)
    }

    deinit { munmap(base, length) }

    /// 共享檔還在原處（沒被 unlink、沒被換成新檔）。引擎 `preview off`／結束會刪檔：映射還讀得到，但不會再有新畫面。
    var fileStillThere: Bool {
        var st = stat()
        return stat(path, &st) == 0 && UInt64(st.st_ino) == inode
    }

    private func loadSeq() -> UInt64 { base.load(fromByteOffset: 32, as: UInt64.self) }

    /// 讀一幀（PROTOCOL.md 讀取端四步）。沒有新畫面（seq 為 0 或沒變）或連續撕裂都回 nil，下一個計時器再來。
    func readFrame() -> PreviewFrame? {
        for _ in 0..<3 {
            let s1 = loadSeq()
            if s1 == 0 || s1 == lastSeq { return nil }
            let slot = base + headerSize + Int(s1 & 1) * slotSize
            let state = slot.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            let progress = slot.loadUnaligned(fromByteOffset: 4, as: Float.self)
            let countdown = slot.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            let ts = slot.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
            let byteCount = stride * height
            var pixels = Data(count: byteCount)
            pixels.withUnsafeMutableBytes { dst in
                _ = memcpy(dst.baseAddress!, slot + 32, byteCount)
            }
            atomicMemoryFence(ordering: .acquiring)   // 讓上面的讀取不會被排到下面的重讀之後
            let s2 = loadSeq()
            if s2 != s1 { continue }                   // 寫入端可能已繞回來蓋掉這一槽：撕裂，丟掉重讀
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                    space: Self.colorSpace,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { return nil }
            lastSeq = s1
            return PreviewFrame(seq: s1, state: state, progress: progress, countdown: countdown, tsMs: ts,
                                width: width, height: height, image: image)
        }
        return nil
    }
}

// MARK: - 計時器與分送

final class PreviewFeed {
    static let fps: Double = 15
    private(set) var reader: PreviewReader?
    private var timer: Timer?
    private let sinks = NSHashTable<PreviewPanelView>.weakObjects()
    private(set) var latest: PreviewFrame?
    private var lastAdvance = Date()
    private var lastLoggedBucket: UInt64 = 0
    /// 每個 seq 區段（15 幀）第一次接受時回報一次（測試鉤子用；第一幀也算）。
    var onFrameLogged: ((UInt64) -> Void)?

    var isAttached: Bool { reader != nil }
    /// 目前畫面的長寬比（取自事件的 w／h；尚未連上時 16:9）。
    var aspect: CGFloat {
        guard let r = reader else { return 16.0 / 9.0 }
        return CGFloat(r.width) / CGFloat(r.height)
    }

    /// 每次收到 `preview on:true` 都重新開檔＋mmap（引擎每次開預覽都換新檔，舊映射只會停在最後一幀）。
    @discardableResult
    func attach(path: String) -> Bool {
        stopTimer()
        reader = PreviewReader(path: path)
        latest = nil
        lastLoggedBucket = 0
        lastAdvance = Date()
        guard reader != nil else {
            NSLog("preview: 無法讀取預覽共享檔 %@", path)
            sinks.allObjects.forEach { $0.reset() }
            return false
        }
        startTimer()
        tick()
        return true
    }

    /// `preview on:false`、引擎結束：放掉映射、畫面回到「等待畫面…」。
    func detach() {
        stopTimer()
        reader = nil
        latest = nil
        sinks.allObjects.forEach { $0.reset() }
    }

    func register(_ view: PreviewPanelView) {
        sinks.add(view)
        if let f = latest { view.apply(f) } else { view.reset() }
    }
    func unregister(_ view: PreviewPanelView) { sinks.remove(view) }

    private func startTimer() {
        let t = Timer(timeInterval: 1.0 / Self.fps, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)   // 選單追蹤、視窗縮放（非 default 模式）時也要繼續更新
        timer = t
    }
    private func stopTimer() { timer?.invalidate(); timer = nil }

    /// 讀一次（計時器每 1/15 秒呼叫；測試也能直接呼叫）。
    func tick() {
        guard let r = reader else { return }
        if let f = r.readFrame() {
            latest = f
            lastAdvance = Date()
            for v in sinks.allObjects { v.apply(f) }
            if f.seq / 15 >= lastLoggedBucket {
                lastLoggedBucket = f.seq / 15 + 1
                TestHooks.log("EVENT preview_frame \(f.seq)")
                onFrameLogged?(f.seq)
            }
        } else {
            // 超過 2 秒沒新畫面（鏡頭沒畫面、檔案被引擎刪掉）：保留最後一張、狀態列改顯示「等待畫面…」
            let stale = Date().timeIntervalSince(lastAdvance) > 2 || !r.fileStillThere
            for v in sinks.allObjects { v.setStale(stale) }
        }
    }
}

// MARK: - 畫面（只畫圖與倒數；沒有進度條）

final class PreviewImageView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    var countdown: UInt32 = 0 { didSet { if countdown != oldValue { needsDisplay = true } } }
    var showsCountdown = false { didSet { if showsCountdown != oldValue { needsDisplay = true } } }
    var waiting = true { didSet { if waiting != oldValue { needsDisplay = true } } }

    override var allowsVibrancy: Bool { false }
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        NSColor.black.setFill()
        bounds.fill()
        var shown = bounds
        if let img = image {
            // 等比例放進去（視窗被縮放成別的比例時上下／左右留黑，不拉伸）
            let scale = min(bounds.width / CGFloat(img.width), bounds.height / CGFloat(img.height))
            let w = CGFloat(img.width) * scale, h = CGFloat(img.height) * scale
            shown = NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
            ctx.interpolationQuality = .high
            ctx.draw(img, in: shown)   // 非翻轉座標，CGContext.draw 直立
        }
        if showsCountdown { drawCountdown(in: shown) }
        if waiting || image == nil { drawCentered(PreviewStatus.waiting, size: max(13, bounds.height * 0.06), weight: .medium, in: bounds) }
    }

    /// 倒數：整張壓暗、中間一個大數字（白字黑邊，疊在任何畫面上都讀得到）、下面一句「請離開畫面」。
    private func drawCountdown(in r: NSRect) {
        NSColor.black.withAlphaComponent(0.42).setFill()
        r.fill()
        let digitSize = r.height * 0.5
        let text = countdown > 0 ? "\(countdown)" : "拍攝中"
        let isDigit = countdown > 0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: isDigit ? digitSize : digitSize * 0.38, weight: .heavy),
            .foregroundColor: NSColor.white,
            .strokeColor: NSColor.black,
            .strokeWidth: -5,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        let origin = NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2 + (isDigit ? r.height * 0.06 : 0))
        s.draw(at: origin)
        if isDigit {
            drawCentered("請離開畫面", size: max(13, r.height * 0.075), weight: .bold,
                         in: NSRect(x: r.minX, y: r.minY + r.height * 0.07, width: r.width, height: r.height * 0.12))
        }
    }

    private func drawCentered(_ text: String, size: CGFloat, weight: NSFont.Weight, in r: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: NSColor.white,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let sz = s.size()
        s.draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2))
    }
}

// MARK: - 集氣進度條

final class ChargeBarView: NSView {
    var progress: CGFloat = 0 { didSet { if progress != oldValue { needsDisplay = true } } }
    override var allowsVibrancy: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: 120, height: 8) }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let r = bounds.insetBy(dx: 0.5, dy: 0.5)
            let track = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
            Palette.keycapFill.setFill()
            track.fill()
            Palette.keycapStroke.setStroke()
            track.lineWidth = 1
            track.stroke()
            let p = max(0, min(1, progress))
            if p > 0 {
                // 填色用不透明的主要文字色；最短也畫出一個圓頭，讓「有在集氣」看得出來
                let w = max(r.height, r.width * p)
                Palette.hudText.setFill()
                NSBezierPath(roundedRect: NSRect(x: r.minX, y: r.minY, width: w, height: r.height),
                             xRadius: r.height / 2, yRadius: r.height / 2).fill()
            }
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

// MARK: - 狀態列（字形＋狀態字＋集氣進度條）

final class PreviewStatusStrip: NSView {
    static let height: CGFloat = 40
    private let glyph = NSImageView()
    private let label = FlatLabel(labelWithString: PreviewStatus.waiting)
    private let chargeLabel = FlatLabel(labelWithString: "集氣")
    let bar = ChargeBarView()
    /// 左右內縮：視窗版 14；引導版畫面本身已內縮，狀態列貼齊畫面邊。
    var sideMargin: CGFloat = 14 { didSet { needsLayout = true } }

    override var allowsVibrancy: Bool { false }
    override var isFlipped: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        glyph.contentTintColor = Palette.hudText
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = Palette.hudText
        label.lineBreakMode = .byClipping
        chargeLabel.font = .systemFont(ofSize: 12)
        chargeLabel.textColor = Palette.hudSubtext
        for v in [glyph, label, chargeLabel, bar] as [NSView] { addSubview(v) }
        set(text: PreviewStatus.waiting, glyph: .standby, progress: 0)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(text: String, glyph g: MenubarGlyph, progress: CGFloat) {
        label.stringValue = text
        glyph.image = g.image
        bar.progress = progress
        setAccessibilityLabel("狀態：\(text)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let m = sideMargin
        glyph.frame = NSRect(x: m, y: (h - 18) / 2, width: 18, height: 18)
        label.sizeToFit()
        label.frame = NSRect(x: m + 26, y: (h - label.frame.height) / 2, width: min(label.frame.width, max(0, bounds.width - m - 26 - 190)), height: label.frame.height)
        let barW: CGFloat = 110
        bar.frame = NSRect(x: bounds.width - m - barW, y: (h - 8) / 2, width: barW, height: 8)
        chargeLabel.sizeToFit()
        chargeLabel.frame.origin = NSPoint(x: bar.frame.minX - 8 - chargeLabel.frame.width, y: (h - chargeLabel.frame.height) / 2)
    }
}

// MARK: - 一格：畫面＋狀態列（預覽視窗與引導共用）

final class PreviewPanelView: NSView {
    let imageView = PreviewImageView()
    let strip = PreviewStatusStrip()
    private let backdrop = BurstBackdropView()
    /// 畫面四周留白：只有引導用（成功時漫畫分格的集中線畫在這圈留白裡）；預覽視窗是 0。
    let inset: CGFloat

    /// 第 3 步成功：留白圈顯示漫畫分格（紙白底、集中線、墨框）。預覽視窗不使用。
    var burst = false {
        didSet {
            guard burst != oldValue else { return }
            backdrop.isHidden = false
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window == nil {
                backdrop.alphaValue = burst ? 1 : 0
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.28
                    backdrop.animator().alphaValue = burst ? 1 : 0
                }
            }
        }
    }

    init(inset: CGFloat = 0) {
        self.inset = inset
        super.init(frame: .zero)
        backdrop.alphaValue = 0
        backdrop.isHidden = true
        addSubview(backdrop)
        addSubview(imageView)
        addSubview(strip)
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var allowsVibrancy: Bool { false }

    /// 畫面區（不含狀態列、不含留白）的 frame。
    var imageRect: NSRect {
        let stage = NSRect(x: 0, y: PreviewStatusStrip.height, width: bounds.width, height: max(0, bounds.height - PreviewStatusStrip.height))
        return stage.insetBy(dx: inset, dy: inset)
    }

    override func layout() {
        super.layout()
        strip.sideMargin = inset > 0 ? 2 : 14
        strip.frame = NSRect(x: inset, y: 0, width: max(0, bounds.width - 2 * inset), height: PreviewStatusStrip.height)
        let stage = NSRect(x: 0, y: PreviewStatusStrip.height, width: bounds.width, height: max(0, bounds.height - PreviewStatusStrip.height))
        backdrop.frame = stage
        imageView.frame = imageRect
        backdrop.imageRect = imageView.frame.offsetBy(dx: -stage.minX, dy: -stage.minY)
    }

    func apply(_ f: PreviewFrame) {
        imageView.image = f.image
        imageView.waiting = false
        imageView.showsCountdown = f.state == 5
        imageView.countdown = f.countdown
        let d = PreviewStatus.describe(state: f.state, countdown: f.countdown)
        strip.set(text: d.text, glyph: d.glyph, progress: f.state == 1 ? CGFloat(f.progress) : 0)
    }

    /// 還沒連上共享檔、或連線中斷：畫面保留最後一張（沒有就黑底），狀態列顯示等待。
    func setStale(_ stale: Bool) {
        imageView.waiting = stale || imageView.image == nil
        if stale { strip.set(text: PreviewStatus.waiting, glyph: .standby, progress: 0) }
    }

    func reset() {
        imageView.image = nil
        imageView.showsCountdown = false
        imageView.waiting = true
        strip.set(text: PreviewStatus.waiting, glyph: .standby, progress: 0)
    }
}

/// 漫畫分格底：紙白底、從畫面中心往外的集中線、畫面外圍一圈粗墨框。只畫在畫面「外面」那圈留白裡，不蓋住畫面。
final class BurstBackdropView: NSView {
    var imageRect: NSRect = .zero { didSet { needsDisplay = true } }
    override var allowsVibrancy: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        let radius: CGFloat = 19
        ctx.saveGState()
        NSBezierPath(roundedRect: b, xRadius: radius, yRadius: radius).addClip()
        Palette.paper.setFill()
        b.fill()
        // 集中線：與 HUD 的 MangaTileView 同一張角度表，尖端朝畫面中心
        let c = NSPoint(x: b.midX, y: b.midY)
        let n = MangaTileView.wedges.count
        let far = hypot(b.width, b.height)
        Palette.ink.setFill()
        for (i, w) in MangaTileView.wedges.enumerated() {
            let a = (CGFloat(i) + w.offset) / CGFloat(n) * 2 * .pi + 0.2
            let p = NSBezierPath()
            p.move(to: NSPoint(x: c.x + cos(a) * 24, y: c.y + sin(a) * 24))
            p.line(to: NSPoint(x: c.x + cos(a - w.half * 0.62) * far, y: c.y + sin(a - w.half * 0.62) * far))
            p.line(to: NSPoint(x: c.x + cos(a + w.half * 0.62) * far, y: c.y + sin(a + w.half * 0.62) * far))
            p.close()
            p.fill()
        }
        // 畫面的墨框（比畫面大 3pt，畫面本身蓋在上面）
        Palette.ink.setFill()
        imageRect.insetBy(dx: -3.5, dy: -3.5).fill()
        ctx.restoreGState()
        let frame = NSBezierPath(roundedRect: b.insetBy(dx: 1.75, dy: 1.75), xRadius: radius - 1.75, yRadius: radius - 1.75)
        frame.lineWidth = 3.5
        Palette.ink.setStroke()
        frame.stroke()
    }
}

// MARK: - 預覽視窗

/// 標題「瞬間移動 預覽」的原生視窗。可縮放、保持畫面比例；以 orderFrontRegardless 顯示：不啟動 App（App 維持 .accessory，沒有 Dock 圖示）。
/// 使用者按關閉鈕 → `onUserClose`（外殼據此取消勾選、送 `preview off`）；程式端收起（引擎沒了、`preview off` 事件）用 `hide()`，不會觸發 onUserClose。
final class PreviewWindowController: NSObject, NSWindowDelegate {
    static let title = "瞬間移動 預覽"
    private let feed: PreviewFeed
    private var window: NSWindow?
    private var panel: PreviewPanelView?
    private(set) var isOpen = false
    var onUserClose: (() -> Void)?

    init(feed: PreviewFeed) { self.feed = feed }

    func show() {
        let w = window ?? makeWindow()
        guard !isOpen else { return }
        isOpen = true
        if let p = panel { feed.register(p) }
        applyAspect(to: w)
        w.orderFrontRegardless()   // 不 activate：App 不會變成前景，使用者正在用的程式（Meet）保持焦點
        TestHooks.log("EVENT preview_window open")
    }

    /// 程式端收起（不是使用者按的）。
    func hide() {
        guard isOpen else { return }
        isOpen = false
        if let p = panel { feed.unregister(p) }
        window?.orderOut(nil)
        TestHooks.log("EVENT preview_window close")
    }

    /// 測試用：等同使用者按關閉鈕（走 windowShouldClose）。
    func performUserClose() { window?.performClose(nil) }

    private func makeWindow() -> NSWindow {
        let aspect = feed.aspect
        let contentW: CGFloat = 640
        let p = PreviewPanelView()
        let size = NSSize(width: contentW, height: (contentW / aspect).rounded() + PreviewStatusStrip.height)
        p.frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = Self.title
        w.contentView = p
        w.contentMinSize = NSSize(width: 320, height: (320 / aspect).rounded() + PreviewStatusStrip.height)
        w.isReleasedWhenClosed = false
        w.hidesOnDeactivate = false
        w.delegate = self
        w.center()
        window = w
        panel = p
        return w
    }

    /// 重新連上共享檔時畫面尺寸可能變（輸出比例不同）：視窗內容區跟著調成新比例。
    private func applyAspect(to w: NSWindow) {
        let aspect = feed.aspect
        let cur = w.contentRect(forFrameRect: w.frame).size
        let want = NSSize(width: cur.width, height: (cur.width / aspect).rounded() + PreviewStatusStrip.height)
        if abs(want.height - cur.height) > 1 { w.setContentSize(want) }
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 使用者按了關閉鈕（performClose 也走這裡）：先收掉登記，再通知外殼。視窗本身由 AppKit 在回傳 true 後關掉。
        if isOpen {
            isOpen = false
            if let p = panel { feed.unregister(p) }
            TestHooks.log("EVENT preview_window close")
            onUserClose?()
        }
        return true
    }

    /// 縮放時固定「畫面區」的長寬比（含狀態列的固定高度，所以不能直接用 contentAspectRatio）。
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let aspect = feed.aspect
        let content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let h = (content.width / aspect).rounded() + PreviewStatusStrip.height
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: content.width, height: h))).size
    }
}
