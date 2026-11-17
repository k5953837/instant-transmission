import AppKit

/// 測試專用的外掛點。控制通道等主要功能只有 `IT_TEST_CONTROL=<fifo 路徑>` 有設時才啟用；
/// 下面列的其他 IT_* 環境變數各自生效。全部都沒設時整個檔案不影響外殼行為。
///
/// - 控制通道：外殼從 FIFO 讀一行一個指令（`start`／`stop`／`toggle`／`camera <名稱|auto>`／`popup`／`cancelmenu`／`reopen`／`preview`／`onboarding`／`quit`，後面兩組見下），
///   由 AppDelegate 轉成與選單項目相同的動作方法，這裡只負責讀行、排到主執行緒。
/// - 狀態檔：`IT_TEST_STATUS=<檔案>` 有設時，每次階段轉換與關鍵事件都附加寫一行（最後一行 PHASE 就是現況）。
/// - 啟用時外殼不會去結束真正的 OBS、設定改存獨立的 UserDefaults 網域、也略過「已有另一個實例」檢查。
///
/// 其他測試專用環境變數（各自獨立，不需要 IT_TEST_CONTROL）：
/// - `IT_DATA_DIR=<資料夾>`：取代 `~/Library/Application Support/瞬間移動`（背景圖與 --data-dir 都用它），
///   測試才不會碰到使用者真的背景；設了它設定也改存獨立的 UserDefaults 網域。
/// - `IT_ENGINE=<執行檔>`：用別的執行檔當引擎（例如 mock 的直譯器）；此時 `IT_ENGINE_ARGS`（以空白分隔）
///   放在標準引擎參數**前面**（直譯器參數，如 `-u mock.py`）。
/// - `IT_ENGINE_ARGS`（沒設 IT_ENGINE）：附加在內建引擎的標準參數**後面**（例如 `--video-file X --crop … --hold 0.4`）。
/// - `IT_TEST_STATUS=<檔案>`：沒設 IT_TEST_CONTROL 也會寫狀態檔（只觀察、不改變外殼行為）。
///   啟動提示（HUD）顯示時寫 `EVENT hud <一行文字>`，⌃⌥⌘M／`popup` 叫出選單時寫 `EVENT popup`，主選單關閉時寫 `EVENT menu_closed`。
/// - `IT_TEST_HUD_HOLD=<秒>`：覆蓋 HUD 的停留秒數（截圖用，免得 2.2 秒內來不及抓）。
/// - `IT_TEST_APPEARANCE=dark|light`：只把這個 App 自己的視窗（選單、HUD、預覽、引導）改成深色／淺色，不動系統外觀。
/// - `IT_TEST_ONBOARDING=force|skip|unset`：force＝啟動時一定顯示第一次使用引導；skip＝一定不顯示（`--login` 啟動兩者都不顯示）；
///   unset＝走真正的「第一次啟動」判斷（沒有 `--login`、`onboardingDone` 沒記過才顯示；測試用的設定存在獨立網域，乾淨網域就是「第一次」）。
///   **測試模式（有 IT_TEST_CONTROL 或 IT_TEST_STATUS）沒設時預設 skip**；測試的啟動輔助函式仍明確傳值（lifecycle_test、e2e_app、e2e_menu、shots_ui）。
///   正常使用（沒有測試環境變數）沒設就是 unset 的行為。
/// - `IT_TEST_CAMERA_AUTH=authorized|denied|notDetermined`：**只有 IT_TEST_CONTROL 啟用時**才生效；引導第 1 步的相機權限
///   改用這個值，「允許相機」「打開系統設定」只寫 EVENT、不會真的跳系統視窗（notDetermined 按下去視為授權）。
///
/// 預覽與引導寫進狀態檔的事件：`EVENT preview_window open|close`、`EVENT preview_frame <seq>`（每 15 幀一次，含第一幀）、
/// `EVENT onboarding step <n>`／`success`（第 3 步偵測到 gone）／`done`（按「完成」）／`close`（視窗關閉，含中途關）／
/// `request_camera`／`open_settings`（相機權限動作被模擬時）／`bg_save_failed`（第 2 步顯示「背景沒存成功」提示的那一刻）。
/// 控制通道另有：`preview`（等於選單「顯示預覽」）、`preview close`（等於使用者按預覽視窗的關閉鈕）、
/// `onboarding`（等於選單「使用教學…」）、`onboarding next`（目前這步的主要按鈕）、`onboarding keep`（第 2 步「沿用現有背景」）、
/// `onboarding close`（使用者按關閉鈕）。
enum TestHooks {
    private static let env = ProcessInfo.processInfo.environment
    /// 環境變數有設且非空才算數。
    private static func envPath(_ key: String) -> String? {
        guard let p = env[key], !p.isEmpty else { return nil }
        return p
    }
    static let controlPath = envPath("IT_TEST_CONTROL")
    static var enabled: Bool { controlPath != nil }
    static let defaultsSuite = "local.instant-transmission.test"

    static let dataDirOverride = envPath("IT_DATA_DIR")
    static let hudHoldOverride: TimeInterval? = envPath("IT_TEST_HUD_HOLD").flatMap { TimeInterval($0) }
    static let appearanceOverride: NSAppearance? = {
        switch envPath("IT_TEST_APPEARANCE") {
        case "dark": return NSAppearance(named: .darkAqua)
        case "light": return NSAppearance(named: .aqua)
        default: return nil
        }
    }()
    /// `force`／`skip`／nil（見上面的說明）。測試模式（`logging`）下沒設就是 skip，新的測試輔助函式忘了傳也不會被引導視窗干擾；
    /// 要走真正的「第一次啟動」判斷請明確傳 `unset`。
    static let onboardingMode: String? = {
        switch envPath("IT_TEST_ONBOARDING") {
        case "unset": return nil
        case let mode?: return mode
        case nil: return logging ? "skip" : nil
        }
    }()
    static let cameraAuthOverride: String? = enabled ? envPath("IT_TEST_CAMERA_AUTH") : nil
    static let engineOverride = envPath("IT_ENGINE")
    static let engineArgs: [String] = (envPath("IT_ENGINE_ARGS") ?? "").split(separator: " ").map(String.init)
    /// 設定要不要存到獨立的 UserDefaults 網域（不碰使用者真的設定）。
    static var isolated: Bool { enabled || dataDirOverride != nil }

    private static let statusPath = envPath("IT_TEST_STATUS")
    /// 測試鉤子或狀態檔有啟用（有人在看記錄；沒啟用時 `log` 什麼都不做）。
    static var logging: Bool { enabled || statusPath != nil }
    private static let statusQueue = DispatchQueue(label: "it.test.status")

    /// 附加一行到狀態檔（多執行緒安全）。沒啟用測試模式也沒設 IT_TEST_STATUS 時什麼都不做，`line` 也不會被組出來（autoclosure）。
    static func log(_ message: @autoclosure () -> String) {
        guard logging else { return }
        let line = message().replacingOccurrences(of: "\n", with: " ")   // 狀態檔一行一筆：文案裡的換行（例如記錄檔路徑獨立一行）轉成空白
        NSLog("test: %@", line)
        guard let path = statusPath else { return }
        statusQueue.sync {
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil)
            }
            guard let h = FileHandle(forWritingAtPath: path) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data((line + "\n").utf8))
        }
    }

    /// 開 FIFO（O_RDWR：不會因為沒有寫入端而卡住，也不會在寫入端關閉時讀到 EOF）並在背景執行緒逐行讀。
    /// 每行用 `performOnMainRunLoop` 排到主執行緒，不走 main queue：`quit` 會呼叫 NSApp.terminate（原因見該函式）。
    static func startControlReader(_ handler: @escaping (String) -> Void) {
        guard let path = controlPath else { return }
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { NSLog("test: 無法開啟控制 FIFO %@", path); return }
        let thread = Thread {
            var lines = LineBuffer()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { return }
                for raw in lines.append(Data(chunk[0..<n])) {
                    guard let line = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespaces),
                          !line.isEmpty else { continue }
                    performOnMainRunLoop { handler(line) }
                }
            }
        }
        thread.name = "it.test.control"
        thread.start()
    }
}
