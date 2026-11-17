import AppKit
import AVFoundation

// MARK: - 第一次使用引導
//
// 三步、每步一句話（做什麼＋為什麼）：① 允許相機 → ② 拍背景 → ③ 當場兩指消失。
//
// 設計：視窗是系統原生（標題列、系統字型、系統按鈕），文字全用 Palette 的不透明顏色（深淺色都有對比）。
// 前兩步安靜、沒有任何裝飾；漫畫感只放在第 3 步成功的那一刻：預覽畫面四周瞬間長出一格漫畫分格
// （紙白底、集中線、墨框，與 HUD 的分格同一組線條），畫面本身不被蓋住——使用者要看得到自己消失的樣子，
// 消失特效（シュン！）本來就在畫面裡，引導只負責「框起來」。
// 步驟編號：這三步真的是依序的流程，所以標「第 N 步，共 3 步」。

// MARK: - 相機權限（測試時可模擬，不會跳出系統視窗）

enum CameraAuth {
    enum Status { case authorized, denied, notDetermined }

    /// 只有測試鉤子啟用（IT_TEST_CONTROL）且設了 IT_TEST_CAMERA_AUTH 才會有值；之後「要求權限」也只是模擬，不會跳系統視窗。
    private static var simulated: Status? = {
        switch TestHooks.cameraAuthOverride {
        case "authorized": return .authorized
        case "denied": return .denied
        case "notDetermined": return .notDetermined
        default: return nil
        }
    }()

    static var status: Status {
        if let s = simulated { return s }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        default: return .denied   // denied／restricted
        }
    }

    /// 跳出系統的相機權限詢問（只有 notDetermined 會真的跳）；完成時在主執行緒回呼。
    static func request(_ done: @escaping (Bool) -> Void) {
        if simulated != nil {
            TestHooks.log("EVENT onboarding request_camera")
            simulated = .authorized
            done(true)
            return
        }
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async { done(granted) }
        }
    }

    static func openSettings() {
        if simulated != nil { TestHooks.log("EVENT onboarding open_settings"); return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - 外殼提供給引導的東西

protocol OnboardingHost: AnyObject {
    /// 引擎已經 ready 且在執行中（rebg／toggle 才會被接受）。
    var obRunning: Bool { get }
    /// 重拍背景倒數中的 n（5…1，0＝擷取中）；沒在倒數是 nil。
    var obCountdown: Int? { get }
    /// 引擎目前的畫面狀態（第 3 步靠它判斷「出現了」「消失了」）。
    var obEngineState: EngineState { get }
    var obHasBackground: Bool { get }
    /// 背景存檔失敗的提示還在（下一次倒數或拍成功才清）。
    var obBgSaveFailed: Bool { get }
    /// 出了狀況時的一句話（例如引擎錯誤）；沒事是 nil。
    var obProblem: String? { get }
    /// 待命／錯誤時啟動引擎（已在跑就什麼都不做）。
    func obEnsureEngine()
    func obRequestRebg()
    func obToggleVanish()
    /// 引導的預覽需求可能變了（換步驟、關閉）：外殼重新對齊預覽（需求本身由引導的 `wantsPreview` 提供）。
    func obDemandChanged()
    /// 引導視窗關掉了（完成、跳過、關閉鈕都算）。
    func obDidClose()
}

// MARK: - 畫面狀態（離屏渲染測試也直接餵它）

struct OnboardingModel {
    var step = 1
    var camera: CameraAuth.Status = .notDetermined
    var engineReady = false
    var countdown: Int?
    var hasBackground = false
    var succeeded = false
    var problem: String?
    /// 第 2 步：背景沒存成功（引擎回 bg_save_failed）；主要按鈕仍可按，重按就是重試。
    var bgSaveFailed = false
}

enum OnboardingCopy {
    static let windowTitle = "瞬間移動 使用教學"
    static let titles = [1: "允許使用相機", 2: "拍一張背景", 3: "試試看，當場消失"]
    static let bodies = [
        1: "瞬間移動要讀取你的鏡頭畫面，才能在視訊裡把你變不見。",
        2: "倒數 5 秒內離開畫面，拍下空景，消失時才有背景補上。",
        3: "對著鏡頭做手勢，預覽裡的你會當場消失，開會時別人看到的也一樣。",
    ]
    static let instruction = "兩指併攏放在眉心，停一下"
    static let success = "成功！在 Google Meet 的鏡頭選 OBS Virtual Camera 就能用"
    static let skip = "跳過教學"
    static let bgSaveFailed = "背景沒存成功：確認磁碟空間後再按「開始倒數」"
}

// MARK: - 內容 view（固定大小、依 model 更新；不含視窗）

final class OnboardingContentView: NSView {
    static let size = NSSize(width: 540, height: 592)
    static let pad: CGFloat = 28
    static let innerWidth: CGFloat = 484
    static let stageHeight: CGFloat = 328   // 預覽格：畫面（留白 18）＋狀態列 40，畫面 448×252＝16:9

    var onPrimary: (() -> Void)?
    var onSecondary: (() -> Void)?
    var onSkip: (() -> Void)?
    let panel: PreviewPanelView

    private var builtStep = 0
    private var feedback = NSTextField()
    private var stageStatus: NSTextField?
    private var primary = NSButton()
    private var secondary = NSButton()
    private var skip = NSButton()

    override var isFlipped: Bool { true }   // 由上往下排版
    override var allowsVibrancy: Bool { false }

    init(panel: PreviewPanelView) {
        self.panel = panel
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ m: OnboardingModel) {
        if builtStep != m.step { build(step: m.step) }
        update(m)
    }

    // MARK: 靜態結構（每換一步重建一次）

    private func build(step: Int) {
        builtStep = step
        subviews.forEach { $0.removeFromSuperview() }
        let pad = Self.pad, w = Self.innerWidth

        let stepLabel = FlatLabel.single("第 \(step) 步，共 3 步", font: .systemFont(ofSize: 12), color: Palette.hudSubtext)
        stepLabel.sizeToFit()
        stepLabel.frame.origin = NSPoint(x: pad, y: 26)
        addSubview(stepLabel)
        let dots = StepDotsView(step: step)
        dots.frame = NSRect(x: pad + w - dots.frame.width, y: 26 + (stepLabel.frame.height - dots.frame.height) / 2,
                            width: dots.frame.width, height: dots.frame.height)
        addSubview(dots)

        let title = FlatLabel.single(OnboardingCopy.titles[step] ?? "", font: .systemFont(ofSize: 24, weight: .semibold), color: Palette.hudText)
        title.sizeToFit()
        title.frame.origin = NSPoint(x: pad, y: 50)
        addSubview(title)

        let body = NSTextField.wrappingLabel(OnboardingCopy.bodies[step] ?? "", font: .systemFont(ofSize: 14),
                                             color: Palette.hudSubtext, width: w)
        place(body, maxWidth: w, x: pad, y: 90)
        addSubview(body)

        let stage = NSRect(x: pad, y: 144, width: w, height: Self.stageHeight)
        stageStatus = nil
        if step == 1 {
            // 第 1 步：沒有預覽可看，中間放一個大字形（選單列同一組）＋目前權限狀態
            let g = NSImageView(frame: NSRect(x: stage.midX - 48, y: stage.minY + 70, width: 96, height: 96))
            g.image = MenubarGlyph.standby.imageOrFallback
            g.imageScaling = .scaleProportionallyUpOrDown
            g.contentTintColor = Palette.hudText
            g.setAccessibilityElement(false)
            addSubview(g)
            let s = NSTextField.wrappingLabel("", font: .systemFont(ofSize: 15, weight: .semibold), color: Palette.hudText,
                                              width: 400, alignment: .center)
            stageStatus = s   // 位置與大小由 update 的 place 決定
            addSubview(s)
        } else {
            panel.frame = stage
            addSubview(panel)
            panel.needsLayout = true
        }

        feedback = NSTextField.wrappingLabel("", font: .systemFont(ofSize: 14), color: Palette.hudText, width: w)   // 位置與大小由 update 的 place 決定
        addSubview(feedback)

        // 按鈕列：左「跳過教學」（純文字）、右（次要）＋主要
        skip = NSButton(title: OnboardingCopy.skip, target: self, action: #selector(skipTapped))
        skip.isBordered = false
        skip.attributedTitle = NSAttributedString(string: OnboardingCopy.skip, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: Palette.hudSubtext,
        ])
        skip.sizeToFit()
        skip.frame = NSRect(x: pad - 4, y: 536 + (32 - skip.frame.height) / 2, width: skip.frame.width + 8, height: skip.frame.height)
        addSubview(skip)

        primary = NSButton(title: "", target: self, action: #selector(primaryTapped))
        primary.bezelStyle = .push
        primary.controlSize = .large
        primary.keyEquivalent = "\r"
        addSubview(primary)
        secondary = NSButton(title: "沿用現有背景", target: self, action: #selector(secondaryTapped))
        secondary.bezelStyle = .push
        secondary.controlSize = .large
        addSubview(secondary)
    }

    /// 換行文字：寬度縮到「不增加行數的最窄」（平衡斷行，沒有孤字），高度依內容。
    private func place(_ l: NSTextField, maxWidth: CGFloat, x: CGFloat, y: CGFloat, centeredIn width: CGFloat? = nil) {
        let fit = l.fitBalanced(maxWidth: maxWidth)
        let fw = ceil(min(fit.size.width, fit.width))
        let originX = width.map { x + ($0 - fw) / 2 } ?? x
        l.frame = NSRect(x: originX, y: y, width: max(fw, 1), height: ceil(fit.size.height))
    }

    /// 依標題縮放按鈕（最小 96pt），回傳寬度；位置由呼叫端排。
    private func fit(_ b: NSButton) -> CGFloat {
        b.sizeToFit()
        return max(96, b.frame.width + 20)
    }

    // MARK: 動態內容（文字、按鈕狀態）

    private func update(_ m: OnboardingModel) {
        let pad = Self.pad, w = Self.innerWidth
        var feedbackText = ""
        var feedbackFont = NSFont.systemFont(ofSize: 14)
        var primaryTitle = ""
        var primaryEnabled = true
        var showSecondary = false
        var showSkip = true

        switch m.step {
        case 1:
            switch m.camera {
            case .notDetermined:
                stageStatus?.stringValue = "還沒允許使用相機"
                feedbackText = "按下按鈕後，系統會跳出詢問視窗，請選「好」。"
                primaryTitle = "允許相機"
            case .denied:
                stageStatus?.stringValue = "相機權限已關閉"
                feedbackText = "到 系統設定 → 隱私權與安全性 → 相機，打開「瞬間移動」，再回到這裡。"
                primaryTitle = "打開系統設定"
            case .authorized:
                stageStatus?.stringValue = "已允許使用相機"
                primaryTitle = "下一步"
            }
        case 2:
            if let p = m.problem {
                feedbackText = p; primaryTitle = "開始倒數"; primaryEnabled = false
            } else if let n = m.countdown {
                feedbackText = n > 0 ? "倒數 \(n)　請離開畫面" : "拍攝背景中，請不要動"
                feedbackFont = .systemFont(ofSize: 16, weight: .semibold)
                primaryTitle = "倒數中…"; primaryEnabled = false
            } else if !m.engineReady {
                feedbackText = "鏡頭準備中…"; primaryTitle = "開始倒數"; primaryEnabled = false
            } else if m.bgSaveFailed {
                feedbackText = OnboardingCopy.bgSaveFailed
                primaryTitle = "開始倒數"
                showSecondary = m.hasBackground   // 以前拍過的背景還在就仍可沿用
            } else {
                feedbackText = m.hasBackground ? "已經有背景了。想重拍就按「開始倒數」，不想就沿用。" : "按下「開始倒數」，然後離開畫面。"
                primaryTitle = "開始倒數"
                showSecondary = m.hasBackground
            }
        default:
            if m.succeeded {
                feedbackText = OnboardingCopy.success
                feedbackFont = .systemFont(ofSize: 16, weight: .semibold)
                showSkip = false
            } else if let p = m.problem {
                feedbackText = p
            } else {
                feedbackText = OnboardingCopy.instruction
                feedbackFont = .systemFont(ofSize: 16, weight: .semibold)
            }
            primaryTitle = "完成"
            primaryEnabled = m.succeeded
            panel.burst = m.succeeded
        }

        feedback.font = feedbackFont
        feedback.stringValue = feedbackText
        place(feedback, maxWidth: w, x: pad, y: 484)
        if let s = stageStatus { place(s, maxWidth: 400, x: pad, y: 328, centeredIn: w) }
        skip.isHidden = !showSkip

        primary.title = primaryTitle
        primary.isEnabled = primaryEnabled
        let pw = fit(primary)
        primary.frame = NSRect(x: pad + w - pw, y: 536, width: pw, height: 32)
        secondary.isHidden = !showSecondary
        let sw = fit(secondary)
        secondary.frame = NSRect(x: primary.frame.minX - 10 - sw, y: 536, width: sw, height: 32)
    }

    @objc private func primaryTapped() { onPrimary?() }
    @objc private func secondaryTapped() { onSecondary?() }
    @objc private func skipTapped() { onSkip?() }
}

/// 三個小橫條：目前這步最長、完成的實心、還沒到的只有外框（不靠顏色分辨）。
final class StepDotsView: NSView {
    private let step: Int
    init(step: Int) {
        self.step = step
        super.init(frame: NSRect(x: 0, y: 0, width: 36 + 22 * 2 + 6 * 2, height: 6))
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var allowsVibrancy: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            var x: CGFloat = 0
            for i in 1...3 {
                let w: CGFloat = i == step ? 36 : 22
                let r = NSRect(x: x + 0.5, y: 0.5, width: w - 1, height: bounds.height - 1)
                let p = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
                if i <= step { Palette.hudText.setFill(); p.fill() }
                else { Palette.keycapStroke.setStroke(); p.lineWidth = 1; p.stroke() }
                x += w + 6
            }
        }
    }
    override func viewDidChangeEffectiveAppearance() { needsDisplay = true }
}

// MARK: - 控制器（視窗、步驟轉換、事件）

final class OnboardingController: NSObject, NSWindowDelegate {
    private weak var host: OnboardingHost?
    private let feed: PreviewFeed
    private let panel = PreviewPanelView(inset: 18)
    private let content: OnboardingContentView
    private var window: NSWindow?
    private(set) var model = OnboardingModel()
    private(set) var isVisible = false
    private var authTimer: Timer?
    /// 第 3 步：使用者已經是「出現」狀態，之後的 gone 才算他自己做出來的消失（見 reconcileVanish）。
    private var armed = false
    /// 引導需要預覽共享檔（第 2、3 步；與「顯示預覽」勾選取聯集，由外殼合併）。
    var wantsPreview: Bool { isVisible && model.step >= 2 }

    init(host: OnboardingHost, feed: PreviewFeed) {
        self.host = host
        self.feed = feed
        content = OnboardingContentView(panel: panel)
        super.init()
        content.onPrimary = { [weak self] in self?.primaryAction() }
        content.onSecondary = { [weak self] in self?.secondaryAction() }
        content.onSkip = { [weak self] in self?.window?.performClose(nil) }
    }

    /// 打開（已經開著就移到最前面）。相機已授權就直接從第 2 步開始。
    func present() {
        let w = window ?? makeWindow()
        if !isVisible {
            isVisible = true
            Settings.onboardingDone = true   // 第一次出現就記下：中途關掉、當掉都不會每次啟動再跳出來
            feed.register(panel)
            model = OnboardingModel()
            model.camera = CameraAuth.status
            go(to: model.camera == .authorized ? 2 : 1)
            w.center()
        }
        NSApp.activate(ignoringOtherApps: true)   // 使用者剛打開 App／按了「使用教學…」：視窗要能直接操作
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
    }

    /// 測試用：等同使用者按關閉鈕。
    func performUserClose() { window?.performClose(nil) }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: OnboardingContentView.size),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = OnboardingCopy.windowTitle
        w.contentView = content
        w.isReleasedWhenClosed = false
        w.hidesOnDeactivate = false
        w.delegate = self
        window = w
        return w
    }

    // MARK: 步驟

    private func go(to step: Int) {
        model.step = step
        model.succeeded = false
        armed = false
        TestHooks.log("EVENT onboarding step \(step)")
        authTimer?.invalidate(); authTimer = nil
        if step == 1 {
            // 使用者去系統設定打開權限後回來：視窗不一定被點到，所以每秒看一次
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkCamera() }
            RunLoop.main.add(t, forMode: .common)
            authTimer = t
        } else {
            // 相機沒授權時引擎起不來，所以只有已授權（才會走到第 2 步）才啟動
            host?.obDemandChanged()
            host?.obEnsureEngine()
        }
        pullHostState()
        content.apply(model)
        if step == 1 { panel.burst = false }
        reconcileVanish()
    }

    /// 第 3 步的成功判斷（只在進第 3 步與每個 state 事件時評估）。還沒 armed 時：
    /// 現在是 gone → 請它出現（toggle，這樣才看得到「消失」）；不是 gone 也不是消失中 → armed。
    /// 消失中不送 toggle（引擎會忽略），等到 gone 再送。armed 之後 state 變成 gone ＝ 使用者自己做出來的消失 ＝ 成功。
    private func reconcileVanish() {
        guard model.step == 3, !model.succeeded, let h = host else { return }
        let s = h.obEngineState
        if armed {
            if s == .gone {
                model.succeeded = true
                TestHooks.log("EVENT onboarding success")
            }
        } else if s == .gone {
            h.obToggleVanish()
        } else if s != .vanishing {
            armed = true
        }
    }

    private func pullHostState() {
        guard let h = host else { return }
        model.engineReady = h.obRunning
        model.countdown = h.obCountdown
        model.hasBackground = h.obHasBackground
        model.problem = h.obProblem
        let failed = h.obBgSaveFailed
        if failed && !model.bgSaveFailed && model.step == 2 { TestHooks.log("EVENT onboarding bg_save_failed") }
        model.bgSaveFailed = failed
    }

    private func checkCamera() {
        guard isVisible, model.step == 1 else { return }
        model.camera = CameraAuth.status
        if model.camera == .authorized { go(to: 2) } else { content.apply(model) }
    }

    // MARK: 按鈕動作（測試用 FIFO 指令也呼叫這幾個）

    func primaryAction() {
        guard isVisible else { return }
        switch model.step {
        case 1:
            switch CameraAuth.status {
            case .notDetermined: CameraAuth.request { [weak self] _ in self?.checkCamera() }
            case .denied: CameraAuth.openSettings()
            case .authorized: checkCamera()
            }
        case 2:
            guard host?.obRunning == true, host?.obCountdown == nil else { return }
            host?.obRequestRebg()
        default:
            if model.succeeded { finish() }
        }
    }

    /// 第 2 步的「沿用現有背景」。
    func secondaryAction() {
        guard isVisible, model.step == 2, host?.obHasBackground == true, host?.obCountdown == nil else { return }
        go(to: 3)
    }

    private func finish() {
        TestHooks.log("EVENT onboarding done")
        window?.close()
    }

    // MARK: 外殼轉來的事件（AppDelegate 處理完之後才呼叫，host 的狀態已是最新）

    func handle(event name: String, _ ev: [String: Any]) {
        guard isVisible else { return }
        switch name {
        case "bg_saved":
            if model.step == 2 { go(to: 3); return }
        case "state":
            reconcileVanish()
        default: break
        }
        hostChanged()
    }

    /// 外殼的階段、倒數、錯誤等有變時呼叫（只更新文字與按鈕）。
    func hostChanged() {
        guard isVisible else { return }
        pullHostState()
        content.apply(model)
    }

    // MARK: NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard isVisible else { return }
        isVisible = false
        authTimer?.invalidate(); authTimer = nil
        feed.unregister(panel)
        panel.burst = false
        host?.obDemandChanged()
        TestHooks.log("EVENT onboarding close")
        host?.obDidClose()
    }
}
