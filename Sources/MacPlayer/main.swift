import AppKit
import Foundation

// libmpv requires LC_NUMERIC="C" before mpv_create() / mpv_initialize().
setlocale(LC_NUMERIC, "C")

// Entry point. AppKit only; no SwiftUI is used anywhere in MacPlayer.
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
