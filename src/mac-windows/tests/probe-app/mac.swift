// A Mac app for measuring, like the iOS one: its window turns black or white with
// each click.
import AppKit

final class Flash: NSView {
    var white = true
    override func draw(_ dirty: NSRect) { (white ? NSColor.white : .black).setFill(); dirty.fill() }
    override func mouseDown(with _: NSEvent) { white.toggle(); needsDisplay = true }
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 600, height: 500), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
window.contentView = Flash()
window.makeKeyAndOrderFront(nil)
app.activate()
app.run()
