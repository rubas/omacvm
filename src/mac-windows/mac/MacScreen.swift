// The desktop of this Mac as a source, or the part of it that one app's window
// takes, which it follows. Another window in front of it shows too.
import AppKit
import CoreVideo

final class MacScreen: Source {
    private let screen: ScreenSharing
    private let app: String?
    private let lock = NSLock()
    private var part: CGRect // of the screen, in pixels
    private var followed: AppWindow?
    private var window: AppWindow? {
        get { lock.withLock { followed } }
        set { lock.withLock { followed = newValue } }
    }
    private let queue = DispatchQueue(label: "mac-windows.input", qos: .userInteractive)
    private var held: UInt8 = 0
    private var modified: UInt64 = 0
    private var buttons: UInt8 = 0
    private var owed = CGVector.zero // less than a step of the wheel
    private var fitted: CGSize?
    private var watcher: DispatchSourceTimer?

    init(app: String?, login: String) throws {
        self.app = app
        screen = try ScreenSharing.open(login: login)
        // macOS drops the input of a viewer for 2 s after it shows it the screen,
        // so that a person at the Mac wins. What comes in until then waits.
        queue.async { usleep(2_500_000) }
        part = CGRect(x: 0, y: 0, width: screen.width, height: screen.height)
        guard let app else { return }
        try shell("/usr/bin/open", "-a", app)
        let name = app.hasPrefix("/") ? URL(fileURLWithPath: app).deletingPathExtension().lastPathComponent : app
        let deadline = Date().addingTimeInterval(10)
        while followed == nil, Date() < deadline {
            followed = AppWindow.front(of: name)
            if followed == nil { usleep(100_000) }
        }
        guard let followed else { throw WireError("\(app) shows no window") }
        part = pixels(followed.frame)
        screen.wanted = part
    }

    var hello: Hello {
        let part = lock.withLock { self.part }
        return Hello(width: UInt32(part.width), height: UInt32(part.height), scale: Float32(perPoint), corner: 0, touch: 0)
    }

    var title: String { app ?? Host.current().localizedName ?? "Mac" }

    func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void) {
        screen.watch { [self] new in
            if new.intersects(lock.withLock { part }) { changed() }
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        var ticks = 0
        timer.schedule(deadline: .now(), repeating: 0.1)
        timer.setEventHandler { [self] in
            ticks += 1
            do {
                if ticks % 10 == 0 { try ScreenSharing.checkSession() }
                guard try follow() else { return }
                reshaped()
                changed()
            } catch {
                note("\(error)")
                exit(0)
            }
        }
        timer.resume()
        watcher = timer
    }

    /// Whether the window moved or changed its size.
    private func follow() throws -> Bool {
        guard let last = window else { return false }
        guard let next = AppWindow.front(of: last.app, like: last) else { throw WireError("\(last.app) closed its window") }
        window = next
        let new = pixels(next.frame)
        screen.wanted = new
        return lock.withLock {
            defer { part = new }
            return new != part
        }
    }

    private var perPoint: Double { Double(screen.width) / CGDisplayBounds(CGMainDisplayID()).width }

    private func pixels(_ frame: CGRect) -> CGRect {
        frame.applying(CGAffineTransform(scaleX: perPoint, y: perPoint)).integral.intersection(CGRect(x: 0, y: 0, width: screen.width, height: screen.height))
    }

    func picture() -> CVPixelBuffer? { screen.picture(of: lock.withLock { part }) }

    /// Gives the app's window the shape of the VM's by dragging its edges, as
    /// Screen Sharing has no other way to a window.
    func fit(_ size: CGSize) {
        guard size != fitted else { return } // an app may refuse a size
        fitted = size
        queue.async { [self] in
            guard buttons == 0, let first = window?.frame else { return }
            let bounds = CGDisplayBounds(CGMainDisplayID())
            let wanted = CGPoint(x: min(first.minX + max(size.width, 200), bounds.maxX), y: min(first.minY + max(size.height, 150), bounds.maxY))
            // An app that is slow to lay out stops short, so what is left goes again.
            for _ in 0..<3 {
                guard let frame = window?.frame else { return }
                let left = CGVector(dx: wanted.x - frame.maxX, dy: wanted.y - frame.maxY)
                if abs(left.dx) < 2, abs(left.dy) < 2 { return }
                if abs(left.dx) >= 2 {
                    drag(CGPoint(x: frame.maxX - 1, y: frame.midY), by: CGVector(dx: left.dx, dy: 0))
                    usleep(150_000) // until `follow` saw it
                }
                guard let frame = window?.frame else { return }
                if abs(left.dy) >= 2 {
                    drag(CGPoint(x: frame.midX, y: frame.maxY - 1), by: CGVector(dx: 0, dy: left.dy))
                    usleep(150_000)
                }
            }
        }
    }

    /// In points of the screen.
    private func drag(_ from: CGPoint, by: CGVector) {
        guard reach(from) else { return }
        func pixel(_ part: Double) -> CGPoint { CGPoint(x: (from.x + by.dx * part) * perPoint, y: (from.y + by.dy * part) * perPoint) }
        screen.pointer(pixel(0), buttons: 0)
        screen.pointer(pixel(0), buttons: 1)
        // The window follows from where the first move ends, so that one is tiny.
        for part in [1 / (abs(by.dx) + abs(by.dy)), 0.25, 0.5, 0.75, 1] {
            usleep(12_000)
            screen.pointer(pixel(part), buttons: 1)
        }
        usleep(60_000)
        screen.pointer(pixel(1), buttons: 0)
    }

    /// Whether a press here reaches the app. Screen Sharing presses the screen,
    /// not a window, so when another app is in the way, ours comes forward first.
    private func reach(_ point: CGPoint) -> Bool {
        guard let app, let window else { return true } // the whole desktop
        for attempt in 0..<10 {
            if AppWindow.owns(window.process, point) { return true }
            if attempt == 0 { _ = try? shell("/usr/bin/open", "-a", app) }
            usleep(50_000)
        }
        note("another window covers \(window.app)")
        return false
    }

    // MARK: Input

    func input(_ type: FromGuest, _ fields: inout Fields) throws {
        switch type {
        case .motion, .button, .scroll:
            let (x, y) = (try fields.fraction(), try fields.fraction())
            let part = lock.withLock { self.part }
            let at = CGPoint(x: part.minX + x * (part.width - 1), y: part.minY + y * (part.height - 1))
            if type == .scroll {
                let by = CGVector(dx: try fields.distance() * part.width, dy: try fields.distance() * part.height)
                queue.async { self.scroll(at, by) }
                return
            }
            var press: (bit: UInt8, down: Bool)?
            if type == .button {
                let which = try fields.next(UInt8.self)
                guard which < 3 else { return }
                press = ([1, 4, 2][Int(which)], try fields.next(UInt8.self) != 0)
            }
            queue.async { [self] in
                if let press, press.down, buttons == 0, !reach(CGPoint(x: at.x / perPoint, y: at.y / perPoint)) { return }
                if let press { buttons = press.down ? buttons | press.bit : buttons & ~press.bit }
                screen.pointer(at, buttons: buttons)
            }
        case .key:
            let (usage, modifiers, down) = (try fields.next(UInt32.self), try fields.next(UInt8.self), try fields.next(UInt8.self) != 0)
            guard let sym = Self.keysym(usage, shift: modifiers & 1 != 0) else { return }
            queue.async { [self] in
                if down {
                    // Keys go to the app in front.
                    if let window, !window.inFront, !reach(CGPoint(x: window.frame.midX, y: window.frame.midY)) { return }
                    hold(modifiers)
                    // A key right after Cmd now and then loses the Cmd.
                    let since = now() - modified
                    if held & ~1 != 0, since < 30_000_000 { usleep(UInt32((30_000_000 - since) / 1000)) }
                }
                screen.key(sym, down: down)
            }
        case .modifiers:
            let modifiers = try fields.next(UInt8.self)
            queue.async { self.hold(modifiers) }
        default: break
        }
    }

    /// Screen Sharing takes the wheel as clicks of about one point each.
    private func scroll(_ at: CGPoint, _ by: CGVector) {
        owed.dx += by.dx
        owed.dy += by.dy
        let (x, y) = (owed.dx.rounded(.towardZero), owed.dy.rounded(.towardZero))
        owed.dx -= x
        owed.dy -= y
        for (steps, bit) in [(y, UInt8(y > 0 ? 8 : 16)), (x, UInt8(x > 0 ? 32 : 64))] {
            for _ in 0..<Int(abs(steps)) {
                screen.pointer(at, buttons: buttons | bit)
                screen.pointer(at, buttons: buttons)
            }
        }
    }

    private func hold(_ modifiers: UInt8) {
        if modifiers != held { modified = now() }
        for (bit, sym) in [(UInt8(1), UInt32(0xFFE1)), (2, 0xFFE3), (4, 0xFFE7), (8, 0xFFEB)] where (held ^ modifiers) & bit != 0 {
            screen.key(sym, down: modifiers & bit != 0)
        }
        held = modifiers
    }

    /// The X11 name of a key of a US keyboard, which RFB wants.
    private static func keysym(_ usage: UInt32, shift: Bool) -> UInt32? {
        let named: [UInt32: UInt32] = [
            0x28: 0xFF0D, 0x29: 0xFF1B, 0x2A: 0xFF08, 0x2B: 0xFF09, 0x4A: 0xFF50, 0x4B: 0xFF55, 0x4C: 0xFFFF, 0x4D: 0xFF57, 0x4E: 0xFF56,
            0x4F: 0xFF53, 0x50: 0xFF51, 0x51: 0xFF54, 0x52: 0xFF52,
        ]
        if let sym = named[usage] { return sym }
        if (0x3A...0x45).contains(usage) { return 0xFFBE + usage - 0x3A }
        let keys = Array((shift ? "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()    \u{20}_+{}|~:\"~<>?" : "abcdefghijklmnopqrstuvwxyz1234567890    \u{20}-=[]\\#;'`,./").unicodeScalars)
        guard usage >= 4, usage - 4 < keys.count else { return nil }
        return keys[Int(usage - 4)].value
    }

    func press(_ action: String) {}

    func type(_ text: Data) {
        for scalar in String(decoding: text, as: UTF8.self).unicodeScalars {
            let sym = scalar.value < 0x100 ? scalar.value : 0x0100_0000 + scalar.value
            queue.async { [self] in
                screen.key(sym, down: true)
                screen.key(sym, down: false)
            }
        }
    }

    func copy(_ text: Data) { queue.async { feed(text, to: "/usr/bin/pbcopy") } }
    func clipboard() -> String? { try? shell("/usr/bin/pbpaste") }
}

/// A window on the screen. macOS tells its owner and its place to everybody, and
/// only its name and its picture need Screen Recording.
struct AppWindow {
    let app: String
    let id: CGWindowID
    let process: pid_t
    let layer: Int
    let frame: CGRect
    var inFront = false // of all other apps

    /// From front to back.
    private static func all() -> [AppWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return list.compactMap { info in
            guard let layer = info[kCGWindowLayer] as? Int, let app = info[kCGWindowOwnerName] as? String, let id = info[kCGWindowNumber] as? CGWindowID,
                  let process = info[kCGWindowOwnerPID] as? pid_t, let alpha = info[kCGWindowAlpha] as? Double, alpha > 0,
                  let bounds = info[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return AppWindow(app: app, id: id, process: process, layer: layer, frame: frame)
        }
    }

    /// The frontmost window of an app, or the same one as before while it is there.
    static func front(of app: String, like last: AppWindow? = nil) -> AppWindow? {
        let windows = all().filter { $0.layer == 0 }
        let mine = windows.filter { $0.app.caseInsensitiveCompare(app) == .orderedSame && $0.frame.width > 64 && $0.frame.height > 64 }
        guard var found = mine.first(where: { $0.id == last?.id }) ?? mine.first else { return nil }
        found.inFront = windows.first?.app == found.app
        return found
    }

    /// Whether a window of this process, or a menu of its, takes a press here. The
    /// Dock and the Notification Center cover the whole screen and let it through.
    static func owns(_ process: pid_t, _ point: CGPoint) -> Bool {
        all().first { ($0.layer == 0 || $0.process == process) && $0.frame.contains(point) }?.process == process
    }
}
