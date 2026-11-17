import AppKit
import AVFoundation
import Carbon

// MARK: - 設定（UserDefaults）

enum Settings {
    private static let d = TestHooks.isolated ? UserDefaults(suiteName: TestHooks.defaultsSuite)! : UserDefaults.standard
    /// nil = 自動（MacBook → iPhone），不傳 --camera-name。
    static var cameraName: String? {
        get { d.string(forKey: "cameraName") }
        set { d.set(newValue, forKey: "cameraName") }
    }
    static var fx: String {
        get { d.string(forKey: "fx") ?? "manga" }
        set { d.set(newValue, forKey: "fx") }
    }
    static var preview: Bool {
        get { d.bool(forKey: "preview") }
        set { d.set(newValue, forKey: "preview") }
    }
    /// 第一次使用引導出現過了（第一次出現就記下，中途關掉也算）。
    static var onboardingDone: Bool {
        get { d.bool(forKey: "onboardingDone") }
        set { d.set(newValue, forKey: "onboardingDone") }
    }
}

let effectChoices: [(id: String, title: String)] = [
    ("manga", "漫畫（預設）"), ("goku", "金色光暈"), ("classic", "經典"),
]

let loginAgentLabel = "local.instant-transmission"
var loginAgentURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(loginAgentLabel).plist")
}
var appSupportDir: URL {
    if let p = TestHooks.dataDirOverride { return URL(fileURLWithPath: p, isDirectory: true) }  // 測試用，見 TestHooks
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/瞬間移動")
}
var engineLogURL: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/瞬間移動/engine.log")
}

// MARK: - 共用文案（選單項目標題、錯誤說明、HUD 提示引用同一份，改名只改這裡）

enum Labels {
    static let restart = "重新開始"
    static let rebg = "重拍背景"
    /// 引擎不是自己報了具體原因就結束（崩潰、被殺、內部錯誤）時的說明：不放結束代碼與例外原文（那些只進 NSLog／engine.log）。
    static let crashShort = "意外停止"
    static var crashDetail: String {
        let logPath = (engineLogURL.path as NSString).abbreviatingWithTildeInPath
        // 每句一行、路徑獨立一行（\n）：不然會在字詞或路徑中間斷行（「若再發／生」「Logs/瞬／間移動」）。記錄檔裡的換行由 TestHooks.log 轉成空白。
        return "按「\(restart)」再試一次。\n若再發生，請把記錄檔提供給開發者：\n\(logPath)"
    }
    static let popupHint = "看不到圖示？按 ⌃⌥⌘M 在游標處叫出選單"
    static let onboarding = "使用教學…"
    /// 熱鍵提示：HUD 與選單共用，動作名稱與選單項目一致（消失／出現、叫出選單）。
    static let keyToggle = "⌃⌥⌘T 消失／出現"
    static let keyMenu = "⌃⌥⌘M 叫出選單"
}

// MARK: - HUD 內容（文案集中在這裡；離屏渲染測試也直接用，不重抄一份）

extension HUDContent {
    static func launched(camera: String?, needBg: Bool) -> HUDContent {
        var lines: [(text: String, style: HUDLineStyle)] = [(camera ?? "鏡頭", .name)]
        if needBg { lines.append(("尚未拍背景：⌃⌥⌘M →「\(Labels.rebg)」", .warning)) }
        lines.append((Labels.keyToggle, .key))
        lines.append((Labels.keyMenu, .key))
        return HUDContent(glyph: .live, title: "瞬間移動：輸出中", lines: lines, hold: needBg ? 3.2 : 2.2)
    }

    static func failed(short: String?, detail: String?) -> HUDContent {
        var lines: [(text: String, style: HUDLineStyle)] = []
        if let d = detail { lines.append((d, .secondary)) }
        lines.append(("\(Labels.keyMenu) → \(Labels.restart)", .key))
        return HUDContent(glyph: .error, title: "瞬間移動：\(short ?? "發生錯誤")", lines: lines, hold: 4)
    }
}

// MARK: - 選單自訂 view 的共用尺寸

/// 狀態行與說明行共用的左邊線與寬度：圖示 x=14、文字 x=32（沒有圖示時文字貼 x=14）。
enum MenuLine {
    static let iconX: CGFloat = 14
    static let textX: CGFloat = 32
    static let minWidth: CGFloat = 240
    static let trailingPad: CGFloat = 14
}

// MARK: - 第一行狀態（自訂 view：停用的選單項目會被畫成灰字，狀態要一眼看清楚所以不用）

final class StatusLineView: NSView {
    private static let height: CGFloat = 28
    private static let trailingPad: CGFloat = 18   // 狀態文字右邊多留一點（說明行是 MenuLine.trailingPad）
    private let dot = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: MenuLine.minWidth, height: Self.height))
        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        label.lineBreakMode = .byClipping
        addSubview(dot)
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(text: String, dotImage: NSImage?) {
        label.stringValue = text
        label.sizeToFit()
        dot.image = dotImage
        frame.size = NSSize(width: max(MenuLine.minWidth, MenuLine.textX + label.frame.width + Self.trailingPad), height: Self.height)
        dot.frame = NSRect(x: MenuLine.iconX, y: (Self.height - 12) / 2, width: 12, height: 12)
        label.setFrameOrigin(NSPoint(x: MenuLine.textX, y: (Self.height - label.frame.height) / 2))
    }
}

// MARK: - 說明文字行（自訂 view：停用的選單項目一律被 AppKit 畫成灰字、對比約 2.3:1，不管 attributedTitle 設了什麼顏色）

/// 多行、會自動換行的說明文字，可帶左邊的小圖示。用在「錯誤的下一步」與選單最下面的熱鍵提示，
/// 這兩行都不能點，但一定要讀得清楚，所以不能用停用的 NSMenuItem 來畫。
/// 輔助使用（AX）讀的是所屬 NSMenuItem 的 title，view 自己不另外設。
final class NoteLineView: NSView {
    private let icon = NSImageView()
    private let label: NSTextField
    private var shownText = ""
    private static let textWidth: CGFloat = 300
    private static let vPad: CGFloat = 5

    /// 不吃選單的毛玻璃（vibrancy）：文字用不透明的 Palette 顏色，對比不取決於桌布。
    override var allowsVibrancy: Bool { false }

    init(color: NSColor, symbol: String?, fontSize: CGFloat = 13) {
        label = NSTextField.wrappingLabel("", font: NSFont.systemFont(ofSize: fontSize), color: color, width: Self.textWidth)
        super.init(frame: NSRect(x: 0, y: 0, width: MenuLine.minWidth, height: 28))
        addSubview(label)
        if let symbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.contentTintColor = color
            addSubview(icon)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(text: String) {
        guard text != shownText else { return }
        shownText = text
        label.stringValue = text
        let hasIcon = icon.image != nil
        let textX = hasIcon ? MenuLine.textX : MenuLine.iconX
        // 平衡斷行：兩行時縮到剛好兩行、各行差不多長，不剩孤字
        let size = label.fitBalanced(maxWidth: Self.textWidth).size
        let h = ceil(size.height)
        frame.size = NSSize(width: textX + Self.textWidth + MenuLine.trailingPad, height: h + Self.vPad * 2)
        // view 不翻轉：原點在左下。文字區頂端對齊；圖示對齊第一行
        label.frame = NSRect(x: textX, y: Self.vPad, width: ceil(size.width), height: h)
        if hasIcon {
            icon.frame = NSRect(x: MenuLine.iconX, y: frame.height - Self.vPad - 16, width: 14, height: 14)
        }
    }
}

// MARK: - 狀態

/// 外殼的階段。**只有 `AppDelegate.transition(to:_:)` 會改它**，轉換必須在 `allowedTransitions` 裡。
enum Phase: Equatable {
    case standby
    /// attempt：第幾次啟動；啟動流程中非同步的步驟（先請 OBS 結束）回來時用它確認「還是我那一次」。
    case starting(attempt: Int)
    case running
    /// restart：引擎收乾淨後是否接著重新啟動（換鏡頭）。這個意圖只活在這個階段裡，離開階段（例如結束）就沒了。
    case stopping(restart: Bool)
    case error
    /// App 正在結束：終點，沒有任何轉換能離開。
    case quitting

    enum Kind: Hashable { case standby, starting, running, stopping, error, quitting }
    var kind: Kind {
        switch self {
        case .standby: return .standby
        case .starting: return .starting
        case .running: return .running
        case .stopping: return .stopping
        case .error: return .error
        case .quitting: return .quitting
        }
    }
    var label: String {
        switch self {
        case .stopping(let restart): return restart ? "stopping+restart" : "stopping"
        default: return "\(kind)"
        }
    }
}

/// 允許的階段轉換表。不在表裡的轉換會被記錄（NSLog）並忽略。
/// 不變式（transition 內另外檢查）：進入 .standby／.starting 時不得還有引擎（engine == nil）。
private let allowedTransitions: [Phase.Kind: Set<Phase.Kind>] = [
    .standby: [.starting, .quitting],
    .starting: [.running, .stopping, .error, .quitting],
    .running: [.stopping, .error, .quitting],
    .stopping: [.standby, .starting, .quitting],
    .error: [.starting, .stopping, .quitting],
    .quitting: [],
]

/// 把區塊排到主執行緒的 run loop 上執行，**不走 main queue**。
/// 不能在 main queue 的區塊裡直接呼叫 `NSApp.terminate`：applicationShouldTerminate 回 `.terminateLater` 時，
/// terminate: 會在原地跑巢狀 run loop 等 reply；但這個巢狀 loop 是從 main queue 的區塊裡跑起來的，
/// main queue 是串列的、正在忙，`DispatchQueue.main.async { reply }` 永遠排不到 → 外殼卡死。
/// 所以會呼叫 terminate 的來源（訊號處理器、測試用控制通道的 `quit`）都用這個函式。
func performOnMainRunLoop(_ block: @escaping () -> Void) {
    RunLoop.main.perform(inModes: [.common], block: block)
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

/// 熱鍵（Carbon RegisterEventHotKey，不需要輔助使用權限）：id 1＝⌃⌥⌘T 消失／出現，id 2＝⌃⌥⌘M 在游標處叫出選單。
private let hotKeyIDToggle: UInt32 = 1
private let hotKeyIDMenu: UInt32 = 2

private func hotKeyHandler(_: EventHandlerCallRef?, _ event: EventRef?, _: UnsafeMutableRawPointer?) -> OSStatus {
    var hk = EventHotKeyID()
    let st = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                               nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
    guard st == noErr else { return st }
    switch hk.id {
    case hotKeyIDToggle:
        DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.toggleVanish() }
    case hotKeyIDMenu:
        // popUp 會一直卡到選單關閉：不能放在 main queue 的區塊裡（原因見 performOnMainRunLoop）
        performOnMainRunLoop { (NSApp.delegate as? AppDelegate)?.popUpMenuAtCursor() }
    default:
        break
    }
    return noErr
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // 選單與圖示
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let statusLine = NSMenuItem()
    private let statusView = StatusLineView()
    private let hintLine = NSMenuItem()
    private let detailView = NoteLineView(color: Palette.noteText, symbol: "info.circle")  // 錯誤的下一步（不能點，所以用 view 畫，不用停用項目）
    private let startStopItem = NSMenuItem()
    private let toggleItem = NSMenuItem()
    private let rebgItem = NSMenuItem()
    private let cameraItem = NSMenuItem(title: "鏡頭", action: nil, keyEquivalent: "")
    private let cameraMenu = NSMenu()
    private let fxItem = NSMenuItem(title: "特效", action: nil, keyEquivalent: "")
    private let fxMenu = NSMenu()
    private let previewItem = NSMenuItem()
    private let loginItem = NSMenuItem()
    private let onboardingItem = NSMenuItem()
    private let quitItem = NSMenuItem()
    private let popupHintLine = NSMenuItem()
    private let popupHintView = NoteLineView(color: Palette.footerText, symbol: nil, fontSize: 12)
    /// 主選單正在顯示（從狀態列圖示或 ⌃⌥⌘M 打開的都算）。
    private var menuOpen = false
    private let hud = HUDController()
    // 原生預覽與第一次使用引導
    private let previewFeed = PreviewFeed()
    private lazy var previewWindow = PreviewWindowController(feed: previewFeed)
    private var onboarding: OnboardingController?
    /// 外殼認為引擎目前的預覽狀態：啟動參數帶 --preview 或送指令時先記下（免得在引擎回覆前重複送），preview 事件再校正。
    private var engPreviewOn = false
    /// 引擎回報過 preview_failed：需求不變就不再重送（否則「要求 → 失敗 → 又要求」會一直轉）；需求變成「不要」或換一次引擎時清掉。
    private var previewFailed = false
    /// 預覽的需求只有這一處決定：「顯示預覽」勾選 ∪ 引導第 2、3 步（引導自己算，見 OnboardingController.wantsPreview）。
    private var desiredPreview: Bool { Settings.preview || onboarding?.wantsPreview == true }
    /// 自動啟動（開 App、引導需要引擎）被擋住、等引導第 1 步授權後補啟動：引導關掉（含跳過）時補；任何一次啟動都會清掉它。
    private var autoStartPending = false
    /// 引導開著、停在第 1 步而且相機還沒授權：這時自動啟動引擎會讓它自己跳系統詢問、或 no_camera 錯誤蓋在引導上。
    private var onboardingBlocksAutoStart: Bool {
        guard let o = onboarding, o.isVisible, o.model.step == 1 else { return false }
        return CameraAuth.status != .authorized
    }

    // 引擎與狀態
    private(set) var phase: Phase = .standby
    /// 不變式：engine != nil 代表它的 onExit 還沒到。只有 engineExited 與啟動失敗的路徑會清掉它，
    /// 所以「舊引擎的結束回呼還在路上」時 engine 仍在，不可能被換成新的。
    private var engine: Engine?
    private var attemptCounter = 0
    private var cameraName: String?
    private var engState = EngineState.live
    private var countdown: Int?
    private var needBg = false
    private var noFrames = false
    private var errorShort: String?
    private var errorDetail: String?
    /// 背景沒存成功的暫時提示；下一次重拍背景、拍成功或重新啟動時清掉。
    private var bgHint: String?
    /// 上一次寫進狀態檔的第一行文字（只在變化時記錄）。
    private var lastRow1: String?
    private var hotKeyRef: EventHotKeyRef?
    private var menuHotKeyRef: EventHotKeyRef?
    private var signalSources: [DispatchSourceSignal] = []
    /// 引擎狀態是「已消失」或「消失中」（選單顯示「出現」、圖示改成虛線人像）。
    private var isGone: Bool { engState.isGone }

    // MARK: 啟動

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 已有另一個實例在跑就退出，避免兩個引擎搶虛擬鏡頭。
        let mine = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != mine }
        if !others.isEmpty && !TestHooks.enabled { NSApp.terminate(nil); return }

        if let a = TestHooks.appearanceOverride { NSApp.appearance = a }
        buildMenu()
        installHotKey()
        installSignalHandlers()
        installTestControl()
        refresh()

        previewWindow.onUserClose = { [weak self] in self?.previewWindowClosedByUser() }
        if !CommandLine.arguments.dropFirst().contains("--login") {
            // 先開引導再要求啟動：引導停在第 1 步等授權時，requestStart 的閘門看得到它、會把啟動延後
            if shouldAutoOnboard() { showOnboarding() }
            requestStart()
        }
    }

    /// 啟動時要不要自動顯示引導：IT_TEST_ONBOARDING（force／skip）優先；沒設就看 onboardingDone（只有第一次顯示）。
    /// 呼叫端已排除 `--login`（登入時啟動不打擾使用者）。
    private func shouldAutoOnboard() -> Bool {
        switch TestHooks.onboardingMode {
        case "force": return true
        case "skip": return false
        default: return !Settings.onboardingDone   // 測試環境的設定存在獨立網域，所以乾淨網域＝第一次；測試的啟動輔助函式一律明確傳 skip
        }
    }

    private func showOnboarding() {
        if onboarding == nil { onboarding = OnboardingController(host: self, feed: previewFeed) }
        onboarding?.present()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 手動打開 App ＝ 開始輸出（待命與錯誤才會動作，其他階段 requestStart 自己忽略）；
        // 引導第 1 步還在等相機授權時 requestStart 的閘門會擋住，引導關掉時才補
        requestStart()
        if onboarding?.isVisible == true { showOnboarding() }   // 引導還開著：移到最前面
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if phase != .quitting { transition(to: .quitting) }
        TestHooks.log("EVENT quit_begin")
        menu.cancelTracking()   // 選單若開著（⌃⌥⌘M 叫出來的 popUp 會卡住 run loop），先收掉，結束流程才走得下去
        guard let e = engine else { return .terminateNow }
        // 引擎還沒回報結束：非阻塞地收掉它，engineExited 在 .quitting 時才回覆「可以結束」。
        e.stop()
        // 最後保險：10 秒後引擎還沒回報就直接 SIGKILL 並離開（正常路徑 quit→4s→SIGTERM→2s→SIGKILL 約 6 秒）。
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { e.forceKill(); exit(0) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine?.forceKill()
    }

    /// SIGTERM／SIGINT → 正常結束流程。訊號來源放在背景 queue，再用 `performOnMainRunLoop` 排到主執行緒呼叫 terminate
    /// （原因見該函式）。
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler { performOnMainRunLoop { NSApp.terminate(nil) } }
            src.resume()
            signalSources.append(src)
        }
    }

    private func installHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 1, &spec, nil, nil)
        let mods = UInt32(controlKey | optionKey | cmdKey)
        let sig = OSType(0x49545458)  // 'ITTX'
        RegisterEventHotKey(UInt32(kVK_ANSI_T), mods, EventHotKeyID(signature: sig, id: hotKeyIDToggle),
                            GetApplicationEventTarget(), 0, &hotKeyRef)
        RegisterEventHotKey(UInt32(kVK_ANSI_M), mods, EventHotKeyID(signature: sig, id: hotKeyIDMenu),
                            GetApplicationEventTarget(), 0, &menuHotKeyRef)
    }

    /// ⌃⌥⌘M：在游標處彈出同一個選單（選單列圖示被擠出螢幕時的備援入口）。
    /// 必須在主執行緒的 run loop 上呼叫（不是 main queue）：popUp 會一直卡到選單關閉。
    /// 選單已經開著時再按一次就收起來。
    func popUpMenuAtCursor() {
        if menuOpen { menu.cancelTracking(); return }
        guard phase != .quitting else { return }
        TestHooks.log("EVENT popup")
        // 這個 refresh() 不能拿掉：menuOrigin() 要用 menu.size 算位置，而選單大小要等狀態列／提示行更新後才對；
        // menuWillOpen 的 refresh 發生在 popUp 之後，趕不上算位置。
        refresh()
        menu.popUp(positioning: nil, at: menuOrigin(), in: nil)
    }

    /// 選單左上角的位置：預設是游標處；游標靠近螢幕下緣／右緣時往上、往左挪，讓整份選單放得下
    /// （放不下的話 macOS 會把選單縮成要捲動的樣子，最下面的「結束」就看不到）。
    private func menuOrigin() -> NSPoint {
        var p = NSEvent.mouseLocation
        guard let screen = NSScreen.underCursor else { return p }
        let vis = screen.visibleFrame
        let size = menu.size
        if p.y - size.height < vis.minY { p.y = min(vis.maxY, vis.minY + size.height) }
        if p.x + size.width > vis.maxX { p.x = max(vis.minX, vis.maxX - size.width) }
        return p
    }

    // MARK: 引擎生命週期

    /// 唯一會改 `phase` 的地方。不在 `allowedTransitions` 的轉換、或違反「standby／starting 時沒有引擎」的轉換，
    /// 都會記錄後忽略並回傳 false。`apply` 在階段改變後、更新畫面前執行（用來同時更新該階段的顯示欄位）。
    @discardableResult
    private func transition(to new: Phase, _ apply: () -> Void = {}) -> Bool {
        let from = phase
        guard allowedTransitions[from.kind]?.contains(new.kind) == true else {
            NSLog("lifecycle: 不允許的轉換 %@ -> %@，忽略", from.label, new.label)
            return false
        }
        if (new.kind == .standby || new.kind == .starting) && engine != nil {
            NSLog("lifecycle: 引擎還沒結束，不能進入 %@，忽略", new.label)
            return false
        }
        phase = new
        if new.kind != .running && new.kind != .error { hud.dismiss() }   // 離開執行中／錯誤就收掉還沒消失的提示
        if new.kind == .standby || new.kind == .starting { resetRunState() }
        apply()
        refresh()
        TestHooks.log("PHASE \(new.label) | \(statusDescription().text) | \(hintText()?.text ?? "")")
        return true
    }

    /// 回傳 (執行檔, 放在標準引擎參數前面的參數, 放在後面的參數)，測試用環境變數見 TestHooks：
    /// 設了 IT_ENGINE 時 IT_ENGINE_ARGS 是直譯器參數（前面）；沒設時是附加給內建引擎的參數（後面）。
    private func engineExecutable() -> (URL, [String], [String]) {
        let testArgs = TestHooks.engineArgs
        if let path = TestHooks.engineOverride {
            return (URL(fileURLWithPath: path), testArgs, [])
        }
        let url = (Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")).appendingPathComponent("engine/engine")
        return (url, [], testArgs)
    }

    /// 「開始」／「重新開始」的唯一入口（也是自動啟動的閘門）。在 .error 且舊引擎還沒回報結束時，先收乾淨再開（stopping(restart:)），不會有兩個引擎。
    /// userInitiated 是使用者明確按的（選單開始／重新開始、選鏡頭、測試的 start）：不受引導擋；自動啟動（開 App、重新開啟、引導需要引擎）
    /// 在引導第 1 步等授權時只記下 autoStartPending 就返回，之後引導關掉再補。
    private func requestStart(userInitiated: Bool = false) {
        if !userInitiated && onboardingBlocksAutoStart {
            autoStartPending = true
            return
        }
        switch phase {
        case .standby: beginStarting()
        case .error:
            if engine == nil { beginStarting() } else { beginStopping(restart: true) }
        case .starting, .running, .stopping, .quitting: break
        }
    }

    private func beginStarting() {
        attemptCounter += 1
        let attempt = attemptCounter
        guard transition(to: .starting(attempt: attempt)) else { return }
        autoStartPending = false
        DispatchQueue.global().async {
            Self.quitOBSIfRunning()
            DispatchQueue.main.async { self.launchEngine(attempt: attempt) }
        }
    }

    /// OBS 開著會佔住虛擬鏡頭，先請它結束（最多等 3 秒）。測試模式只記錄、不動真的 OBS。
    private static func quitOBSIfRunning() {
        TestHooks.log("EVENT obs_quit_invoked")
        if TestHooks.enabled { return }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio")
        guard !apps.isEmpty else { return }
        apps.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, apps.contains(where: { !$0.isTerminated }) { usleep(100_000) }
    }

    private func launchEngine(attempt: Int) {
        // 請 OBS 結束的期間使用者可能按了停止、換鏡頭或結束：只有「仍是這一次啟動」才往下。
        guard phase == .starting(attempt: attempt), engine == nil else { return }
        let (exe, prefixArgs, suffixArgs) = engineExecutable()
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            NSLog("launch: 找不到引擎 %@", exe.path)
            fail(short: "無法啟動", detail: "找不到程式檔案。請重新安裝 瞬間移動")
            return
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: engineLogURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // MediaPipe 很吵：超過 5MB 就換成 engine.log.1（只留一份舊的），記錄檔才不會無限長大。
        if let size = (try? fm.attributesOfItem(atPath: engineLogURL.path))?[.size] as? Int, size > 5_000_000 {
            let old = engineLogURL.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: engineLogURL, to: old)
        }
        if !fm.fileExists(atPath: engineLogURL.path) { fm.createFile(atPath: engineLogURL.path, contents: nil) }
        guard let log = try? FileHandle(forWritingTo: engineLogURL) else {
            NSLog("launch: 無法寫入記錄檔 %@", engineLogURL.path)
            fail(short: "無法啟動", detail: "無法建立記錄檔。確認磁碟空間後按「\(Labels.restart)」再試一次")
            return
        }
        _ = try? log.seekToEnd()

        // 設了 IT_ENGINE 時 IT_ENGINE_ARGS 放最前面：它是 `-u script.py` 這類直譯器參數，必須在引擎參數之前；
        // 沒設時（內建引擎）它放最後面，讓測試參數（--video-file 等）接在前面的標準參數之後。
        var args = prefixArgs + ["--control", "--data-dir", appSupportDir.path + "/"]
        if let cam = Settings.cameraName { args += ["--camera-name", cam] }
        args += ["--fx", Settings.fx]
        if desiredPreview { args.append("--preview") }
        engPreviewOn = desiredPreview   // 啟動參數已要求預覽；之後需求變了由 reconcilePreview 補送
        args += suffixArgs

        let e = Engine()
        e.onEvent = { [weak self] eng, ev in self?.engineEvent(eng, ev) }
        e.onExit = { [weak self] eng, status in self?.engineExited(eng, status: status) }
        do {
            try e.start(executable: exe, arguments: args, stderrLog: log)
        } catch {
            NSLog("launch: 無法啟動引擎：%@", error.localizedDescription)
            fail(short: "無法啟動", detail: "按「\(Labels.restart)」再試一次；再發生的話請重新安裝 瞬間移動")
            return
        }
        engine = e
        TestHooks.log("EVENT engine_launched")
    }

    /// 停止引擎。引擎收乾淨（engineExited）之後才會離開 .stopping：restart 為 true 就接著重新啟動，否則回待命。
    private func beginStopping(restart: Bool) {
        guard transition(to: .stopping(restart: restart)) else { return }
        if let e = engine { e.stop() } else { finishStopping() }
    }

    /// 在 .stopping 且已沒有引擎時呼叫。
    private func finishStopping() {
        guard case .stopping(let restart) = phase, engine == nil else { return }
        if restart { beginStarting() } else { transition(to: .standby) }
    }

    // MARK: 引擎回呼（唯一的檢查點：不是「現在這一個引擎」的一律丟掉）

    private func engineEvent(_ e: Engine, _ ev: [String: Any]) {
        guard e === engine else {
            NSLog("lifecycle: 丟掉非目前引擎的事件 %@", String(describing: ev["event"]))
            return
        }
        handle(event: ev)
        if let name = ev["event"] as? String { onboarding?.handle(event: name, ev) }   // 外殼狀態更新完才轉給引導
    }

    private func engineExited(_ e: Engine, status: Int32) {
        guard e === engine else {
            NSLog("lifecycle: 丟掉非目前引擎的結束（代碼 %d）", status)
            return
        }
        engine = nil
        teardownPreview()   // 引擎正常結束只刪檔、不送 preview on=false：視窗要自己收；「顯示預覽」的勾選留著，下次啟動再開
        switch phase {
        case .starting, .running:
            // 沒有先送致命錯誤就結束（崩潰、被殺、內部錯誤）：結束代碼只進記錄，畫面上是白話說明
            NSLog("lifecycle: 引擎意外結束（代碼 %d）", status)
            fail(short: Labels.crashShort, detail: Labels.crashDetail)
        case .error:
            break  // 致命錯誤已經顯示了，引擎只是收尾結束
        case .stopping:
            finishStopping()
        case .quitting:
            NSApp.reply(toApplicationShouldTerminate: true)
            // 保險：reply 若沒讓程式結束（例如卡在別的 modal 流程），引擎已收掉，直接離開。
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { exit(0) }
        case .standby:
            NSLog("lifecycle: 待命中收到引擎結束，不應發生")
        }
    }

    /// 致命錯誤：只有啟動中／執行中能轉成錯誤；停止中收到的由轉換表擋掉（不會冒出可按的「重新開始」）。
    private func fail(short: String, detail: String?) {
        let entered = transition(to: .error) {
            self.errorShort = short
            self.errorDetail = detail
            self.countdown = nil
        }
        if entered { showHUD() }
    }

    private func resetRunState() {
        cameraName = nil
        engState = .live
        countdown = nil
        needBg = false
        noFrames = false
        errorShort = nil
        errorDetail = nil
        bgHint = nil
        previewFailed = false
        teardownPreview()
    }

    /// 放掉預覽共享檔、收起預覽視窗（程式端收起，不算使用者關閉、不改「顯示預覽」勾選）；引擎端的預覽也視為已關。
    private func teardownPreview() {
        previewFeed.detach()
        previewWindow.hide()
        engPreviewOn = false
    }

    // MARK: 啟動提示（HUD）

    /// 依目前階段組 HUD 內容：執行中＝輸出中＋鏡頭＋熱鍵；錯誤＝簡短原因＋下一步。其他階段不顯示。
    private func hudContent() -> HUDContent? {
        switch phase {
        case .running: return .launched(camera: cameraName, needBg: needBg)
        case .error: return .failed(short: errorShort, detail: errorDetail)
        default: return nil
        }
    }

    private func showHUD() {
        if onboarding?.isVisible == true { return }   // 引導開著：它自己會講狀態，HUD 不蓋上去
        guard let c = hudContent(), hud.show(c) else { return }   // 沒有螢幕、沒真的顯示時不記 EVENT hud
        TestHooks.log("EVENT hud \(c.oneLine)")
    }

    // MARK: 事件

    private func handle(event ev: [String: Any]) {
        guard let name = ev["event"] as? String else { return }
        switch name {
        case "ready":
            // 只有啟動中能變執行中；停止中／結束中／錯誤中遲來的 ready 會被轉換表擋掉。
            let entered = transition(to: .running) {
                self.cameraName = ev["camera"] as? String
                self.needBg = !((ev["has_bg"] as? Bool) ?? true)
            }
            if entered { showHUD() }   // 手動開啟／選單開始／重新開啟／換鏡頭重啟都會到這裡；--login 待命不會
            return  // transition 已經 refresh（預覽需求也在 refresh 裡對齊）
        case "state":
            if let s = ev["state"] as? String { engState = EngineState(event: s) ?? .live; TestHooks.log("EVENT state \(s)") }   // 不認得的字串當輸出中，記錄仍寫原字串
            noFrames = false
        case "need_bg":
            // need_bg 比 HUD 晚到、HUD 還沒有「尚未拍背景」那一行時才補上；ready 已帶 has_bg=false 時 HUD 早就有了，不重建面板
            let hadLine = needBg
            needBg = true
            if !hadLine && hud.isVisible { showHUD() }
        case "countdown":
            countdown = ev["n"] as? Int
            bgHint = nil   // 新的一輪倒數開始：舊的「沒存成功」提示作廢
        case "bg_saved":
            countdown = nil
            needBg = false
            bgHint = nil
        case "error":
            handleError(code: ev["code"] as? String ?? "", msg: ev["msg"] as? String ?? "")
            return  // 需要更新畫面的分支自己 refresh
        case "fx", "preview":
            // 引擎確認收到：外殼狀態已在送指令時更新，這裡只留測試用記錄（沒設 IT_TEST_STATUS 時不做事）
            TestHooks.log("EVENT \(name) \(ev["fx"] ?? ev["on"] ?? "")")
            if name == "preview" { handlePreviewEvent(ev) }
            return
        default:
            return  // bye：只是確認
        }
        refresh()
    }

    private func handleError(code: String, msg: String) {
        switch code {
        case "no_camera":
            fail(short: "找不到有畫面的鏡頭",
                 detail: "確認 iPhone 在旁邊，或到 系統設定 → 隱私權與安全性 → 相機 允許 瞬間移動")
        case "vcam_busy":
            fail(short: "虛擬鏡頭被占用",
                 detail: "虛擬鏡頭正被另一個瞬間移動引擎使用（例如終端機版還開著）。關掉它後按「\(Labels.restart)」")
        case "vcam_failed":
            if phase == .running {
                // 執行到一半才失敗（例如虛擬鏡頭子程序意外結束）：多半是別的程式搶走了虛擬鏡頭；引擎的原文只進記錄。
                NSLog("engine vcam_failed (running): %@", msg)
                fail(short: "虛擬鏡頭意外結束",
                     detail: "可能有另一個程式搶走了虛擬鏡頭。關掉它後按「\(Labels.restart)」")
            } else {
                fail(short: "虛擬鏡頭啟動失敗",
                     detail: "OBS Virtual Camera 開不起來：按「\(Labels.restart)」再試一次")
            }
        case "internal":
            NSLog("engine internal error: %@", msg)  // 引擎隨後會自己結束，engineExited 顯示通用的「意外停止」；細節在 engine.log
        case "no_frames":
            noFrames = true
            refresh()
        case "no_bg":
            needBg = true
            refresh()
        case "bg_save_failed":
            countdown = nil  // 倒數已結束；不清掉的話狀態會卡在「倒數 1」、重拍背景永遠停用
            bgHint = "背景沒存成功：確認磁碟空間後再按「\(Labels.rebg)」"
            refresh()
        case "preview_failed":
            NSLog("engine preview_failed: %@", msg)   // 引擎緊接著送 preview on=false；需求變成「不要」再「要」才會重試
            previewFailed = true
        case "bad_command":
            NSLog("engine bad_command: %@", msg)  // 外殼自己送錯指令，只留記錄，不打擾使用者
        default:
            NSLog("engine error %@: %@", code, msg)
        }
    }

    // MARK: 動作

    /// toggle／rebg 只在執行中送；fx／preview 這類設定在啟動中也要送（引擎會先排在 stdin，ready 後套用），
    /// 否則啟動中改的設定只寫進 UserDefaults，引擎卻沿用啟動參數。
    private func send(_ cmd: String, allowStarting: Bool = false) {
        guard phase == .running || (allowStarting && phase.kind == .starting) else { return }
        engine?.send(cmd)
    }

    func toggleVanish() { send("toggle") }

    @objc private func startStopAction() {
        switch phase {
        case .standby, .error: requestStart(userInitiated: true)
        case .starting, .running: beginStopping(restart: false)
        case .stopping, .quitting: break
        }
    }
    @objc private func toggleAction() { toggleVanish() }
    @objc private func rebgAction() {
        guard phase == .running else { return }
        bgHint = nil
        send("rebg")
        refresh()
    }

    @objc private func pickCamera(_ sender: NSMenuItem) {
        let name = sender.representedObject as? String
        let chosen = (name?.isEmpty ?? true) ? nil : name
        // 引擎已經沒了（.error，例如 no_camera）：選鏡頭就是要用它再試，即使選的跟目前設定相同（自動）也要重啟。
        guard phase == .error || chosen != Settings.cameraName else { return }
        Settings.cameraName = chosen
        switch phase {
        case .starting, .running: beginStopping(restart: true)
        case .error: requestStart(userInitiated: true)
        default: break  // 已在停止中（含 restart 意圖）時，新的鏡頭設定會在下一次啟動讀到
        }
    }

    @objc private func pickFx(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Settings.fx = id
        send("fx \(id)", allowStarting: true)
        refresh()
    }

    /// 勾選／取消「顯示預覽」：需求與視窗都由 refresh 裡的 reconcilePreview／applyPreviewWindow 對齊。
    @objc private func togglePreview() {
        Settings.preview.toggle()
        refresh()
    }

    /// 把引擎的預覽開關對齊需求（desiredPreview，扣掉失敗閂鎖）：與 engPreviewOn 不同才送指令（啟動中也送，引擎會排在 stdin）；
    /// 引擎不在（待命、錯誤）時什麼都不送，之後啟動參數或 ready 後的 refresh 會對齊。
    /// 需求變成「不要」時順便清掉失敗閂鎖，下一次「要」才會重試。
    private func reconcilePreview() {
        if !desiredPreview { previewFailed = false }
        let want = desiredPreview && !previewFailed
        guard want != engPreviewOn, phase == .running || phase.kind == .starting, let e = engine else { return }
        engPreviewOn = want
        e.send(want ? "preview on" : "preview off")
    }

    /// 預覽視窗開著 ⇔ 勾了「顯示預覽」而且共享檔已連上（show／hide 自己是冪等的）。
    private func applyPreviewWindow() {
        if Settings.preview && previewFeed.isAttached { previewWindow.show() } else { previewWindow.hide() }
    }

    /// 使用者按了預覽視窗的關閉鈕：取消勾選；引擎端是否關掉由 reconcilePreview 依需求決定（引導用著就不關）。
    private func previewWindowClosedByUser() {
        Settings.preview = false
        refresh()
    }

    /// 引擎的 `preview` 事件：on=true（含 path）→ 重新開檔＋mmap；on=false → 放掉映射、收視窗。
    /// 視窗與後續的開關都從需求對齊（這個事件沒有 refresh，所以自己呼叫）。
    private func handlePreviewEvent(_ ev: [String: Any]) {
        if (ev["on"] as? Bool) == true, let path = ev["path"] as? String {
            engPreviewOn = true
            previewFeed.attach(path: path)
        } else {
            teardownPreview()
        }
        reconcilePreview()
        applyPreviewWindow()
    }

    @objc private func toggleLogin() {
        let fm = FileManager.default
        if fm.fileExists(atPath: loginAgentURL.path) {
            try? fm.removeItem(at: loginAgentURL)
        } else if let exe = Bundle.main.executablePath {
            let plist: [String: Any] = [
                "Label": loginAgentLabel,
                "ProgramArguments": [exe, "--login"],
                "RunAtLoad": true,
            ]
            try? fm.createDirectory(at: loginAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: loginAgentURL)
            }
        }
        refresh()
    }

    // MARK: 測試控制通道（只有 IT_TEST_CONTROL 有設時才啟用，見 TestHooks.swift）

    private func installTestControl() {
        TestHooks.startControlReader { [weak self] line in self?.runTestCommand(line) }
    }

    /// 與選單項目呼叫同一批動作方法；只有 start／stop 多一層階段判斷（因為選單的「開始／停止」是同一顆按鈕）。
    private func runTestCommand(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts.first {
        case "start": requestStart(userInitiated: true)
        case "stop": if phase.kind == .starting || phase == .running { startStopAction() }
        case "toggle": toggleAction()
        case "camera":
            let item = NSMenuItem()
            item.representedObject = arg == "auto" ? "" : arg
            pickCamera(item)
        case "onboarding":
            switch arg {
            case "": onboardingAction()
            case "next": onboarding?.primaryAction()
            case "keep": onboarding?.secondaryAction()
            case "close": onboarding?.performUserClose()
            default: NSLog("test: 不認得的 onboarding 指令 %@", arg)
            }
        case "preview":
            if arg == "close" { previewWindow.performUserClose() } else { togglePreview() }
        case "popup": popUpMenuAtCursor()
        case "cancelmenu": menu.cancelTracking()
        case "quit": quitAction()
        case "reopen": _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)   // 模擬雙擊／Spotlight 再開一次
        default: NSLog("test: 不認得的控制指令 %@", line)
        }
    }

    /// 「使用教學…」：開第一次使用引導（已經開著就移到最前面）。
    @objc private func onboardingAction() {
        TestHooks.log("EVENT onboarding_requested")
        showOnboarding()
    }

    @objc private func quitAction() { NSApp.terminate(nil) }

    // MARK: 選單

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.delegate = self
        cameraMenu.delegate = self
        cameraMenu.autoenablesItems = false
        fxMenu.autoenablesItems = false

        statusLine.view = statusView
        hintLine.isHidden = true
        hintLine.target = self

        startStopItem.target = self; startStopItem.action = #selector(startStopAction)
        toggleItem.target = self; toggleItem.action = #selector(toggleAction)
        toggleItem.keyEquivalent = "t"
        toggleItem.keyEquivalentModifierMask = [.control, .option, .command]
        rebgItem.title = "\(Labels.rebg)…"
        rebgItem.target = self; rebgItem.action = #selector(rebgAction)

        cameraItem.submenu = cameraMenu
        fxItem.submenu = fxMenu
        for c in effectChoices {
            let it = NSMenuItem(title: c.title, action: #selector(pickFx(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = c.id
            fxMenu.addItem(it)
        }

        previewItem.title = "顯示預覽"
        previewItem.target = self; previewItem.action = #selector(togglePreview)
        loginItem.title = "登入時啟動"
        loginItem.target = self; loginItem.action = #selector(toggleLogin)
        onboardingItem.title = Labels.onboarding
        onboardingItem.target = self; onboardingItem.action = #selector(onboardingAction)
        quitItem.title = "結束"
        quitItem.keyEquivalent = "q"
        quitItem.target = self; quitItem.action = #selector(quitAction)
        popupHintLine.isEnabled = false
        setNote(popupHintLine, popupHintView, Labels.popupHint)
        popupHintLine.view = popupHintView

        for it in [statusLine, hintLine, .separator(), startStopItem, toggleItem, rebgItem, .separator(),
                   cameraItem, fxItem, previewItem, .separator(), loginItem, onboardingItem, .separator(), quitItem,
                   .separator(), popupHintLine] {
            menu.addItem(it)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageLeading
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu { menuOpen = true; refresh() }  // 鏡頭子選單由 menuNeedsUpdate 在打開時重建
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === self.menu {
            menuOpen = false
            TestHooks.log("EVENT menu_closed")   // 測試用：確認選單真的收起來了（沒設 IT_TEST_STATUS 時不做事）
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === cameraMenu { rebuildCameraMenu() }
    }

    private lazy var cameraSession = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
        mediaType: .video, position: .unspecified)

    private func discoverCameras() -> [String] {
        var names: [String] = []
        for d in cameraSession.devices {
            let n = d.localizedName
            let low = n.lowercased()
            // 與引擎的 _is_input_candidate 一致：桌上視角引擎不收，列出來選了只會 no_camera
            if low.contains("obs") || low.contains("virtual") || low.contains("desk view") || n.contains("桌上") { continue }
            if !names.contains(n) { names.append(n) }
        }
        return names
    }

    private func rebuildCameraMenu() {
        cameraMenu.removeAllItems()
        let auto = NSMenuItem(title: "自動（MacBook → iPhone）", action: #selector(pickCamera(_:)), keyEquivalent: "")
        auto.target = self
        auto.representedObject = ""
        auto.state = Settings.cameraName == nil ? .on : .off
        cameraMenu.addItem(auto)
        cameraMenu.addItem(.separator())
        var names = discoverCameras()
        var missing: String?
        if let saved = Settings.cameraName, !names.contains(saved) { missing = saved; names.append(saved) }
        for n in names {
            let it = NSMenuItem(title: n == missing ? "\(n)（未連線）" : n,
                                action: #selector(pickCamera(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = n
            it.state = Settings.cameraName == n ? .on : .off
            cameraMenu.addItem(it)
        }
    }

    // MARK: 畫面更新

    /// 狀態點圖示：每種顏色只畫一次（refresh 很頻繁，顏色只有幾種）。
    private static var dotCache: [NSColor: NSImage] = [:]
    private static func dot(_ color: NSColor) -> NSImage? {
        if let cached = dotCache[color] { return cached }
        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let img = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return nil }
        img.isTemplate = false
        dotCache[color] = img
        return img
    }

    private static let warningIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)
        img?.isTemplate = true   // 跟著選單文字色走，不另外上色
        return img
    }()
    /// 可點的提示行（尚未拍背景）：維持一般選單項目，只用粗體區分，**不指定文字顏色**：
    /// 讓 AppKit 用選單原生的文字色（淺色幾乎黑、深色幾乎白，滑過去反白也正確）。以前用 systemOrange，淺色底只有約 2:1。
    private static func warningTitle(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        ])
    }

    /// 說明行：title 給輔助使用（AX）讀，畫面由 view 負責；兩邊一起設才不會不同步。
    private func setNote(_ item: NSMenuItem, _ view: NoteLineView, _ text: String) {
        item.title = text
        view.set(text: text)
    }

    /// 鏡頭名稱太長會把選單撐寬：超過 limit 個字就中間截斷成「前…後」（和 HUD 的 .byTruncatingMiddle 同一個意思）。
    static func middleTruncated(_ s: String, limit: Int = 40) -> String {
        guard s.count > limit else { return s }
        let head = limit / 2, tail = limit - 1 - head   // 前 head 個字 + 「…」+ 後 tail 個字，合計 limit
        return String(s.prefix(head)) + "…" + String(s.suffix(tail))
    }

    private func statusDescription() -> (text: String, color: NSColor) {
        switch phase {
        case .standby: return ("待命中", .systemGray)
        case .starting: return ("啟動中…", .systemYellow)
        case .stopping: return ("停止中…", .systemYellow)
        case .quitting: return ("結束中…", .systemYellow)
        case .error: return ("錯誤：\(errorShort ?? "未知")", .systemRed)
        case .running:
            if let n = countdown { return ("倒數 \(n)…（請離開畫面）", .systemOrange) }
            if noFrames { return ("鏡頭沒有畫面，等待恢復…", .systemYellow) }
            switch engState {
            case .gone: return ("已消失（Meet 只看得到背景）", .systemOrange)
            case .vanishing: return ("消失中…", .systemOrange)
            case .returning: return ("出現中…", .systemGreen)
            default: return ("輸出中：\(Self.middleTruncated(cameraName ?? "鏡頭"))", .systemGreen)
            }
        }
    }

    /// 提示行內容；action 為 true 表示點它等於「重拍背景」。
    private func hintText() -> (text: String, action: Bool)? {
        if phase == .error, let d = errorDetail { return (d, false) }
        if phase == .running, let h = bgHint { return (h, true) }
        if phase == .running, needBg { return ("尚未拍背景：點「\(Labels.rebg)」，倒數時離開畫面", true) }
        return nil
    }

    private func refresh() {
        // 第一行狀態
        let (text, color) = statusDescription()
        statusLine.title = text  // 給輔助使用（AX）讀；畫面由 statusView 負責
        if text != lastRow1 {
            lastRow1 = text
            TestHooks.log("EVENT row1 \(text)")  // 測試用：等第一行文字變化不必輪詢 AX
        }
        statusView.set(text: text, dotImage: Self.dot(color))

        // 提示行：需要拍背景、背景沒存成功、或錯誤的下一步
        if let (hint, hintAction) = hintText() {
            // hintAction：可點的橘色警告行（一般選單項目）；否則是錯誤的下一步：不能點。
            // 停用的項目會被畫成灰字（對比太低），改用自訂 view 才能用主要文字色
            hintLine.isHidden = false
            hintLine.isEnabled = hintAction
            hintLine.action = hintAction ? #selector(rebgAction) : nil
            if hintAction {
                hintLine.title = hint
                hintLine.attributedTitle = Self.warningTitle(hint)
                hintLine.view = nil
                hintLine.image = Self.warningIcon
            } else {
                // view 模式先清掉舊的橘色字串、再設 title：清 attributedTitle 不能排在 title 之後，免得把輔助使用要讀的 title 一起清掉
                hintLine.attributedTitle = nil
                setNote(hintLine, detailView, hint)
                hintLine.view = detailView
                hintLine.image = nil
            }
        } else {
            hintLine.isHidden = true
        }

        // 開始／停止
        switch phase {
        case .standby: startStopItem.title = "開始"; startStopItem.isEnabled = true
        case .starting, .running: startStopItem.title = "停止"; startStopItem.isEnabled = true
        case .stopping, .quitting: startStopItem.title = "停止"; startStopItem.isEnabled = false
        case .error: startStopItem.title = Labels.restart; startStopItem.isEnabled = true
        }
        // 消失／出現
        toggleItem.title = isGone ? "出現" : "消失"
        toggleItem.isEnabled = phase == .running
        rebgItem.isEnabled = phase == .running && countdown == nil

        for it in fxMenu.items { it.state = (it.representedObject as? String) == Settings.fx ? .on : .off }
        previewItem.state = Settings.preview ? .on : .off
        loginItem.state = FileManager.default.fileExists(atPath: loginAgentURL.path) ? .on : .off

        updateStatusIcon()
        reconcilePreview()
        applyPreviewWindow()
        onboarding?.hostChanged()
    }

    /// 選單列圖示：4 個 template 字形（assets/logo/menubar/*.pdf，建置時複製進 Resources），形狀區分狀態、不靠顏色。
    /// 待命／啟動中／停止中／結束中＝standby；輸出中＝live；消失中／已消失＝gone；錯誤＝error。倒數的數字接在圖示右邊。
    private func updateStatusIcon() {
        // statusItem 在 buildMenu 之前是 nil：第二個實例在 applicationDidFinishLaunching 一開頭就 terminate，
        // 會經 applicationShouldTerminate → transition → refresh 走到這裡，不能強制解包。
        guard let button = statusItem?.button else { return }
        let glyph: MenubarGlyph
        var title = ""
        switch phase {
        case .standby, .starting, .stopping, .quitting: glyph = .standby
        case .error: glyph = .error
        case .running:
            glyph = engState.glyph
            if let n = countdown { title = " \(n)" }
        }
        let image = glyph.imageOrFallback
        image?.accessibilityDescription = "瞬間移動"
        button.image = image
        button.title = title
        button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        button.toolTip = statusDescription().text
    }
}

// MARK: - 第一次使用引導需要的外殼狀態與動作

extension AppDelegate: OnboardingHost {
    var obRunning: Bool { phase == .running }
    var obCountdown: Int? { countdown }
    var obEngineState: EngineState { engState }
    /// 引擎說有背景（ready 的 has_bg、或這次拍好了）；引擎還沒 ready 時不算。
    var obHasBackground: Bool { phase == .running && !needBg }
    /// 背景沒存成功的提示還在（下一次倒數開始或拍成功就清掉）。
    var obBgSaveFailed: Bool { phase == .running && bgHint != nil }
    var obProblem: String? {
        switch phase {
        case .error: return "遇到問題：\(errorShort ?? "發生錯誤")。到選單按「\(Labels.restart)」再試一次。"
        case .standby: return "瞬間移動已停止。到選單按「開始」，再回到這裡。"
        default: return nil
        }
    }
    func obEnsureEngine() { requestStart() }
    func obRequestRebg() { rebgAction() }
    func obToggleVanish() { toggleVanish() }
    /// 引導的預覽需求可能變了（換步驟、關閉）：對齊引擎與視窗。
    func obDemandChanged() {
        reconcilePreview()
        applyPreviewWindow()
    }
    /// 引導關掉（完成、跳過、按關閉鈕）：被擋住的自動啟動在這裡補（手動打開 App＝開始輸出）。
    /// 從選單打開的引導不會留下 autoStartPending，所以使用者自己停止的待命不會被它重新啟動。
    func obDidClose() {
        if autoStartPending { requestStart() }
    }
}
