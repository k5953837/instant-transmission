import AppKit
import AVFoundation
import Carbon

// 寫入已結束的引擎 stdin 時不要讓外殼被 SIGPIPE 殺掉。
signal(SIGPIPE, SIG_IGN)

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
