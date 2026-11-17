import AppKit

// MARK: - 啟動提示（HUD）
//
// 設計：底是系統毛玻璃（hudWindow）＋一層薄底色（Palette.hudScrim，讓對比不取決於桌布），文字全用系統字型、靠左。
// 唯一的漫畫重點是左邊那一格「漫畫分格」（MangaTileView：墨框、集中線、logo 字形），其餘不放任何裝飾。
// 狀態不靠顏色，靠分格裡的字形：輸出中＝人像實心＋刺線、錯誤＝星芒驚嘆號。
// 不搶焦點：不會成為 key／main、不吃滑鼠事件、不隨 App 失焦而隱藏（這個 App 永遠不是前景）。

enum HUDLineStyle {
    case name        // 鏡頭名稱：單行、太長時中間省略
    case secondary   // 錯誤的原因說明（可換行、平衡斷行）
    case key         // 「熱鍵 動作」：第一個空白前是熱鍵（畫成鍵帽），後面是動作
    case hint        // 次要說明（最小）
    case warning     // 需要使用者動作（尚未拍背景）：粗體
}

struct HUDContent {
    var glyph: MenubarGlyph
    var title: String
    var lines: [(text: String, style: HUDLineStyle)]
    /// 顯示多久之後開始淡出（秒）。
    var hold: TimeInterval

    /// 一行文字（測試記錄用）：標題與各行以 " | " 相連。
    var oneLine: String { ([title] + lines.map { $0.text }).joined(separator: " | ") }
}

/// 不能成為 key／main 的浮動面板：點到它也不會把焦點從 Meet／Chrome 拉走。
private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class HUDController {
    private var panel: HUDPanel?
    private var timer: Timer?
    private static let fadeDuration: TimeInterval = 0.4

    var isVisible: Bool { panel?.isVisible ?? false }

    /// 顯示（或換掉正在顯示的內容並重新計時）。放在滑鼠所在螢幕的正中央。
    /// 回傳有沒有真的顯示（沒有任何螢幕時是 false）。
    @discardableResult
    func show(_ content: HUDContent) -> Bool {
        dismiss()
        let p = makePanel(content)
        guard position(p) else { return false }   // 一個螢幕都沒有（例如剛拔掉所有顯示器）：不顯示，也不留下 panel
        panel = p
        p.alphaValue = 1
        p.orderFrontRegardless()   // 不啟動 App、不搶 key
        let hold = TestHooks.hudHoldOverride ?? content.hold
        let t = Timer(timeInterval: hold, repeats: false) { [weak self] _ in self?.fadeOut() }
        RunLoop.main.add(t, forMode: .common)   // 選單追蹤中（event tracking mode）計時也要照走
        timer = t
        return true
    }

    /// 立刻收起，不淡出（階段離開執行中／錯誤、或要換內容時用）。
    func dismiss() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func fadeOut() {
        timer = nil
        guard let p = panel else { return }
        // 「減少動態效果」開著就直接消失，不做淡出。
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { dismiss(); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.fadeDuration
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            // 淡出途中若已換成新的 HUD，就不要動新的那一個
            guard let self, self.panel === p else { return }
            self.dismiss()
        })
    }

    /// 把面板放到滑鼠所在螢幕的正中央；找不到任何螢幕時回傳 false（呼叫端就不顯示，與 AppDelegate.menuOrigin 的處理一致；兩邊共用 NSScreen.underCursor）。
    private func position(_ p: NSPanel) -> Bool {
        guard let screen = NSScreen.underCursor else { return false }
        let f = screen.frame
        p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.midY - p.frame.height / 2))
        return true
    }

    private func makePanel(_ c: HUDContent) -> HUDPanel {
        let p = HUDPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.setAccessibilityRole(.staticText)
        p.setAccessibilityLabel(c.oneLine)

        let fx = NSVisualEffectView()
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active   // 預設會跟著「App 是否在前景」變灰；這個 App 永遠不在前景
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 22
        fx.layer?.cornerCurve = .continuous
        fx.layer?.masksToBounds = true

        let body = Self.makeBody(c)
        body.translatesAutoresizingMaskIntoConstraints = false
        fx.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: fx.trailingAnchor),
            body.topAnchor.constraint(equalTo: fx.topAnchor),
            body.bottomAnchor.constraint(equalTo: fx.bottomAnchor),
        ])
        fx.layoutSubtreeIfNeeded()
        p.setContentSize(fx.fittingSize)
        p.contentView = fx
        return p
    }

    // MARK: 內容（不含毛玻璃；離屏渲染測試也用這個）

    static let textWidth: CGFloat = 290

    /// 薄底色＋「分格｜文字」橫排。傳回的 view 已經排好版，`fittingSize` 就是 HUD 大小。
    static func makeBody(_ c: HUDContent) -> NSView {
        let body = HUDBodyView()

        let title = label(c.title, font: .systemFont(ofSize: 17, weight: .semibold), color: Palette.hudText)
        var rows: [NSView] = [title]
        var firstKey: Int?
        for line in c.lines {
            switch line.style {
            case .name:
                let l = label(line.text, font: .systemFont(ofSize: 13), color: Palette.hudSubtext, maxLines: 1)
                l.lineBreakMode = .byTruncatingMiddle
                rows.append(l)
            case .secondary:
                rows.append(label(line.text, font: .systemFont(ofSize: 13), color: Palette.hudText))
            case .key:
                if firstKey == nil { firstKey = rows.count }
                rows.append(keyRow(line.text))
            case .hint:
                rows.append(label(line.text, font: .systemFont(ofSize: 12), color: Palette.hudSubtext, maxLines: 2))
            case .warning:
                rows.append(label(line.text, font: .systemFont(ofSize: 13, weight: .semibold), color: Palette.hudText, maxLines: 2))
            }
        }
        let text = FlatStackView(views: rows)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 5
        text.setCustomSpacing(8, after: title)
        if let k = firstKey, k > 1 { text.setCustomSpacing(11, after: rows[k - 1]) }   // 熱鍵跟上面的內容拉開一點

        let tile = MangaTileView(glyph: c.glyph)
        let root = FlatStackView(views: [tile, text])
        root.orientation = .horizontal
        root.alignment = .centerY
        root.spacing = 20
        root.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -28),
            root.topAnchor.constraint(equalTo: body.topAnchor, constant: 22),
            root.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -22),
        ])
        body.layoutSubtreeIfNeeded()
        body.setFrameSize(body.fittingSize)
        body.layoutSubtreeIfNeeded()
        return body
    }

    /// 「⌃⌥⌘T 消失／出現」→ 鍵帽＋動作。沒有空白就整段當動作文字。
    private static func keyRow(_ text: String) -> NSView {
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return label(text, font: .systemFont(ofSize: 12), color: Palette.hudSubtext) }
        let cap = KeycapView(text: parts[0])
        let action = label(parts[1], font: .systemFont(ofSize: 12), color: Palette.hudSubtext, maxLines: 1, width: textWidth - 90)
        let row = FlatStackView(views: [cap, action])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    /// 固定寬度的文字：多行時用平衡斷行（寬度縮到剛好不增加行數），不會剩孤字。
    private static func label(_ text: String, font: NSFont, color: NSColor, maxLines: Int = 0, width: CGFloat = textWidth) -> NSTextField {
        let w = maxLines == 1 ? width : balancedWidth(for: text, font: font, maxWidth: width)
        let l = NSTextField.wrappingLabel(text, font: font, color: color, width: w, alignment: .left, maxLines: maxLines)
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: w).isActive = true
        return l
    }
}

/// HUD 內容底：只畫那層薄底色（顏色隨淺／深色外觀變）。
final class HUDBodyView: NSView {
    override var allowsVibrancy: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError() }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Palette.hudScrim.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

/// 熱鍵的鍵帽：圓角小框＋等寬數字字型。
final class KeycapView: NSView {
    private let label: NSTextField
    init(text: String) {
        label = FlatLabel(labelWithString: text)
        super.init(frame: .zero)
        label.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        label.textColor = Palette.hudText
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        wantsLayer = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var allowsVibrancy: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Palette.keycapFill.cgColor
            layer?.borderColor = Palette.keycapStroke.cgColor
        }
        layer?.borderWidth = 1
        layer?.cornerRadius = 5
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

extension NSTextField {
    /// 會換行、不可選取的說明文字（HUD 與選單說明行共用）。wrappingLabelWithString 預設可選取：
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
}

extension NSScreen {
    /// 滑鼠所在的螢幕；游標不在任何螢幕內時退到主螢幕、再退到第一個螢幕；一個螢幕都沒有才是 nil。
    static var underCursor: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? main ?? screens.first
    }
}
