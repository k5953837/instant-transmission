import AppKit

// 預覽共享檔「讀取端」的非 GUI 檢查：用的是外殼真正會用的 PreviewReader（app/Sources/PreviewWindow.swift），不是另寫一份。
// 對一個真的引擎（或 mock）正在寫的檔案：
//   1. 開檔、驗檔頭、mmap 成功；
//   2. 約 2.5 秒內讀到多張 seq 嚴格遞增的完整畫面（15 fps → 至少 20 張），尺寸與檔頭一致；
//   3. 畫面不是純色（亮度標準差夠大）；順便把最後一張存成 PNG（第 3 個參數）給人看；
//   4. 印出 FRAMES_OK 後，等引擎 `preview off` 刪檔：檔案不在了之後，讀取端不當、不再有新畫面（舊映射停在最後一幀）。
// 用法：preview_reader_check <preview.bin> [最少張數=20] [輸出 png]
// 編譯：swiftc -parse-as-library -swift-version 5 -target arm64-apple-macos26.0 -framework AppKit \
//        $(ls app/Sources/*.swift | grep -v main.swift) app/tests/preview_reader_check.swift -o build/preview_reader_check
// 一鍵：app/tests/preview_reader_check.sh <reel.mp4>

@main
enum PreviewReaderCheck {
    static func fail(_ msg: String) -> Never {
        print("FAIL \(msg)")
        exit(1)
    }

    static func main() {
        let args = CommandLine.arguments
        guard args.count >= 2 else { fail("用法：preview_reader_check <preview.bin> [最少張數] [輸出 png]") }
        let path = args[1]
        let minFrames = args.count > 2 ? Int(args[2]) ?? 20 : 20
        guard let reader = PreviewReader(path: path) else { fail("PreviewReader 開不起來 \(path)") }
        print("OPEN \(reader.width)x\(reader.height)")

        var seqs: [UInt64] = []
        var states = Set<UInt32>()
        var last: PreviewFrame?
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if let f = reader.readFrame() {
                if let prev = seqs.last, f.seq <= prev { fail("seq 沒有遞增：\(prev) → \(f.seq)") }
                if f.width != reader.width || f.height != reader.height || f.image.width != f.width || f.image.height != f.height {
                    fail("畫面尺寸與檔頭不符 \(f.width)x\(f.height)")
                }
                seqs.append(f.seq)
                states.insert(f.state)
                last = f
            }
            usleep(15_000)   // 約 66 Hz 輪詢：比寫入端快，驗證「seq 沒變就不重複給」
        }
        guard seqs.count >= minFrames, let f = last else { fail("2.5 秒只讀到 \(seqs.count) 張新畫面（要 ≥ \(minFrames)）") }
        print("FRAMES \(seqs.count) seq \(seqs.first!)…\(seqs.last!) states=\(states.sorted())")

        // 非純色：把畫面縮成 64×36 的灰階，算標準差
        let std = grayStd(f.image)
        print(String(format: "STD %.1f", std))
        if std < 5 { fail("畫面近乎純色（亮度標準差 \(std)）") }

        if args.count > 3 { savePNG(f.image, to: args[3]) }
        print("FRAMES_OK")
        fflush(stdout)

        // 等檔案被刪（引擎 preview off：先停止寫入、再刪檔）：最多 15 秒；等的期間照常讀，所以 lastSeq 追得上寫入端
        let gone = Date().addingTimeInterval(15)
        while reader.fileStillThere, Date() < gone { _ = reader.readFrame(); usleep(15_000) }
        guard !reader.fileStillThere else { fail("preview off 之後檔案還在") }
        while reader.readFrame() != nil {}      // 刪檔前最後幾張
        let seqAtGone = reader.lastSeq
        usleep(900_000)
        // 舊映射仍可讀、不會當；引擎已停止寫入，不會有更新的畫面
        if reader.readFrame() != nil || reader.lastSeq != seqAtGone { fail("檔案被刪之後還有新畫面（seq \(seqAtGone) → \(reader.lastSeq)）") }
        print("GONE_OK")
    }

    static func grayStd(_ img: CGImage) -> Double {
        let w = 64, h = 36
        var buf = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let mean = buf.reduce(0.0) { $0 + Double($1) } / Double(buf.count)
        let v = buf.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(buf.count)
        return v.squareRoot()
    }

    static func savePNG(_ img: CGImage, to path: String) {
        let rep = NSBitmapImageRep(cgImage: img)
        if let data = rep.representation(using: .png, properties: [:]) { try? data.write(to: URL(fileURLWithPath: path)); print("PNG \(path)") }
    }
}
