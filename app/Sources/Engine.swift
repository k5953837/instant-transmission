import Foundation

/// 一個引擎子程序。協定見 docs/PROTOCOL.md：stdin 送指令、stdout 收 `@ ` 開頭的 JSON 事件。
/// 事件名稱放在 JSON 的 "event" 欄位（與 tests/protocol_check.py 一致）。
final class Engine {
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let exitGroup = DispatchGroup()
    private let eofGroup = DispatchGroup()
    private let lock = NSLock()
    private var buffer = Data()
    private var exitedFlag = false

    /// 使用者主動停止時為 true，結束回呼不當作錯誤處理。
    var intentionalStop = false
    /// 都在主執行緒呼叫。
    var onEvent: (([String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?

    var hasExited: Bool {
        lock.lock(); defer { lock.unlock() }
        return exitedFlag
    }

    func start(executable: URL, arguments: [String], stderrLog: FileHandle) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrLog

        exitGroup.enter()
        eofGroup.enter()

        // 強參照 self 直到 EOF（EOF 時把 handler 設 nil 就解開）：若用 weak，Engine 在 EOF 前被釋放時
        // eofGroup 永遠不會 leave，libdispatch 會因「Group object deallocated while in use」讓外殼當掉。
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.eofGroup.leave()
                return
            }
            self.consume(data)
        }
        process.terminationHandler = { [weak self] proc in
            guard let self = self else { return }
            self.lock.lock(); self.exitedFlag = true; self.lock.unlock()
            self.exitGroup.leave()
            // 讓 stdout 剩下的行（例如 error / bye）先處理完，再回報結束。
            _ = self.eofGroup.wait(timeout: .now() + 1)
            let status = proc.terminationStatus
            DispatchQueue.main.async { self.onExit?(status) }
        }
        do {
            try process.run()
        } catch {
            // 沒啟動成功就不會有 EOF／結束回呼：把 enter 補回來，否則 Engine 釋放時 libdispatch 會因
            // 「Group object deallocated while in use」讓外殼當掉。
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            eofGroup.leave()
            exitGroup.leave()
            throw error
        }
    }

    private func consume(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<nl))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for raw in lines {
            guard let line = String(data: raw, encoding: .utf8), line.hasPrefix("@ ") else { continue }
            let json = Data(line.dropFirst(2).utf8)
            guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { continue }
            DispatchQueue.main.async { [weak self] in self?.onEvent?(obj) }
        }
    }

    func send(_ command: String) {
        guard !hasExited else { return }
        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
    }

    /// 送 quit → 等 4 秒 → SIGTERM → 等 2 秒 → SIGKILL。會阻塞，請勿在需要保持回應的路徑上呼叫。
    func terminateBlocking() {
        intentionalStop = true
        if hasExited { return }
        send("quit")
        if exitGroup.wait(timeout: .now() + 4) == .timedOut {
            process.terminate()
            if exitGroup.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exitGroup.wait(timeout: .now() + 1)
            }
        }
    }
}
