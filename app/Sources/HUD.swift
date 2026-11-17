import AppKit

// MARK: - 啟動提示（HUD）
//
// 設計：沿用系統音量／亮度提示的語彙（hudWindow 毛玻璃、圓角、置中），不另創風格。
// 一眼要看到三件事：正在輸出（綠點＋標題）、用哪支鏡頭（第二行）、兩個熱鍵（最小的一行）。
// 唯一醒目的是標題前的狀態點（顏色與選單第一行一致：綠＝輸出中、紅＝錯誤）；其他都是系統的次要文字色。
// 不搶焦點：不會成為 key／main、不吃滑鼠事件、不隨 App 失焦而隱藏（這個 App 永遠不是前景）。

enum HUDLineStyle {
    case name        // 鏡頭名稱：單行、太長時中間省略
    case secondary   // 錯誤的下一步（可換行）
    case hint        // 熱鍵提示（最小）
    case warning     // 需要使用者動作（尚未拍背景）
}

struct HUDContent {
    var dot: NSColor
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
    private static let contentWidth: CGFloat = 340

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
        fx.layer?.cornerRadius = 20
        fx.layer?.cornerCurve = .continuous
        fx.layer?.masksToBounds = true

        // 標題列：狀態點＋標題
        let dot = NSImageView()
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [c.dot]))
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        let title = Self.label(c.title, font: .systemFont(ofSize: 18, weight: .semibold), color: .labelColor)
        let titleRow = NSStackView(views: [dot, title])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8

        var rows: [NSView] = [titleRow]
        for line in c.lines {
            switch line.style {
            case .name:
                let l = Self.label(line.text, font: .systemFont(ofSize: 14), color: .secondaryLabelColor)
                l.maximumNumberOfLines = 1
                l.lineBreakMode = .byTruncatingMiddle
                rows.append(l)
            case .secondary:
                rows.append(Self.label(line.text, font: .systemFont(ofSize: 14), color: .labelColor))  // 錯誤下一步：主要色，深色模式才看得清楚
            case .hint:
                rows.append(Self.label(line.text, font: .systemFont(ofSize: 12), color: .secondaryLabelColor))
            case .warning:
                rows.append(Self.label(line.text, font: .systemFont(ofSize: 12, weight: .semibold), color: .systemOrange))
            }
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        // 熱鍵提示跟上面的內容拉開一點距離
        if let hintIndex = c.lines.firstIndex(where: { $0.style == .hint }) {
            stack.setCustomSpacing(12, after: rows[hintIndex])   // rows 比 lines 多一個標題列，所以 hintIndex 的前一列 = rows[hintIndex]
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        fx.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: fx.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: fx.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: fx.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: fx.bottomAnchor, constant: -22),
            stack.widthAnchor.constraint(equalToConstant: Self.contentWidth),
        ])
        fx.layoutSubtreeIfNeeded()
        let size = fx.fittingSize
        p.setContentSize(size)
        p.contentView = fx
        return p
    }

    private static func label(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        NSTextField.wrappingLabel(text, font: font, color: color, width: contentWidth, alignment: .center, maxLines: 3)
    }
}

extension NSTextField {
    /// 會換行、不可選取的說明文字（HUD 與選單說明行共用）。wrappingLabelWithString 預設可選取：
    /// 選單裡滑過會變 I 字游標、點了會反白，所以一律關掉。
    static func wrappingLabel(_ text: String, font: NSFont, color: NSColor, width: CGFloat,
                              alignment: NSTextAlignment = .natural, maxLines: Int = 0) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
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
