// What the VM's window shows. A source gives pictures and takes input, and
// `stream` does the rest.
import CoreVideo
import Foundation
import IOKit.pwr_mgt

struct Hello {
    var width: UInt32 // the picture at its best
    var height: UInt32
    var scale: Float32 // pixels per point
    var corner: Float32 // the radius of the picture's corners, as a part of its width
    var touch: UInt32 // 1: a touch screen, 0: a pointer
    var turn: UInt32 // quarter turns to the right that the window shows the picture with
}

protocol Source: AnyObject {
    var hello: Hello { get }
    var title: String { get }
    /// Calls `changed` for a new picture, `reshaped` when `hello` changed, and
    /// `gone` with the reason when there is nothing left to show.
    func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void, gone: @escaping (String) -> Void)
    func picture() -> CVPixelBuffer?
    /// The VM's window has this many pixels, and its desktop this many for one point.
    func fit(_ window: CGSize, scale: Double)
    /// A touch, a click, a scroll or a key.
    func input(_ type: FromGuest, _ fields: inout Fields) throws
    func press(_ action: String)
    /// The person closed the window. Returns whether the source is done with it, and
    /// otherwise `gone` comes later.
    func close() -> Bool
    /// Characters that no key of a US keyboard types.
    func type(_ text: Data)
    func copy(_ text: Data)
    func clipboard() -> String?
    /// The picture as a PNG with every pixel.
    func screenshot() throws -> Data
}

/// Returns true once the person closed the window, and false when the connection
/// is gone. When there is no picture any more, it says why and calls `ended`.
func stream(_ source: Source, over wire: Wire, ended: @escaping () -> Never) throws -> Bool {
    func end(_ reason: String) {
        wire.send(.bye, reason)
        ended()
    }
    let streamer = Streamer(source, over: wire, failed: end)
    func greet() {
        var hello = source.hello
        withUnsafeBytes(of: &hello) { head in Data(source.title.utf8).withUnsafeBytes { wire.send(.hello, [head, $0]) } }
    }
    greet()
    source.start(changed: streamer.changed, reshaped: {
        greet()
        streamer.reshaped()
    }, gone: end)

    let clipboard = Clipboard(source, wire)
    let awake = Awake()

    return try wire.readAll { type, data in
        var fields = Fields(data)
        switch type {
        case .size:
            let (width, height) = (Int(try fields.next(UInt32.self)), Int(try fields.next(UInt32.self)))
            guard (64...8192).contains(width), (64...8192).contains(height) else { throw WireError("no window is \(width)x\(height)") }
            source.fit(CGSize(width: Double(try fields.next(UInt32.self)), height: Double(try fields.next(UInt32.self))),
                       scale: Double(try fields.next(UInt32.self)) / 120)
            streamer.resize(width: width, height: height)
        case .ack: streamer.acknowledge(try fields.next(UInt32.self))
        case .refresh: streamer.refresh()
        case .touch, .button, .motion, .scroll, .key:
            awake.used()
            streamer.input(try fields.next(UInt32.self))
            try source.input(type, &fields)
            // A click may have been the "Copy" of a menu.
            if type == .touch || type == .button { clipboard.send(copied: false) }
        case .modifiers: try source.input(type, &fields)
        case .text: source.type(data)
        case .clipboard: clipboard.receive(data)
        case .action:
            switch String(decoding: data, as: UTF8.self) {
            case "close": if source.close() { return false }
            case "copy": clipboard.send(copied: true)
            case "screenshot":
                DispatchQueue.global().async {
                    do { wire.send(.image, try source.screenshot()) } catch { note("no screenshot: \(error)") }
                }
            case let action: source.press(action)
            }
        case .ping:
            var time = now().littleEndian
            data.withUnsafeBytes { ping in withUnsafeBytes(of: &time) { wire.send(.pong, [ping, $0]) } }
        }
        return true
    }
}

/// Keeps the Mac from falling asleep while somebody uses it from the VM. A window
/// that is only open doesn't.
private final class Awake {
    private var last: UInt64 = 0
    private var assertion = IOPMAssertionID(0)

    func used() {
        guard last == 0 || now() - last > 30 * NSEC_PER_SEC else { return }
        last = now()
        IOPMAssertionDeclareUserActivity("omacvm mac-windows" as CFString, kIOPMUserActiveRemote, &assertion)
    }
}

/// Keeps the clipboards of the VM and of the source the same.
private final class Clipboard: @unchecked Sendable {
    private let source: Source
    private let wire: Wire
    private let queue = DispatchQueue(label: "mac-windows.clipboard")
    private let lock = NSLock()
    private var known: String? // to the VM
    private var asked = 0

    init(_ source: Source, _ wire: Wire) {
        (self.source, self.wire) = (source, wire)
        queue.async { [self] in
            let text = source.clipboard()
            lock.withLock { known = known ?? text }
        }
    }

    /// Comes each time the window gets the keyboard. The same text again would replace a
    /// picture or a file that the person copied on the Mac.
    func receive(_ text: Data) {
        let new = String(decoding: text, as: UTF8.self)
        if lock.withLock({ defer { known = new }; return known != new }) { source.copy(text) }
    }

    /// Sends what an app copied, which takes the app a moment. After a Cmd+C it
    /// goes out at the last look in any case, as it may be the same text again.
    func send(copied: Bool) {
        queue.async { [self] in
            asked += 1
            look(for: asked, after: copied ? 0.15 : 0.4, times: copied ? 4 : 1, copied)
        }
    }

    private func look(for mine: Int, after delay: Double, times: Int, _ copied: Bool) {
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            guard mine == asked, let text = source.clipboard(), !text.isEmpty else { return }
            let old = lock.withLock { known == text }
            if old, times > 1 { return look(for: mine, after: delay, times: times - 1, copied) }
            if old, !copied { return }
            lock.withLock { known = text }
            wire.send(.clipboard, text)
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
    run.standardOutput = FileHandle.nullDevice // ours is the connection to the VM
    guard (try? run.run()) != nil else { return }
    try? pipe.fileHandleForWriting.write(contentsOf: text)
    try? pipe.fileHandleForWriting.close()
    run.waitUntilExit()
}
