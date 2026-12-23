// What the VM's window shows: a simulator, an app or the desktop. A source gives
// pictures and takes input, and `stream` does the rest.
import CoreVideo
import Foundation

struct Hello {
    var width: UInt32 // the picture at its best
    var height: UInt32
    var scale: Float32 // pixels per point
    var corner: Float32 // the radius of the picture's corners, as a part of its width
    var touch: UInt32 // 1: a touch screen, 0: a pointer
}

protocol Source: AnyObject {
    var hello: Hello { get }
    var title: String { get }
    /// Calls `changed` for a new picture, and `reshaped` when `hello` changed.
    func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void)
    func picture() -> CVPixelBuffer?
    /// The VM's window has this size, in points.
    func fit(_ window: CGSize)
    /// A touch, a click, a scroll or a key.
    func input(_ type: FromGuest, _ fields: inout Fields) throws
    func press(_ action: String)
    /// Characters that no key of a US keyboard types.
    func type(_ text: Data)
    func copy(_ text: Data)
    func clipboard() -> String?
}

func stream(_ source: Source, over wire: Wire) throws {
    let streamer = Streamer(wire: wire, fps: 60, bitsPerPixel: 0.12) { source.picture() }
    func greet() {
        var hello = source.hello
        withUnsafeBytes(of: &hello) { head in Data(source.title.utf8).withUnsafeBytes { wire.send(.hello, [head, $0]) } }
    }
    greet()
    source.start(changed: streamer.changed, reshaped: greet)

    // What the VM knows of the clipboard, only used on its queue.
    let clipboard = DispatchQueue(label: "mac-windows.clipboard")
    var known: String?
    clipboard.async { known = source.clipboard() }
    var asked = 0
    /// Sends the clipboard when an app changed it, once per burst of input. The
    /// app needs a moment to do so.
    func sendClipboard(after delay: Double) {
        clipboard.async {
            asked += 1
            let mine = asked
            clipboard.asyncAfter(deadline: .now() + delay) {
                guard mine == asked, let text = source.clipboard(), !text.isEmpty, text != known else { return }
                known = text
                wire.send(.clipboard, text)
            }
        }
    }

    try wire.readAll { type, data in
        var fields = Fields(data)
        switch type {
        case .size:
            let (width, height) = (Int(try fields.next(UInt32.self)), Int(try fields.next(UInt32.self)))
            guard (64...8192).contains(width), (64...8192).contains(height) else { throw WireError("no window is \(width)x\(height)") }
            let window = (Double(try fields.next(UInt32.self)), Double(try fields.next(UInt32.self)), max(Double(try fields.next(UInt32.self)), 120) / 120)
            source.fit(CGSize(width: window.0 / window.2, height: window.1 / window.2))
            // Never more pixels than the source has.
            let best = source.hello
            let fit = min(1, Double(best.width) / Double(width), Double(best.height) / Double(height))
            streamer.resize(width: Int(Double(width) * fit), height: Int(Double(height) * fit))
        case .ack: streamer.acknowledge(try fields.next(UInt32.self))
        case .refresh: streamer.refresh()
        case .touch, .button, .motion, .scroll, .key:
            streamer.input(try fields.next(UInt32.self))
            try source.input(type, &fields)
            // A click may have been the "Copy" of a menu.
            if type == .touch || type == .button { sendClipboard(after: 0.4) }
        case .modifiers: try source.input(type, &fields)
        case .text: source.type(data)
        case .clipboard:
            clipboard.async { known = String(decoding: data, as: UTF8.self) }
            source.copy(data)
        case .action:
            let action = String(decoding: data, as: UTF8.self)
            if action == "copy" { sendClipboard(after: 0.15) } else { source.press(action) }
        case .ping:
            var time = now().littleEndian
            data.withUnsafeBytes { ping in withUnsafeBytes(of: &time) { wire.send(.pong, [ping, $0]) } }
        }
    }
}

/// Runs a tool of the Mac with `text` as its input.
func feed(_ text: Data, to command: String, _ arguments: String...) {
    let run = Process()
    run.executableURL = URL(fileURLWithPath: command)
    run.arguments = arguments
    let pipe = Pipe()
    run.standardInput = pipe
    guard (try? run.run()) != nil else { return }
    try? pipe.fileHandleForWriting.write(contentsOf: text)
    try? pipe.fileHandleForWriting.close()
    run.waitUntilExit()
}
