import Foundation

/// 把一塊一塊進來的位元組切成以 `\n` 結尾的完整行（不含換行字元）；沒結尾的尾巴留到下一次 `append`。
/// Engine 的 stdout 與 TestHooks 的控制 FIFO 共用。非執行緒安全，呼叫端自己加鎖或只在單一執行緒用。
struct LineBuffer {
    private var pending = Data()

    mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            lines.append(pending.subdata(in: pending.startIndex..<nl))
            pending.removeSubrange(pending.startIndex...nl)
        }
        return lines
    }
}

/// 引擎的畫面狀態（docs/PROTOCOL.md）：`state` 事件的字串與預覽共享檔槽內的狀態碼是同一組（0…4），
/// `countdown` 只存在於預覽槽（碼 5：重拍背景倒數與擷取期間），不會從 `state` 事件來。
/// 各處的**用詞**（選單狀態列、預覽狀態列、引導）各自決定，這裡只放共通的判斷與字形。
enum EngineState: Equatable {
    case live, charging, vanishing, gone, returning, countdown

    /// 預覽槽的狀態碼；不認得的碼回 nil。
    init?(code: UInt32) {
        switch code {
        case 0: self = .live
        case 1: self = .charging
        case 2: self = .vanishing
        case 3: self = .gone
        case 4: self = .returning
        case 5: self = .countdown
        default: return nil
        }
    }

    /// `state` 事件的字串；不認得的字串（以及只在預覽槽才有的 countdown）回 nil。
    init?(event: String) {
        switch event {
        case "live": self = .live
        case "charging": self = .charging
        case "vanishing": self = .vanishing
        case "gone": self = .gone
        case "returning": self = .returning
        default: return nil
        }
    }

    /// 已消失或消失中（選單顯示「出現」、圖示改成虛線人像）。
    var isGone: Bool { self == .gone || self == .vanishing }

    /// 字形沿用選單列的語彙：輸出中（含集氣、出現中）＝live、消失（含消失中）＝gone、倒數／等待＝standby。
    var glyph: MenubarGlyph {
        switch self {
        case .live, .charging, .returning: return .live
        case .vanishing, .gone: return .gone
        case .countdown: return .standby
        }
    }
}

/// 一個引擎子程序。協定見 docs/PROTOCOL.md：stdin 送指令、stdout 收 `@ ` 開頭的 JSON 事件。
/// 事件名稱放在 JSON 的 "event" 欄位（與 tests/protocol_check.py 一致）。
///
/// 生命週期保證：
/// - `onExit` 在 `start` 成功之後**剛好一次**於主執行緒回呼，且一定排在該引擎所有 `onEvent` 之後。
///   條件是「行程已結束」且「stdout 已讀到 EOF」，EOF 遲遲不來（孫程序還握著 pipe）則行程結束後 1 秒強制回報。
/// - `start` 丟錯時不會有任何回呼。
/// - 兩個回呼都帶著 Engine 本身，接收端用它判斷「是不是現在這一個引擎」。
/// - 沒有 DispatchGroup：不會有 enter／leave 不成對的路徑。
final class Engine {
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let lock = NSLock()
    private let timerQueue = DispatchQueue(label: "it.engine.timers")
    private var buffer = LineBuffer()
    private var exitStatus: Int32?   // 行程結束後才有值
    private var eofSeen = false
    private var exitDelivered = false
    private var stopRequested = false

    /// 都在主執行緒呼叫。
    var onEvent: ((Engine, [String: Any]) -> Void)?
    var onExit: ((Engine, Int32) -> Void)?

    var hasExited: Bool {
        lock.lock(); defer { lock.unlock() }
        return exitStatus != nil
    }

    func start(executable: URL, arguments: [String], stderrLog: FileHandle) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrLog

        // 強參照 self：Engine 在 finishIfReady 清掉這兩個 handler 之前不會被釋放，所以不會有「還在等 EOF 時 Engine 先死」的路徑。
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.lock.lock(); self.eofSeen = true; self.lock.unlock()
                self.finishIfReady(force: false)
                return
            }
            self.consume(data)
        }
        process.terminationHandler = { proc in
            self.lock.lock(); self.exitStatus = proc.terminationStatus; self.lock.unlock()
            // 讓 stdout 剩下的行（error／bye）先處理完再回報結束；EOF 不來就 1 秒後強制回報。
            self.timerQueue.asyncAfter(deadline: .now() + 1) { self.finishIfReady(force: true) }
            self.finishIfReady(force: false)
        }
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            throw error
        }
    }

    /// 行程已結束且（EOF 已到或 force）時，回報結束，只會成功一次。
    private func finishIfReady(force: Bool) {
        lock.lock()
        guard !exitDelivered, let status = exitStatus, eofSeen || force else { lock.unlock(); return }
        exitDelivered = true
        lock.unlock()
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        DispatchQueue.main.async {
            let handler = self.onExit
            self.onEvent = nil
            self.onExit = nil
            handler?(self, status)
        }
    }

    private func consume(_ data: Data) {
        lock.lock()
        let lines = buffer.append(data)
        lock.unlock()
        for raw in lines {
            guard let line = String(data: raw, encoding: .utf8), line.hasPrefix("@ ") else { continue }
            let json = Data(line.dropFirst(2).utf8)
            guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { continue }
            DispatchQueue.main.async { self.onEvent?(self, obj) }
        }
    }

    func send(_ command: String) {
        guard !hasExited else { return }
        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
    }

    /// 請引擎結束，不阻塞：送 quit → 4 秒後還沒結束就 SIGTERM → 再 2 秒後還沒結束就 SIGKILL。
    /// 結束結果一律從 `onExit` 回來。重複呼叫沒有作用（只會有一組升級計時）。
    func stop() {
        lock.lock()
        if stopRequested || exitStatus != nil { lock.unlock(); return }
        stopRequested = true
        lock.unlock()
        send("quit")
        timerQueue.asyncAfter(deadline: .now() + 4) {
            guard !self.hasExited else { return }
            self.process.terminate()
            self.timerQueue.asyncAfter(deadline: .now() + 2) {
                guard !self.hasExited else { return }
                kill(self.process.processIdentifier, SIGKILL)
            }
        }
    }

    /// 外殼即將消失時的最後手段：立刻 SIGKILL，不等待。
    func forceKill() {
        guard !hasExited else { return }
        kill(process.processIdentifier, SIGKILL)
    }
}
