import AppKit

// 離屏渲染測試：不開任何視窗、不碰畫面、不啟動 App。
// 把 HUD 內容、選單說明列、選單列字形畫成 PNG（淺／深色各一份），並從畫出來的像素量文字對比。
//
// 編譯與執行（run_render_ui.sh 也是同一組指令）：
//   swiftc -parse-as-library -target arm64-apple-macos26.0 -framework AppKit -framework AVFoundation -framework Carbon \
//     $(ls app/Sources/*.swift | grep -v main.swift) app/tests/render_ui.swift -o build/render_ui
//   build/render_ui build/shots/r2-offscreen assets/logo/menubar
// 預覽格與引導各步驟也在這裡畫：先用 SyntheticPreview 寫一個符合 docs/PROTOCOL.md 排版的共享檔，
// 再走真正的 PreviewReader／PreviewFeed 讀出來（所以順便驗證讀取端的通道順序與上下方向）。
//
// 毛玻璃（NSVisualEffectView）離屏畫不出模糊效果，所以這裡只畫「毛玻璃上面的那一層」，
// 底下鋪一個純色當桌布。底色取自真實視窗截圖（build/shots/r3：淺色選單 #C0C0C0、淺色 HUD #D8D8DA、深色 HUD #909092、
// 深色選單 #121212）再加幾個更亮／更暗的極端值，量最差情況。

@main
enum RenderUI {
    static let scale: CGFloat = 2
    static let aqua = NSAppearance(named: .aqua)!
    static let dark = NSAppearance(named: .darkAqua)!

    static func main() {
        let args = CommandLine.arguments
        let outDir = URL(fileURLWithPath: args.count > 1 ? args[1] : "build/shots/r2-offscreen", isDirectory: true)
        let glyphDir = URL(fileURLWithPath: args.count > 2 ? args[2] : "assets/logo/menubar", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        _ = NSApplication.shared   // NSColor／NSImage 需要 AppKit 初始化；不會顯示任何東西
        MenubarGlyph.resourceDirOverride = glyphDir

        var report: [String] = []
        renderHUD(outDir, &report)
        renderMenu(outDir, &report)
        renderGlyphs(outDir)
        renderPreview(outDir, &report)
        renderOnboarding(outDir, &report)
        print(report.joined(separator: "\n"))
    }

    // MARK: HUD

    struct HUDCase { let name: String; let content: HUDContent }

    static func renderHUD(_ out: URL, _ report: inout [String]) {
        let cases = [
            HUDCase(name: "hud-live", content: .launched(camera: "MacBook Pro 的相機", needBg: false)),
            HUDCase(name: "hud-needbg", content: .launched(camera: "我的 iPhone 相機", needBg: true)),
            HUDCase(name: "hud-error-nocamera", content: .failed(short: "找不到有畫面的鏡頭", detail: "確認 iPhone 在旁邊，或到 系統設定 → 隱私權與安全性 → 相機 允許 瞬間移動")),
            HUDCase(name: "hud-error-crash", content: .failed(short: Labels.crashShort, detail: Labels.crashDetail)),
            HUDCase(name: "hud-error-vcambusy", content: .failed(short: "虛擬鏡頭被占用", detail: "虛擬鏡頭正被另一個瞬間移動引擎使用（例如終端機版還開著）。關掉它後按「\(Labels.restart)」")),
        ]
        // (標籤, 底色)：第一個是實測的複合底色，其餘是極端值
        let lightBGs: [(String, UInt32)] = [("D8D8DA", 0xD8D8DA), ("FFFFFF", 0xFFFFFF), ("A0A0A0", 0xA0A0A0)]
        let darkBGs: [(String, UInt32)] = [("909092", 0x909092), ("5A5A5C", 0x5A5A5C), ("2A2A2C", 0x2A2A2C)]
        for c in cases {
            for (ap, tag, bgs) in [(aqua, "light", lightBGs), (dark, "dark", darkBGs)] {
                for (i, (bgName, bg)) in bgs.enumerated() {
                    let body = HUDController.makeBody(c.content)
                    let name = i == 0 ? "\(c.name)-\(tag)" : "\(c.name)-\(tag)-bg\(bgName)"
                    let r = render(body, appearance: ap, backdrop: Palette.hex(bg), pad: 0, file: out.appendingPathComponent("\(name).png"))
                    // 只量文字（不量分格）
                    for tf in textFields(in: body) where !tf.stringValue.isEmpty {
                        let cr = contrast(r, region: r.region(of: tf, in: body))
                        report.append(String(format: "CONTRAST %@ bg=#%@ [%@] %.2f", name, bgName, tf.stringValue.replacingOccurrences(of: "\n", with: " ").prefix(24) as CVarArg, cr))
                    }
                    if i == 0 { report.append("SIZE \(name) \(Int(body.frame.width))x\(Int(body.frame.height))") }
                }
            }
        }
    }

    // MARK: 選單（把狀態列、提示列、說明列、底部提示疊成一欄）

    static func renderMenu(_ out: URL, _ report: inout [String]) {
        // 淺色：實測 #C0C0C0；再加 #ECECEC（一般亮底）、#FFFFFF；深色：實測 #121212、#2A2A2A
        let lightBGs: [(String, UInt32)] = [("C0C0C0", 0xC0C0C0), ("ECECEC", 0xECECEC), ("FFFFFF", 0xFFFFFF)]
        let darkBGs: [(String, UInt32)] = [("121212", 0x121212), ("2A2A2A", 0x2A2A2A), ("3A3A3C", 0x3A3A3C)]
        let cases: [(String, Bool, String, String?)] = [
            ("menu-needbg", true, "尚未拍背景：點「\(Labels.rebg)」，倒數時離開畫面", nil),
            ("menu-error-nocamera", false, "錯誤：找不到有畫面的鏡頭", "確認 iPhone 在旁邊，或到 系統設定 → 隱私權與安全性 → 相機 允許 瞬間移動"),
            ("menu-error-crash", false, "錯誤：\(Labels.crashShort)", Labels.crashDetail),
            ("menu-error-vcambusy", false, "錯誤：虛擬鏡頭被占用", "虛擬鏡頭正被另一個瞬間移動引擎使用（例如終端機版還開著）。關掉它後按「\(Labels.restart)」"),
        ]
        for (name, isWarning, status, detail) in cases {
            for (ap, tag, bgs) in [(aqua, "light", lightBGs), (dark, "dark", darkBGs)] {
                for (i, (bgName, bg)) in bgs.enumerated() {
                    let (col, fields) = menuColumn(isWarning: isWarning, status: status, detail: isWarning ? status : detail!)
                    let fname = i == 0 ? "\(name)-\(tag)" : "\(name)-\(tag)-bg\(bgName)"
                    let r = render(col, appearance: ap, backdrop: Palette.hex(bg), pad: 0, file: out.appendingPathComponent("\(fname).png"))
                    for (label, tf) in fields {
                        let cr = contrast(r, region: r.region(of: tf, in: col))
                        report.append(String(format: "CONTRAST %@ bg=#%@ [%@] %.2f", fname, bgName, label as CVarArg, cr))
                    }
                }
            }
        }
    }

    /// 選單的一欄：第一行狀態、提示列（警告 or 錯誤說明）、幾個一般項目、底部提示。回傳要量對比的文字欄位。
    static func menuColumn(isWarning: Bool, status: String, detail: String) -> (NSView, [(String, NSTextField)]) {
        let width: CGFloat = 340
        let col = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        var fields: [(String, NSTextField)] = []
        var rows: [NSView] = []

        let statusView = StatusLineView()
        statusView.set(text: isWarning ? "輸出中：MacBook Pro 的相機" : status, dotImage: nil)
        rows.append(statusView)

        if isWarning {
            // 啟用中的 NSMenuItem 由 AppKit 畫：粗體、原生文字色（labelColor）、template 圖示。這裡用同樣設定模擬。
            let row = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
            let tf = NSTextField(labelWithString: "")
            tf.attributedStringValue = NSAttributedString(string: detail, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.labelColor])
            tf.sizeToFit()
            tf.frame.origin = NSPoint(x: 32, y: (28 - tf.frame.height) / 2)
            let icon = NSImageView(frame: NSRect(x: 12, y: 7, width: 15, height: 15))
            icon.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)
            icon.image?.isTemplate = true
            icon.contentTintColor = .labelColor
            row.addSubview(icon); row.addSubview(tf)
            rows.append(row)
            fields.append(("提示列（尚未拍背景）", tf))
        } else {
            let note = NoteLineView(color: Palette.noteText, symbol: "info.circle")
            note.set(text: detail)
            rows.append(note)
            if let tf = note.subviews.compactMap({ $0 as? NSTextField }).first { fields.append(("錯誤說明", tf)) }
        }
        rows.append(Divider(width: width))
        for t in ["停止", "消失", "重拍背景…"] {
            let tf = NSTextField(labelWithString: t)
            tf.font = .menuFont(ofSize: 14); tf.textColor = .labelColor; tf.sizeToFit()
            let r = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 26))
            tf.frame.origin = NSPoint(x: 14, y: (26 - tf.frame.height) / 2)
            r.addSubview(tf); rows.append(r)
        }
        rows.append(Divider(width: width))
        let foot = NoteLineView(color: Palette.footerText, symbol: nil, fontSize: 12)
        foot.set(text: Labels.popupHint)
        rows.append(foot)
        if let tf = foot.subviews.compactMap({ $0 as? NSTextField }).first { fields.append(("底部提示", tf)) }

        let total = rows.reduce(CGFloat(8)) { $0 + $1.frame.height } + 8
        col.setFrameSize(NSSize(width: width, height: total))
        var y = total - 8
        for r in rows {
            y -= r.frame.height
            r.frame.origin = NSPoint(x: 0, y: y)
            col.addSubview(r)
        }
        return (col, fields)
    }

    final class Divider: NSView {
        init(width: CGFloat) { super.init(frame: NSRect(x: 0, y: 0, width: width, height: 9)) }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.setFill()
            NSRect(x: 12, y: 4, width: bounds.width - 24, height: 1).fill()
        }
    }

    // MARK: 選單列字形

    static func renderGlyphs(_ out: URL) {
        let glyphs = MenubarGlyph.allCases
        let cell: CGFloat = 70
        let size = NSSize(width: cell * CGFloat(glyphs.count) + 20, height: 2 * 96)
        for (ap, tag, bg, fg) in [(aqua, "light", 0xECECEC as UInt32, 0x1D1D1F as UInt32), (dark, "dark", 0x2B2B2D, 0xF2F2F7)] {
            let v = GlyphStrip(glyphs: glyphs, cell: cell, bg: Palette.hex(bg), fg: Palette.hex(fg))
            v.frame = NSRect(origin: .zero, size: size)
            _ = render(v, appearance: ap, backdrop: .clear, pad: 0, file: out.appendingPathComponent("menubar-glyphs-\(tag).png"))
        }
    }

    /// 每個字形畫兩列：18pt 實際大小（含右邊倒數數字）、54pt 放大。用 template 著色（sourceIn）模擬選單列。
    final class GlyphStrip: NSView {
        let glyphs: [MenubarGlyph]; let cell: CGFloat; let bg: NSColor; let fg: NSColor
        init(glyphs: [MenubarGlyph], cell: CGFloat, bg: NSColor, fg: NSColor) {
            self.glyphs = glyphs; self.cell = cell; self.bg = bg; self.fg = fg
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        func tinted(_ img: NSImage, _ side: CGFloat) -> NSImage {
            NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
                img.draw(in: r)
                self.fg.set()
                r.fill(using: .sourceIn)
                return true
            }
        }
        override func draw(_ dirtyRect: NSRect) {
            bg.setFill(); bounds.fill()
            for (i, g) in glyphs.enumerated() {
                guard let img = g.image else { continue }
                let x = 10 + CGFloat(i) * cell
                tinted(img, 18).draw(in: NSRect(x: x + 8, y: 2 * 96 - 40, width: 18, height: 18))
                if g == .live {   // 倒數時圖示右邊接數字
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium), .foregroundColor: fg]
                    ("3" as NSString).draw(at: NSPoint(x: x + 30, y: 2 * 96 - 39), withAttributes: attrs)
                }
                tinted(img, 54).draw(in: NSRect(x: x, y: 24, width: 54, height: 54))
            }
        }
    }


    // MARK: 合成預覽檔（照 docs/PROTOCOL.md 排版寫一個 seq=1 的共享檔）

    enum SyntheticPreview {
        static let w = 640, h = 360

        /// 牆面：藍色由左往右變亮、綠色由上往下變亮（讀取端若通道順序或上下顛倒，畫出來的色彩方向會不對）；
        /// person＝畫一個人像（頭＋肩），handUp＝手舉到眉心。
        static func pixels(person: Bool, handUp: Bool) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: w * 4 * h)
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            buf.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: cs, bitmapInfo: info) else { return }
                func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
                let grad = CGGradient(colorsSpace: cs, colors: [c(0.36, 0.28, 0.22), c(0.36, 0.28, 0.70)] as CFArray, locations: [0, 1])!
                ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: CGFloat(w), y: 0), options: [])
                let vg = CGGradient(colorsSpace: cs, colors: [c(0, 0, 0), c(0, 0.42, 0)] as CFArray, locations: [0, 1])!
                ctx.setBlendMode(.plusLighter)
                ctx.drawLinearGradient(vg, start: .zero, end: CGPoint(x: 0, y: CGFloat(h)), options: [])   // y 向上：頂端最綠
                ctx.setBlendMode(.normal)
                // 一點牆面細節（書櫃的橫條），讓畫面不是純漸層
                ctx.setFillColor(c(0.2, 0.2, 0.24).copy(alpha: 0.35)!)
                for i in 0..<5 { ctx.fill(CGRect(x: 40, y: 210 + CGFloat(i) * 26, width: 140, height: 6)) }
                if person {
                    ctx.setFillColor(c(0.13, 0.13, 0.17))
                    ctx.fillEllipse(in: CGRect(x: 160, y: -120, width: 320, height: 270))   // 肩
                    ctx.setFillColor(c(0.86, 0.66, 0.56))
                    ctx.fillEllipse(in: CGRect(x: 270, y: 150, width: 100, height: 118))    // 臉
                    ctx.setFillColor(c(0.17, 0.12, 0.10))
                    ctx.fillEllipse(in: CGRect(x: 264, y: 218, width: 112, height: 58))     // 頭髮
                    if handUp {
                        ctx.setFillColor(c(0.86, 0.66, 0.56))
                        ctx.fill(CGRect(x: 318, y: 214, width: 9, height: 64))
                        ctx.fill(CGRect(x: 330, y: 214, width: 9, height: 60))
                        ctx.fillEllipse(in: CGRect(x: 312, y: 176, width: 34, height: 44))
                    }
                }
            }
            return buf
        }

        /// 寫檔：header 64 bytes、兩個槽；seq=1 → 內容放槽 1，其餘留 0。
        static func write(to url: URL, state: UInt32, progress: Float = 0, countdown: UInt32 = 0, person: Bool = true, handUp: Bool = false) {
            let stride = w * 4
            let slot = 32 + stride * h
            var d = Data(count: 64 + 2 * slot)
            func put32(_ off: Int, _ v: UInt32) { d.replaceSubrange(off..<off + 4, with: withUnsafeBytes(of: v.littleEndian) { Data($0) }) }
            func put64(_ off: Int, _ v: UInt64) { d.replaceSubrange(off..<off + 8, with: withUnsafeBytes(of: v.littleEndian) { Data($0) }) }
            put32(0, 0x5650_5449); put32(4, 1); put32(8, UInt32(w)); put32(12, UInt32(h)); put32(16, UInt32(stride))
            put32(20, 1); put32(24, UInt32(slot)); put32(28, 64)
            put64(32, 1); put32(40, 1)
            let base = 64 + slot   // 槽 1
            put32(base, state); put32(base + 4, progress.bitPattern); put32(base + 8, countdown)
            put64(base + 16, UInt64(Date().timeIntervalSince1970 * 1000))
            d.replaceSubrange(base + 32..<base + 32 + stride * h, with: pixels(person: person, handUp: handUp))
            try? d.write(to: url)
        }
    }

    /// 用真正的 PreviewReader／PreviewFeed 讀 synthetic 檔，回傳 (feed, 讀到的畫面)。
    static func makeFeed(_ file: URL, state: UInt32, progress: Float = 0, countdown: UInt32 = 0, person: Bool = true, handUp: Bool = false) -> PreviewFeed {
        SyntheticPreview.write(to: file, state: state, progress: progress, countdown: countdown, person: person, handUp: handUp)
        let feed = PreviewFeed()
        _ = feed.attach(path: file.path)
        return feed
    }

    // MARK: 預覽格（狀態列、倒數、集氣、等待）

    static let windowBGs: [(String, UInt32)] = [("ECECEC", 0xECECEC), ("FFFFFF", 0xFFFFFF)]
    static let windowBGsDark: [(String, UInt32)] = [("2B2B2D", 0x2B2B2D), ("1E1E1E", 0x1E1E1E)]

    static func renderPreview(_ out: URL, _ report: inout [String]) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("it-render-preview-\(getpid()).bin")
        defer { try? FileManager.default.removeItem(at: tmp) }
        struct C { let name: String; let state: UInt32; let progress: Float; let cd: UInt32; let person: Bool; let hand: Bool; let waiting: Bool }
        let cases = [
            C(name: "preview-live", state: 0, progress: 0, cd: 0, person: true, hand: false, waiting: false),
            C(name: "preview-charging", state: 1, progress: 0.62, cd: 0, person: true, hand: true, waiting: false),
            C(name: "preview-gone", state: 3, progress: 0, cd: 0, person: false, hand: false, waiting: false),
            C(name: "preview-countdown", state: 5, progress: 0, cd: 3, person: true, hand: false, waiting: false),
            C(name: "preview-waiting", state: 0, progress: 0, cd: 0, person: true, hand: false, waiting: true),
        ]
        for c in cases {
            for (ap, tag, bgs) in [(aqua, "light", windowBGs), (dark, "dark", windowBGsDark)] {
                for (i, (bgName, bg)) in bgs.enumerated() {
                    let panel = PreviewPanelView()
                    panel.frame = NSRect(x: 0, y: 0, width: 640, height: 360 + PreviewStatusStrip.height)
                    if !c.waiting {
                        let feed = makeFeed(tmp, state: c.state, progress: c.progress, countdown: c.cd, person: c.person, handUp: c.hand)
                        feed.register(panel)
                        if i == 0, tag == "light" {
                            let f = feed.latest
                            report.append("READER \(c.name) seq=\(f?.seq ?? 0) state=\(f?.state ?? 99) \(f?.width ?? 0)x\(f?.height ?? 0) 左上=\(px(f, 4, 4)) 右上=\(px(f, 635, 4)) 左下=\(px(f, 4, 355)) 右下=\(px(f, 635, 355)) (期望：右側比左側藍、下側比上側…見 shot)")
                        }
                    } else {
                        panel.reset()
                    }
                    let name = i == 0 ? "\(c.name)-\(tag)" : "\(c.name)-\(tag)-bg\(bgName)"
                    let r = render(panel, appearance: ap, backdrop: Palette.hex(bg), pad: 0, file: out.appendingPathComponent("\(name).png"))
                    for tf in textFields(in: panel) where !tf.stringValue.isEmpty {
                        let cr = contrast(r, region: r.region(of: tf, in: panel))
                        report.append(String(format: "CONTRAST %@ bg=#%@ [%@] %.2f", name, bgName, tf.stringValue as CVarArg, cr))
                    }
                }
            }
        }
    }

    /// 畫面上某個像素（影像座標：左上為原點）的 (r,g,b)。
    static func px(_ f: PreviewFrame?, _ x: Int, _ y: Int) -> String {
        guard let img = f?.image, let data = img.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return "-" }
        let o = y * img.bytesPerRow + x * 4   // BGRA
        return "(r\(p[o + 2]) g\(p[o + 1]) b\(p[o]))"
    }

    // MARK: 引導各步驟

    final class StubHost: OnboardingHost {
        var obRunning = true, obHasBackground = false, obBgSaveFailed = false
        var obEngineState = EngineState.live
        var obCountdown: Int?
        var obProblem: String?
        func obEnsureEngine() {}
        func obRequestRebg() {}
        func obToggleVanish() {}
        func obDemandChanged() {}
        func obDidClose() {}
    }

    static func renderOnboarding(_ out: URL, _ report: inout [String]) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("it-render-onboarding-\(getpid()).bin")
        defer { try? FileManager.default.removeItem(at: tmp) }
        struct C {
            let name: String; var model: OnboardingModel
            let state: UInt32; let progress: Float; let cd: UInt32; let person: Bool; let hand: Bool
        }
        func m(_ step: Int, _ f: (inout OnboardingModel) -> Void) -> OnboardingModel { var x = OnboardingModel(); x.step = step; f(&x); return x }
        let cases = [
            C(name: "onboarding-1-ask", model: m(1) { $0.camera = .notDetermined }, state: 0, progress: 0, cd: 0, person: true, hand: false),
            C(name: "onboarding-1-denied", model: m(1) { $0.camera = .denied }, state: 0, progress: 0, cd: 0, person: true, hand: false),
            C(name: "onboarding-2-ready", model: m(2) { $0.engineReady = true; $0.camera = .authorized }, state: 0, progress: 0, cd: 0, person: true, hand: false),
            C(name: "onboarding-2-keepbg", model: m(2) { $0.engineReady = true; $0.hasBackground = true; $0.camera = .authorized }, state: 0, progress: 0, cd: 0, person: true, hand: false),
            C(name: "onboarding-2-bgfailed", model: m(2) { $0.engineReady = true; $0.bgSaveFailed = true; $0.camera = .authorized }, state: 0, progress: 0, cd: 0, person: true, hand: false),
            C(name: "onboarding-2-countdown", model: m(2) { $0.engineReady = true; $0.countdown = 3; $0.camera = .authorized }, state: 5, progress: 0, cd: 3, person: true, hand: false),
            C(name: "onboarding-3-try", model: m(3) { $0.engineReady = true; $0.camera = .authorized }, state: 1, progress: 0.55, cd: 0, person: true, hand: true),
            C(name: "onboarding-3-success", model: m(3) { $0.engineReady = true; $0.succeeded = true; $0.camera = .authorized }, state: 3, progress: 0, cd: 0, person: false, hand: false),
        ]
        for c in cases {
            for (ap, tag, bgs) in [(aqua, "light", windowBGs), (dark, "dark", windowBGsDark)] {
                for (i, (bgName, bg)) in bgs.enumerated() {
                    let panel = PreviewPanelView(inset: 18)
                    let feed = makeFeed(tmp, state: c.state, progress: c.progress, countdown: c.cd, person: c.person, handUp: c.hand)
                    feed.register(panel)
                    let content = OnboardingContentView(panel: panel)
                    content.apply(c.model)
                    let name = i == 0 ? "\(c.name)-\(tag)" : "\(c.name)-\(tag)-bg\(bgName)"
                    let r = render(content, appearance: ap, backdrop: Palette.hex(bg), pad: 0, file: out.appendingPathComponent("\(name).png"))
                    for tf in textFields(in: content) where !tf.stringValue.isEmpty {
                        let cr = contrast(r, region: r.region(of: tf, in: content))
                        report.append(String(format: "CONTRAST %@ bg=#%@ [%@] %.2f", name, bgName, tf.stringValue.prefix(22) as CVarArg, cr))
                    }
                    for b in buttons(in: content) where !b.isBordered && !b.isHidden {
                        let cr = contrast(r, region: r.region(of: b, in: content))
                        report.append(String(format: "CONTRAST %@ bg=#%@ [按鈕：%@] %.2f", name, bgName, b.title as CVarArg, cr))
                    }
                }
            }
        }
    }

    static func buttons(in v: NSView) -> [NSButton] {
        var out: [NSButton] = []
        for s in v.subviews {
            if let b = s as? NSButton { out.append(b) }
            out += buttons(in: s)
        }
        return out
    }

    // MARK: 渲染與量測

    struct Rendered {
        let rep: NSBitmapImageRep
        let height: CGFloat
        func region(of v: NSView, in root: NSView) -> NSRect {
            let f = v.convert(v.bounds, to: root)
            // 轉成像素座標（左上為原點）；root 是翻轉座標（引導內容）時 y 本來就是由上往下
            if root.isFlipped {
                return NSRect(x: f.minX * RenderUI.scale, y: f.minY * RenderUI.scale, width: f.width * RenderUI.scale, height: f.height * RenderUI.scale)
            }
            return NSRect(x: f.minX * RenderUI.scale, y: (height - f.maxY) * RenderUI.scale,
                          width: f.width * RenderUI.scale, height: f.height * RenderUI.scale)
        }
    }

    /// 畫到 PNG（2x）。backdrop 非透明時先鋪底色（模擬毛玻璃底下的桌布）。不建立視窗。
    @discardableResult
    static func render(_ view: NSView, appearance: NSAppearance, backdrop: NSColor, pad: CGFloat, file: URL) -> Rendered {
        let size = view.frame.size
        let holder = NSView(frame: NSRect(origin: .zero, size: size))
        holder.appearance = appearance
        holder.wantsLayer = true
        if backdrop.alphaComponent > 0 { holder.layer?.backgroundColor = backdrop.cgColor }
        view.frame.origin = .zero
        holder.addSubview(view)
        holder.layoutSubtreeIfNeeded()
        holder.displayIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        holder.cacheDisplay(in: holder.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: file) }
        view.removeFromSuperview()
        return Rendered(rep: rep, height: size.height)
    }

    static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }

    /// 區域內：最常出現的顏色當背景，與它對比最大的像素當文字（反鋸齒的邊緣不算），回傳 WCAG 對比。
    static func contrast(_ r: Rendered, region: NSRect) -> Double {
        let rep = r.rep
        let x0 = max(0, Int(region.minX)), x1 = min(rep.pixelsWide, Int(region.maxX))
        let y0 = max(0, Int(region.minY)), y1 = min(rep.pixelsHigh, Int(region.maxY))
        guard x1 > x0, y1 > y0, let data = rep.bitmapData else { return 0 }
        let bpr = rep.bytesPerRow, spp = rep.samplesPerPixel
        var hist: [UInt32: Int] = [:]
        var colors: [UInt32] = []
        for y in y0..<y1 { for x in x0..<x1 {
            let p = data + y * bpr + x * spp
            let key = UInt32(p[0]) << 16 | UInt32(p[1]) << 8 | UInt32(p[2])
            hist[key, default: 0] += 1
            colors.append(key)
        } }
        guard let bgKey = hist.max(by: { $0.value < $1.value })?.key else { return 0 }
        func lum(_ k: UInt32) -> Double { luminance(Double((k >> 16) & 0xFF) / 255, Double((k >> 8) & 0xFF) / 255, Double(k & 0xFF) / 255) }
        let bgL = lum(bgKey)
        // 文字核心像素：與背景差異最大、且至少出現 3 次（排除孤立雜點）
        var best = bgKey, bestRatio = 1.0
        for (k, n) in hist where n >= 3 {
            let l = lum(k)
            let ratio = (max(l, bgL) + 0.05) / (min(l, bgL) + 0.05)
            if ratio > bestRatio { bestRatio = ratio; best = k }
        }
        _ = best
        return bestRatio
    }

    static func textFields(in v: NSView) -> [NSTextField] {
        var out: [NSTextField] = []
        for s in v.subviews {
            if let t = s as? NSTextField { out.append(t) }
            out += textFields(in: s)
        }
        return out
    }
}
