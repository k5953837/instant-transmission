import AppKit
import AVFoundation
import Carbon

// MARK: - 設定（UserDefaults）

enum Settings {
    private static let d = UserDefaults.standard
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

enum Phase { case standby, starting, running, stopping, error }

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
    private var phase: Phase = .standby
    private var engine: Engine?
    private var startToken = 0
    /// App 正在結束：之後不得再啟動引擎（例如換鏡頭時 stopEngine 的 then 還沒跑完）。
    private var terminating = false
    private var cameraName: String?
    private var engState = "live"
    private var countdown: Int?
    private var needBg = false
    private var noFrames = false
    private var errorShort: String?
    private var errorDetail: String?
    private var lastErrorMsg: String?
    private var hotKeyRef: EventHotKeyRef?
    private var signalSources: [DispatchSourceSignal] = []

    // MARK: 啟動

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 已有另一個實例在跑就退出，避免兩個引擎搶虛擬鏡頭。
        let mine = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != mine }
        if !others.isEmpty { NSApp.terminate(nil); return }

        buildMenu()
        installHotKey()
        installSignalHandlers()
        installDebugPopup()
        refresh()

        let standby = CommandLine.arguments.dropFirst().contains("--login")
        if !standby { startEngine() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if phase == .standby { startEngine() }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminating = true
        startToken += 1
        guard let e = engine, !e.hasExited else { return .terminateNow }
        phase = .stopping
        refresh()
        DispatchQueue.global().async {
            e.terminateBlocking()
            DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
            // 保險：reply 若沒讓程式結束（例如卡在別的 modal 流程），引擎已收掉，直接離開。
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { exit(0) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let e = engine, !e.hasExited { e.terminateBlocking() }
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

    private func engineExecutable() -> (URL, [String]) {
        let env = ProcessInfo.processInfo.environment
        if let path = env["IT_ENGINE"], !path.isEmpty {
            let extra = (env["IT_ENGINE_ARGS"] ?? "").split(separator: " ").map(String.init)
            return (URL(fileURLWithPath: path), extra)
        }
        let url = (Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")).appendingPathComponent("engine/engine")
        return (url, [])
    }

    private func startEngine() {
        guard !terminating, phase == .standby || phase == .error else { return }
        if let old = engine {
            if !old.hasExited {
                // 送出致命錯誤（vcam_failed 等）的引擎可能還在收尾、還握著鏡頭：先收乾淨再開新的，
                // 否則 engine 被換掉後舊的就沒人管（結束 App 時也不會被收掉）。
                stopEngine { self.startEngine() }
                return
            }
            // 已結束但結束回呼還在路上：先脫鉤，遲到的 onExit 才不會把這次啟動打成錯誤、擋掉 launchEngine。
            engine = nil
        }
        phase = .starting
        resetRunState()
        startToken += 1
        let token = startToken
        refresh()
        DispatchQueue.global().async {
            Self.quitOBSIfRunning()
            DispatchQueue.main.async {
                guard self.startToken == token, self.phase == .starting else { return }
                self.launchEngine()
            }
        }
    }

    /// OBS 開著會佔住虛擬鏡頭，先請它結束（最多等 3 秒）。
    private static func quitOBSIfRunning() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio")
        guard !apps.isEmpty else { return }
        apps.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, apps.contains(where: { !$0.isTerminated }) { usleep(100_000) }
    }

    private func launchEngine() {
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
        e.onEvent = { [weak self, weak e] ev in
            guard let self = self, let e = e, self.engine === e else { return }
            self.handle(event: ev)
        }
        e.onExit = { [weak self, weak e] status in
            guard let self = self, let e = e, self.engine === e, !e.intentionalStop else { return }
            self.engineDied(status: status)
        }
        do {
            try e.start(executable: exe, arguments: args, stderrLog: log)
            engine = e
        } catch {
            fail(short: "無法啟動引擎", detail: error.localizedDescription)
        }
    }

    /// 使用者停止／切換設定重啟時用。`then` 在引擎收乾淨之後於主執行緒執行。
    private func stopEngine(then: (() -> Void)? = nil) {
        startToken += 1
        guard let e = engine else {
            phase = .standby
            resetRunState()
            refresh()
            then?()
            return
        }
        e.intentionalStop = true
        phase = .stopping
        refresh()
        DispatchQueue.global().async {
            e.terminateBlocking()
            DispatchQueue.main.async {
                if self.engine === e { self.engine = nil }
                self.phase = .standby
                self.resetRunState()
                self.refresh()
                then?()
            }
        }
    }

    private func engineDied(status: Int32) {
        engine = nil
        if phase != .error {
            if let msg = lastErrorMsg {
                errorShort = msg
                errorDetail = "完整記錄：~/Library/Logs/瞬間移動/engine.log"
            } else {
                errorShort = "引擎已結束（代碼 \(status)）"
                errorDetail = "完整記錄：~/Library/Logs/瞬間移動/engine.log"
            }
            phase = .error
        }
        countdown = nil
        refresh()
    }

    private func fail(short: String, detail: String?) {
        engine = nil
        errorShort = short
        errorDetail = detail
        phase = .error
        refresh()
    }

    private func resetRunState() {
        cameraName = nil
        engState = "live"
        countdown = nil
        needBg = false
        noFrames = false
        errorShort = nil
        errorDetail = nil
        lastErrorMsg = nil
    }

    // MARK: 事件

    private func handle(event ev: [String: Any]) {
        guard let name = ev["event"] as? String else { return }
        switch name {
        case "ready":
            guard phase == .starting else { break }  // 停止中收到遲來的 ready 不要把狀態拉回執行中
            phase = .running
            cameraName = ev["camera"] as? String
            needBg = !((ev["has_bg"] as? Bool) ?? true)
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
            fatal(code, short: "找不到有畫面的鏡頭",
                  detail: "確認 iPhone 在旁邊，或到 系統設定 → 隱私權 → 相機 允許 瞬間移動")
        case "vcam_busy":
            fatal(code, short: "虛擬鏡頭被占用",
                  detail: "虛擬鏡頭正被另一個程式使用（例如終端機的 ./run.sh），先關掉它")
        case "vcam_failed":
            fatal(code, short: "虛擬鏡頭啟動失敗",
                  detail: "OBS Virtual Camera 開不起來：按「重新開始」再試一次")
        case "no_frames":
            noFrames = true
        case "no_bg":
            needBg = true
        case "bad_command":
            NSLog("engine bad_command: %@", msg)  // 外殼自己送錯指令，只留記錄，不打擾使用者（也不當成之後結束的原因）
        case "bg_save_failed":
            countdown = nil  // 倒數已結束；不清掉的話狀態會卡在「倒數 1」、重拍背景永遠停用
            lastErrorMsg = msg
        default:
            lastErrorMsg = msg
        }
    }

    private func fatal(_ code: String, short: String, detail: String) {
        // 停止中（使用者按停止／換鏡頭重啟／結束 App）收到的致命錯誤不要把狀態翻成錯誤：
        // 否則停止還沒完成就出現可按的「重新開始」，stopEngine 收尾時又被蓋回待命。
        guard phase == .starting || phase == .running else { return }
        errorShort = short
        errorDetail = detail
        phase = .error
        countdown = nil
    }

    // MARK: 動作

    /// toggle／rebg 只在執行中送；fx／preview 這類設定在啟動中也要送（引擎會先排在 stdin，ready 後套用），
    /// 否則啟動中改的設定只寫進 UserDefaults，引擎卻沿用啟動參數。
    private func send(_ cmd: String, allowStarting: Bool = false) {
        guard phase == .running || (allowStarting && phase == .starting) else { return }
        engine?.send(cmd)
    }

    func toggleVanish() { send("toggle") }

    @objc private func startStopAction() {
        switch phase {
        case .standby, .error: startEngine()
        case .starting, .running: stopEngine()
        case .stopping: break
        }
    }
    @objc private func toggleAction() { toggleVanish() }
    @objc private func rebgAction() { send("rebg") }

    @objc private func pickCamera(_ sender: NSMenuItem) {
        let name = sender.representedObject as? String
        let chosen = (name?.isEmpty ?? true) ? nil : name
        guard chosen != Settings.cameraName else { return }
        Settings.cameraName = chosen
        if phase == .starting || phase == .running {
            stopEngine { self.startEngine() }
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

    private func refresh() {
        // 第一行狀態
        let (text, color) = statusDescription()
        statusLine.title = text  // 給輔助使用（AX）讀；畫面由 statusView 負責
        statusView.set(text: text, dotImage: Self.dot(color))

        // 提示行：需要拍背景、或錯誤的下一步
        var hint: String?
        var hintAction = false
        if phase == .error, let d = errorDetail {
            hint = d
        } else if phase == .running, needBg {
            hint = "尚未拍背景：點「重拍背景」，倒數時離開畫面"
            hintAction = true
        }
        if let hint = hint {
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
        case .stopping: startStopItem.title = "停止"; startStopItem.isEnabled = false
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
        guard let button = statusItem.button else { return }
        let symbol: String
        var title = ""
        switch phase {
        case .standby, .starting, .stopping:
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
