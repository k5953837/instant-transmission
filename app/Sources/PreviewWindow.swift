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
        let s = EngineState(code: state) ?? .live   // 不認得的碼當輸出中
        let text: String
        switch s {
        case .live: text = "輸出中"
        case .charging: text = "集氣中"
        case .vanishing: text = "消失中"
        case .gone: text = "已消失"
        case .returning: text = "出現中"
        case .countdown: text = countdown > 0 ? "倒數 \(countdown)" : "拍攝背景中"
        }
        return (text, s.glyph)
    }
    static let waiting = "等待畫面…"
}

// MARK: - 一幀

struct PreviewFrame {
    let seq: UInt64
    let state: UInt32
    let progress: Float
    let countdown: UInt32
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
            let pixels = Data(bytes: slot + 32, count: stride * height)   // 一次複製（不先配零再 memcpy）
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
            return PreviewFrame(seq: s1, state: state, progress: progress, countdown: countdown,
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
    /// 連續沒讀到新畫面的次數；超過 `statAfterStaleTicks` 才去問檔案還在不在（正常寫入時 15 fps 計時器偶爾也會撲空，不必每次都 stat）。
    private var staleTicks = 0
    private static let statAfterStaleTicks = 15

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
        staleTicks = 0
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
        let t = Timer(timeInterval: 1.0 / Self.fps, repeats: true) { [weak self] _ in self?.timerFired() }
        t.tolerance = 0.02   // 讓系統能合併喚醒（計時間隔 67 ms，容許 20 ms）
        RunLoop.main.add(t, forMode: .common)   // 選單追蹤、視窗縮放（非 default 模式）時也要繼續更新
        timer = t
    }
    private func stopTimer() { timer?.invalidate(); timer = nil }

    /// 計時器的入口：沒有任何看得到的畫面（視窗被完全遮住、縮到 Dock、在別的桌面）時不讀幀，也不推進 lastSeq，
    /// 一露出來的下一次就讀到最新一幀。測試鉤子啟用時照讀（狀態檔的 preview_frame 事件是從這裡來的；螢幕鎖定時視窗也算被遮住）。
    private func timerFired() {
        if TestHooks.logging || sinks.allObjects.contains(where: { $0.isOnScreen }) { tick() }
    }

    /// 讀一次（`timerFired` 與 `attach` 呼叫；測試也能直接呼叫）。
    func tick() {
        guard let r = reader else { return }
        if let f = r.readFrame() {
            latest = f
            lastAdvance = Date()
            staleTicks = 0
            for v in sinks.allObjects { v.apply(f) }
            if f.seq / 15 >= lastLoggedBucket {
                lastLoggedBucket = f.seq / 15 + 1
                TestHooks.log("EVENT preview_frame \(f.seq)")
            }
        } else {
            // 超過 2 秒沒新畫面（鏡頭沒畫面、檔案被引擎刪掉）：保留最後一張、狀態列改顯示「等待畫面…」
            staleTicks += 1
            let stale = Date().timeIntervalSince(lastAdvance) > 2 || (staleTicks >= Self.statAfterStaleTicks && !r.fileStillThere)
            for v in sinks.allObjects { v.setStale(stale) }
        }
    }
}

// MARK: - 畫面（圖交給圖層：GPU 縮放；倒數與「等待畫面…」在上面另一層）

/// 預覽的畫面本身：圖層直接放 CGImage、`.resizeAspect` 等比例縮放（視窗被縮成別的比例時上下／左右留黑，不拉伸），
/// 不再每幀用 CPU 重畫。倒數與「等待畫面…」疊在上面的 `PreviewOverlayView`，只有需要時才顯示。
final class PreviewImageView: NSView {
    private let overlay = PreviewOverlayView()

    var image: CGImage? {
        didSet {
            needsDisplay = true   // updateLayer 換圖
            let size = image.map { CGSize(width: $0.width, height: $0.height) }
            if size != overlay.imageSize { overlay.imageSize = size }
            refreshOverlay()
        }
    }
    var countdown: UInt32 = 0 { didSet { if countdown != oldValue { overlay.countdown = countdown } } }
    var showsCountdown = false { didSet { if showsCountdown != oldValue { overlay.showsCountdown = showsCountdown; refreshOverlay() } } }
    var waiting = true { didSet { if waiting != oldValue { refreshOverlay() } } }

    override var allowsVibrancy: Bool { false }
    override var isOpaque: Bool { true }
    override var wantsUpdateLayer: Bool { true }   // 圖層內容由我們管（不讓 AppKit 用 draw 的結果蓋掉）

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspect
        layer?.minificationFilter = .trilinear
        addSubview(overlay)
        refreshOverlay()   // 還沒有畫面時就是「等待畫面…」
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() { layer?.contents = image }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        overlay.frame = NSRect(origin: .zero, size: newSize)
    }

    /// 只有倒數中或等待畫面時才需要疊層（其餘時間隱藏，不參與繪製）。
    private func refreshOverlay() {
        let show = showsCountdown || waiting || image == nil
        overlay.showsWaiting = waiting || image == nil
        overlay.isHidden = !show
    }
}

/// 畫面上的疊層：倒數時整張壓暗＋大數字＋「請離開畫面」，等待時中間一行「等待畫面…」。透明、不吃滑鼠事件。
/// 倒數的壓暗範圍與畫面等比例放進去的範圍一致（`imageSize` 與圖層的 `.resizeAspect` 同一個算法）。
final class PreviewOverlayView: NSView {
    var imageSize: CGSize? { didSet { needsDisplay = true } }
    var countdown: UInt32 = 0 { didSet { if showsCountdown { needsDisplay = true } } }
    var showsCountdown = false { didSet { needsDisplay = true } }
    var showsWaiting = false { didSet { if showsWaiting != oldValue { needsDisplay = true } } }

    /// 畫過的文字（字型、描邊都固定，只跟字、字級有關）：同一個倒數數字不必每次重組。
    private var strings: [String: NSAttributedString] = [:]

    override var allowsVibrancy: Bool { false }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        var shown = bounds
        if let sz = imageSize, sz.width > 0, sz.height > 0 {
            let scale = min(bounds.width / sz.width, bounds.height / sz.height)
            let w = sz.width * scale, h = sz.height * scale
            shown = NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
        }
        if showsCountdown { drawCountdown(in: shown) }
        if showsWaiting { drawCentered(PreviewStatus.waiting, size: max(13, bounds.height * 0.06), weight: .medium, in: bounds) }
    }

    /// 倒數：整張壓暗、中間一個大數字（白字黑邊，疊在任何畫面上都讀得到）、下面一句「請離開畫面」。
    private func drawCountdown(in r: NSRect) {
        NSColor.black.withAlphaComponent(0.42).setFill()
        r.fill()
        let digitSize = r.height * 0.5
        let isDigit = countdown > 0
        let s = attributed(isDigit ? "\(countdown)" : "拍攝中", size: isDigit ? digitSize : digitSize * 0.38, weight: .heavy, stroked: true)
        let size = s.size()
        s.draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2 + (isDigit ? r.height * 0.06 : 0)))
        if isDigit {
            drawCentered("請離開畫面", size: max(13, r.height * 0.075), weight: .bold,
                         in: NSRect(x: r.minX, y: r.minY + r.height * 0.07, width: r.width, height: r.height * 0.12))
        }
    }

    private func drawCentered(_ text: String, size: CGFloat, weight: NSFont.Weight, in r: NSRect) {
        let s = attributed(text, size: size, weight: weight, stroked: false)
        let sz = s.size()
        s.draw(at: NSPoint(x: r.midX - sz.width / 2, y: r.midY - sz.height / 2))
    }

    private func attributed(_ text: String, size: CGFloat, weight: NSFont.Weight, stroked: Bool) -> NSAttributedString {
        let key = "\(text)|\(size)|\(weight.rawValue)|\(stroked)"
        if let s = strings[key] { return s }
        if strings.count > 16 { strings.removeAll() }   // 視窗被拖著縮放時字級一直變：別無限長
        var attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.white]
        if stroked { attrs[.strokeColor] = NSColor.black; attrs[.strokeWidth] = -5 }
        let s = NSAttributedString(string: text, attributes: attrs)
        strings[key] = s
        return s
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
    private let label = FlatLabel.single(PreviewStatus.waiting, font: .systemFont(ofSize: 13, weight: .semibold), color: Palette.hudText)
    private let chargeLabel = FlatLabel.single("集氣", font: .systemFont(ofSize: 12), color: Palette.hudSubtext)
    let bar = ChargeBarView()
    private var shownText: String?
    private var shownGlyph: MenubarGlyph?
    /// 左右內縮：視窗版 14；引導版畫面本身已內縮，狀態列貼齊畫面邊。
    var sideMargin: CGFloat = 14 { didSet { needsLayout = true } }

    override var allowsVibrancy: Bool { false }
    override var isFlipped: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        glyph.contentTintColor = Palette.hudText
        label.lineBreakMode = .byClipping
        for v in [glyph, label, chargeLabel, bar] as [NSView] { addSubview(v) }
        set(text: PreviewStatus.waiting, glyph: .standby, progress: 0)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 狀態列每一幀都會被呼叫：文字與字形都沒變就什麼都不做（尤其不重排版；排版只跟文字寬度有關）。
    func set(text: String, glyph g: MenubarGlyph, progress: CGFloat) {
        if text != shownText {
            shownText = text
            label.stringValue = text
            setAccessibilityLabel("狀態：\(text)")
            needsLayout = true
        }
        if g != shownGlyph {
            shownGlyph = g
            glyph.image = g.imageOrFallback
        }
        bar.progress = progress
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

    /// 畫面真的看得到：在視窗裡、沒縮到 Dock、視窗沒有被完全遮住（不在任何視窗裡視為看得到，例如離屏渲染）。
    var isOnScreen: Bool {
        guard let w = window else { return true }
        return !w.isMiniaturized && w.occlusionState.contains(.visible)
    }

    /// 狀態列上面的整個舞台（畫面加四周留白）。
    private var stage: NSRect {
        NSRect(x: 0, y: PreviewStatusStrip.height, width: bounds.width, height: max(0, bounds.height - PreviewStatusStrip.height))
    }

    /// 畫面區（不含狀態列、不含留白）的 frame。
    var imageRect: NSRect { stage.insetBy(dx: inset, dy: inset) }

    override func layout() {
        super.layout()
        strip.sideMargin = inset > 0 ? 2 : 14
        strip.frame = NSRect(x: inset, y: 0, width: max(0, bounds.width - 2 * inset), height: PreviewStatusStrip.height)
        let stage = self.stage
        backdrop.frame = stage
        imageView.frame = imageRect
        backdrop.imageRect = imageView.frame.offsetBy(dx: -stage.minX, dy: -stage.minY)
    }

    func apply(_ f: PreviewFrame) {
        imageView.image = f.image
        imageView.waiting = false
        let s = EngineState(code: f.state)
        imageView.showsCountdown = s == .countdown
        imageView.countdown = f.countdown
        let d = PreviewStatus.describe(state: f.state, countdown: f.countdown)
        strip.set(text: d.text, glyph: d.glyph, progress: s == .charging ? CGFloat(f.progress) : 0)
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
        markClosed()
        window?.orderOut(nil)
    }

    /// 關閉的共同收尾（程式端 hide 與使用者按關閉鈕都走這裡）：記成已關、取消登記、寫測試記錄。
    private func markClosed() {
        isOpen = false
        if let p = panel { feed.unregister(p) }
        TestHooks.log("EVENT preview_window close")
    }

    /// 測試用：等同使用者按關閉鈕（走 windowShouldClose）。
    func performUserClose() { window?.performClose(nil) }

    private func makeWindow() -> NSWindow {
        let p = PreviewPanelView()
        let size = contentSize(forWidth: 640)
        p.frame = NSRect(origin: .zero, size: size)
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = Self.title
        w.contentView = p
        w.contentMinSize = contentSize(forWidth: 320)
        w.isReleasedWhenClosed = false
        w.hidesOnDeactivate = false
        w.delegate = self
        w.center()
        window = w
        panel = p
        return w
    }

    /// 內容區寬度 → 內容區大小：畫面區依目前畫面比例、再加上固定高度的狀態列。
    private func contentSize(forWidth width: CGFloat) -> NSSize {
        NSSize(width: width, height: (width / feed.aspect).rounded() + PreviewStatusStrip.height)
    }

    /// 重新連上共享檔時畫面尺寸可能變（輸出比例不同）：視窗內容區跟著調成新比例。
    private func applyAspect(to w: NSWindow) {
        let cur = w.contentRect(forFrameRect: w.frame).size
        let want = contentSize(forWidth: cur.width)
        if abs(want.height - cur.height) > 1 { w.setContentSize(want) }
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 使用者按了關閉鈕（performClose 也走這裡）：先收掉登記，再通知外殼。視窗本身由 AppKit 在回傳 true 後關掉。
        if isOpen {
            markClosed()
            onUserClose?()
        }
        return true
    }

    /// 縮放時固定「畫面區」的長寬比（含狀態列的固定高度，所以不能直接用 contentAspectRatio）。
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let content = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize(forWidth: content.width))).size
    }
}
