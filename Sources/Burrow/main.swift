import AppKit

// Pure AppKit entry point: Burrow is a menu bar agent whose windows host SwiftUI
// views. Starting as .accessory keeps it out of the Dock even when launched via
// `swift run` (where Info.plist's LSUIElement doesn't apply).
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
