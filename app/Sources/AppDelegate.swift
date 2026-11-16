import AppKit
import AVFoundation
import Carbon

// MARK: - 設定（UserDefaults）

enum Settings {
    private static let d = TestHooks.enabled ? UserDefaults(suiteName: TestHooks.defaultsSuite)! : UserDefaults.standard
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
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/瞬間移動")
}
var engineLogURL: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/瞬間移動/engine.log")
}

// MARK: - 第一行狀態（自訂 view：停用的選單項目會被畫成灰字，狀態要一眼看清楚所以不用）

final class StatusLineView: NSView {
    private let dot = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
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
        let labelX: CGFloat = 32
        frame.size = NSSize(width: max(240, labelX + label.frame.width + 18), height: 28)
        dot.frame = NSRect(x: 14, y: (28 - 12) / 2, width: 12, height: 12)
        label.setFrameOrigin(NSPoint(x: labelX, y: (28 - label.frame.height) / 2))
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

/// 熱鍵 ⌃⌥⌘T（Carbon RegisterEventHotKey，不需要輔助使用權限）。
private func hotKeyHandler(_: EventHandlerCallRef?, _: EventRef?, _: UnsafeMutableRawPointer?) -> OSStatus {
    DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.toggleVanish() }
    return noErr
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // 選單與圖示
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let statusLine = NSMenuItem()
    private let statusView = StatusLineView()
    private let hintLine = NSMenuItem()
    private let startStopItem = NSMenuItem()
    private let toggleItem = NSMenuItem()
    private let rebgItem = NSMenuItem()
    private let cameraItem = NSMenuItem(title: "鏡頭", action: nil, keyEquivalent: "")
    private let cameraMenu = NSMenu()
    private let fxItem = NSMenuItem(title: "特效", action: nil, keyEquivalent: "")
    private let fxMenu = NSMenu()
    private let previewItem = NSMenuItem()
    private let loginItem = NSMenuItem()
    private let quitItem = NSMenuItem()

    // 引擎與狀態
    private(set) var phase: Phase = .standby
    /// 不變式：engine != nil 代表它的 onExit 還沒到。只有 engineExited 與啟動失敗的路徑會清掉它，
    /// 所以「舊引擎的結束回呼還在路上」時 engine 仍在，不可能被換成新的。
    private var engine: Engine?
    private var attemptCounter = 0
    private var cameraName: String?
    private var engState = "live"
    private var countdown: Int?
    private var needBg = false
    private var noFrames = false
    private var errorShort: String?
    private var errorDetail: String?
    /// 這一個引擎自己送的致命錯誤訊息（目前只有 internal）；每次啟動重置。bad_command／bg_save_failed 不算。
    private var exitReason: String?
    /// 背景沒存成功的暫時提示；下一次重拍背景、拍成功或重新啟動時清掉。
    private var bgHint: String?
    private var hotKeyRef: EventHotKeyRef?
    private var signalSources: [DispatchSourceSignal] = []

    // MARK: 啟動

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 已有另一個實例在跑就退出，避免兩個引擎搶虛擬鏡頭。
        let mine = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != mine }
        if !others.isEmpty && !TestHooks.enabled { NSApp.terminate(nil); return }

        buildMenu()
        installHotKey()
        installSignalHandlers()
        installDebugPopup()
        installTestControl()
        refresh()

        let standby = CommandLine.arguments.dropFirst().contains("--login")
        if !standby { requestStart() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if phase == .standby { requestStart() }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if phase != .quitting { transition(to: .quitting) }
        TestHooks.log("EVENT quit_begin")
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

    /// SIGTERM／SIGINT → 正常結束流程。
    /// 不能在 DispatchSource 的 main queue 處理器裡直接呼叫 `NSApp.terminate`：applicationShouldTerminate 回
    /// `.terminateLater` 時，terminate: 會在原地跑巢狀 run loop 等 reply；但這個巢狀 loop 是從 main queue 的
    /// 區塊裡跑起來的，main queue 是串列的、正在忙，`DispatchQueue.main.async { reply }` 永遠排不到 → 外殼卡死。
    /// 所以訊號來源放在背景 queue，再用 RunLoop.perform（不屬於 main queue）排到主執行緒呼叫 terminate。
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler {
                RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            src.resume()
            signalSources.append(src)
        }
    }

    /// 測試用：設了 IT_DEBUG_POPUP="x,y"（螢幕座標，左上為原點）時，收到 SIGUSR1 就在該處彈出選單 1.5 秒。
    /// 目的：前景全螢幕 App 會把選單列藏起來，選單列圖示被擺到螢幕外，截圖時用它把選單畫在可見處。
    private func installDebugPopup() {
        guard let spec = ProcessInfo.processInfo.environment["IT_DEBUG_POPUP"] else { return }
        let parts = spec.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2, let screen = NSScreen.main else { return }
        signal(SIGUSR1, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        src.setEventHandler { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.menu.cancelTracking() }
            self.menu.popUp(positioning: nil, at: NSPoint(x: parts[0], y: screen.frame.height - parts[1]), in: nil)
        }
        src.resume()
        signalSources.append(src)
    }

    private func installHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x49545458), id: 1)  // 'ITTX'
        RegisterEventHotKey(UInt32(kVK_ANSI_T), UInt32(controlKey | optionKey | cmdKey), id,
                            GetApplicationEventTarget(), 0, &hotKeyRef)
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
        if new.kind == .standby || new.kind == .starting { resetRunState() }
        apply()
        refresh()
        TestHooks.log("PHASE \(new.label) | \(statusDescription().text) | \(hintText()?.text ?? "")")
        return true
    }

    private func engineExecutable() -> (URL, [String]) {
        let env = ProcessInfo.processInfo.environment
        if let path = env["IT_ENGINE"], !path.isEmpty {
            let extra = (env["IT_ENGINE_ARGS"] ?? "").split(separator: " ").map(String.init)
            return (URL(fileURLWithPath: path), extra)
        }
        let url = (Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")).appendingPathComponent("engine/engine")
        return (url, [])
    }

    /// 「開始」／「重新開始」。在 .error 且舊引擎還沒回報結束時，先收乾淨再開（stopping(restart:)），不會有兩個引擎。
    private func requestStart() {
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
        let (exe, extra) = engineExecutable()
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            fail(short: "找不到引擎", detail: "引擎不在 \(exe.path)\n請重新安裝 瞬間移動")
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
            fail(short: "無法寫入記錄檔", detail: engineLogURL.path)
            return
        }
        _ = try? log.seekToEnd()

        // IT_ENGINE_ARGS 放最前面：測試時它是 `-u script.py` 這類直譯器參數，必須在引擎參數之前。
        var args = extra + ["--control", "--data-dir", appSupportDir.path + "/"]
        if let cam = Settings.cameraName { args += ["--camera-name", cam] }
        args += ["--fx", Settings.fx]
        if Settings.preview { args.append("--preview") }

        let e = Engine()
        e.onEvent = { [weak self] eng, ev in self?.engineEvent(eng, ev) }
        e.onExit = { [weak self] eng, status in self?.engineExited(eng, status: status) }
        do {
            try e.start(executable: exe, arguments: args, stderrLog: log)
        } catch {
            fail(short: "無法啟動引擎", detail: error.localizedDescription)
            return
        }
        engine = e
        exitReason = nil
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
    }

    private func engineExited(_ e: Engine, status: Int32) {
        guard e === engine else {
            NSLog("lifecycle: 丟掉非目前引擎的結束（代碼 %d）", status)
            return
        }
        engine = nil
        switch phase {
        case .starting, .running:
            // 沒有先送致命錯誤就結束：原因只取這個引擎自己的致命錯誤，否則顯示結束代碼。
            transition(to: .error) {
                self.errorShort = self.exitReason ?? "引擎已結束（代碼 \(status)）"
                self.errorDetail = "完整記錄：~/Library/Logs/瞬間移動/engine.log"
                self.countdown = nil
            }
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

    private func fail(short: String, detail: String?) {
        transition(to: .error) {
            self.errorShort = short
            self.errorDetail = detail
            self.countdown = nil
        }
    }

    private func resetRunState() {
        cameraName = nil
        engState = "live"
        countdown = nil
        needBg = false
        noFrames = false
        errorShort = nil
        errorDetail = nil
        exitReason = nil
        bgHint = nil
    }

    // MARK: 事件

    private func handle(event ev: [String: Any]) {
        guard let name = ev["event"] as? String else { return }
        switch name {
        case "ready":
            // 只有啟動中能變執行中；停止中／結束中／錯誤中遲來的 ready 會被轉換表擋掉。
            transition(to: .running) {
                self.cameraName = ev["camera"] as? String
                self.needBg = !((ev["has_bg"] as? Bool) ?? true)
            }
        case "state":
            if let s = ev["state"] as? String { engState = s }
            noFrames = false
        case "need_bg":
            needBg = true
        case "countdown":
            countdown = ev["n"] as? Int
        case "bg_saved":
            countdown = nil
            needBg = false
            bgHint = nil
        case "error":
            handleError(code: ev["code"] as? String ?? "", msg: ev["msg"] as? String ?? "")
        default:
            break  // fx / preview / bye：只是確認，外殼狀態已在送指令時更新
        }
        refresh()
    }

    private func handleError(code: String, msg: String) {
        switch code {
        case "no_camera":
            fatal(short: "找不到有畫面的鏡頭",
                  detail: "確認 iPhone 在旁邊，或到 系統設定 → 隱私權 → 相機 允許 瞬間移動")
        case "vcam_busy":
            fatal(short: "虛擬鏡頭被占用",
                  detail: "虛擬鏡頭正被另一個程式使用（例如終端機的 ./run.sh），先關掉它")
        case "vcam_failed":
            fatal(short: "虛擬鏡頭啟動失敗",
                  detail: "OBS Virtual Camera 開不起來：按「重新開始」再試一次")
        case "internal":
            exitReason = msg  // 引擎隨後會自己結束；結束時當作原因顯示
        case "no_frames":
            noFrames = true
        case "no_bg":
            needBg = true
        case "bg_save_failed":
            countdown = nil  // 倒數已結束；不清掉的話狀態會卡在「倒數 1」、重拍背景永遠停用
            bgHint = "背景沒存成功：確認磁碟空間後再按「重拍背景」"
        case "bad_command":
            NSLog("engine bad_command: %@", msg)  // 外殼自己送錯指令，只留記錄，不打擾使用者
        default:
            NSLog("engine error %@: %@", code, msg)
        }
    }

    /// 致命錯誤：只有啟動中／執行中能轉成錯誤；停止中收到的由轉換表擋掉（不會冒出可按的「重新開始」）。
    private func fatal(short: String, detail: String) {
        transition(to: .error) {
            self.errorShort = short
            self.errorDetail = detail
            self.countdown = nil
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
        case .standby, .error: requestStart()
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
        guard chosen != Settings.cameraName else { return }
        Settings.cameraName = chosen
        switch phase {
        case .starting, .running: beginStopping(restart: true)
        default: break  // 已在停止中（含 restart 意圖）時，新的鏡頭設定會在下一次啟動讀到
        }
    }

    @objc private func pickFx(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        Settings.fx = id
        send("fx \(id)", allowStarting: true)
        refresh()
    }

    @objc private func togglePreview() {
        Settings.preview.toggle()
        send(Settings.preview ? "preview on" : "preview off", allowStarting: true)
        refresh()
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
        case "start": if phase == .standby || phase == .error { startStopAction() }
        case "stop": if phase.kind == .starting || phase == .running { startStopAction() }
        case "toggle": toggleAction()
        case "camera":
            let item = NSMenuItem()
            item.representedObject = arg == "auto" ? "" : arg
            pickCamera(item)
        case "quit": quitAction()
        default: NSLog("test: 不認得的控制指令 %@", line)
        }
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
        rebgItem.title = "重拍背景…"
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
        quitItem.title = "結束"
        quitItem.keyEquivalent = "q"
        quitItem.target = self; quitItem.action = #selector(quitAction)

        for it in [statusLine, hintLine, .separator(), startStopItem, toggleItem, rebgItem, .separator(),
                   cameraItem, fxItem, previewItem, .separator(), loginItem, .separator(), quitItem] {
            menu.addItem(it)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageLeading
        rebuildCameraMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu { refresh() }  // 鏡頭子選單由 menuNeedsUpdate 在打開時重建
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === cameraMenu { rebuildCameraMenu() }
    }

    private func discoverCameras() -> [String] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video, position: .unspecified)
        var names: [String] = []
        for d in session.devices {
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

    private static func dot(_ color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let img = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        img?.isTemplate = false
        return img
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
            case "gone": return ("已消失（Meet 只看得到背景）", .systemOrange)
            case "vanishing": return ("消失中…", .systemOrange)
            case "returning": return ("出現中…", .systemGreen)
            default: return ("輸出中：\(cameraName ?? "鏡頭")", .systemGreen)
            }
        }
    }

    /// 提示行內容；action 為 true 表示點它等於「重拍背景」。
    private func hintText() -> (text: String, action: Bool)? {
        if phase == .error, let d = errorDetail { return (d, false) }
        if phase == .running, let h = bgHint { return (h, true) }
        if phase == .running, needBg { return ("尚未拍背景：點「重拍背景」，倒數時離開畫面", true) }
        return nil
    }

    private func refresh() {
        // 第一行狀態
        let (text, color) = statusDescription()
        statusLine.title = text  // 給輔助使用（AX）讀；畫面由 statusView 負責
        statusView.set(text: text, dotImage: Self.dot(color))

        // 提示行：需要拍背景、背景沒存成功、或錯誤的下一步
        if let (hint, hintAction) = hintText() {
            hintLine.isHidden = false
            hintLine.isEnabled = hintAction
            hintLine.action = hintAction ? #selector(rebgAction) : nil
            hintLine.attributedTitle = NSAttributedString(string: hint, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: hintAction ? .semibold : .regular),
                .foregroundColor: hintAction ? NSColor.systemOrange : NSColor.secondaryLabelColor,
            ])
            let sym = hintAction ? "exclamationmark.circle.fill" : "info.circle"
            hintLine.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
        } else {
            hintLine.isHidden = true
        }

        // 開始／停止
        switch phase {
        case .standby: startStopItem.title = "開始"; startStopItem.isEnabled = true
        case .starting, .running: startStopItem.title = "停止"; startStopItem.isEnabled = true
        case .stopping, .quitting: startStopItem.title = "停止"; startStopItem.isEnabled = false
        case .error: startStopItem.title = "重新開始"; startStopItem.isEnabled = true
        }
        // 消失／出現
        let gone = engState == "gone" || engState == "vanishing"
        toggleItem.title = gone ? "出現" : "消失"
        toggleItem.isEnabled = phase == .running
        rebgItem.isEnabled = phase == .running && countdown == nil

        for it in fxMenu.items { it.state = (it.representedObject as? String) == Settings.fx ? .on : .off }
        previewItem.state = Settings.preview ? .on : .off
        loginItem.state = FileManager.default.fileExists(atPath: loginAgentURL.path) ? .on : .off

        updateStatusIcon()
    }

    private func updateStatusIcon() {
        // statusItem 在 buildMenu 之前是 nil：第二個實例在 applicationDidFinishLaunching 一開頭就 terminate，
        // 會經 applicationShouldTerminate → transition → refresh 走到這裡，不能強制解包。
        guard let button = statusItem?.button else { return }
        let symbol: String
        var title = ""
        switch phase {
        case .standby, .starting, .stopping, .quitting:
            symbol = "hand.point.up.left"
        case .error:
            symbol = "exclamationmark.triangle"
        case .running:
            if engState == "gone" || engState == "vanishing" { symbol = "person.crop.circle.dashed" }
            else { symbol = "hand.point.up.left.fill" }
            if let n = countdown { title = " \(n)" }
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "瞬間移動")
        image?.isTemplate = true
        button.image = image
        button.title = title
        button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        button.toolTip = statusDescription().text
    }
}
