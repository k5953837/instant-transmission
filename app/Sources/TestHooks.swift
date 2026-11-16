import Foundation

/// 測試專用的外掛點。只有環境變數 `IT_TEST_CONTROL=<fifo 路徑>` 有設時才啟用；沒設時整個檔案不影響外殼行為。
///
/// - 控制通道：外殼從 FIFO 讀一行一個指令（`start`／`stop`／`toggle`／`camera <名稱|auto>`／`quit`），
///   由 AppDelegate 轉成與選單項目相同的動作方法，這裡只負責讀行、排到主執行緒。
/// - 狀態檔：`IT_TEST_STATUS=<檔案>` 有設時，每次階段轉換與關鍵事件都附加寫一行（最後一行 PHASE 就是現況）。
/// - 啟用時外殼不會去結束真正的 OBS、設定改存獨立的 UserDefaults 網域、也略過「已有另一個實例」檢查。
enum TestHooks {
    private static let env = ProcessInfo.processInfo.environment
    static let controlPath: String? = {
        guard let p = env["IT_TEST_CONTROL"], !p.isEmpty else { return nil }
        return p
    }()
    static var enabled: Bool { controlPath != nil }
    static let defaultsSuite = "local.instant-transmission.test"

    private static let statusPath: String? = {
        guard let p = env["IT_TEST_STATUS"], !p.isEmpty else { return nil }
        return p
    }()
    private static let statusQueue = DispatchQueue(label: "it.test.status")

    /// 附加一行到狀態檔（多執行緒安全）。沒啟用測試模式時什麼都不做。
    static func log(_ line: String) {
        guard enabled else { return }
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
    /// 每行用 RunLoop.perform 排到主執行緒，不走 main queue：
    /// `quit` 會呼叫 NSApp.terminate，跟訊號處理同樣不能從 main queue 區塊裡呼叫（見 AppDelegate.installSignalHandlers）。
    static func startControlReader(_ handler: @escaping (String) -> Void) {
        guard let path = controlPath else { return }
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { NSLog("test: 無法開啟控制 FIFO %@", path); return }
        let thread = Thread {
            var pending = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { return }
                pending.append(contentsOf: chunk[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    let raw = pending.subdata(in: pending.startIndex..<nl)
                    pending.removeSubrange(pending.startIndex...nl)
                    guard let line = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespaces),
                          !line.isEmpty else { continue }
                    RunLoop.main.perform(inModes: [.common]) { handler(line) }
                    CFRunLoopWakeUp(CFRunLoopGetMain())
                }
            }
        }
        thread.name = "it.test.control"
        thread.start()
    }
}
