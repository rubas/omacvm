// The pointer and the keyboard of an app's display. The Mac has only one of each, so
// they move for everybody who uses this Mac at the same time.
//
// The events enter at the session, as a Mac that lets us control only chosen apps
// (macOS 27.3) refuses them at the HID system. It then hands them to those apps alone.
import AppKit
import Carbon.HIToolbox

final class Hands {
    private let queue = DispatchQueue(label: "mac-windows.hands", qos: .userInteractive)
    private let source = CGEventSource(stateID: .combinedSessionState)
    private let layout: [String: (code: CGKeyCode, shift: Bool)]
    private let repeatAfter = NSEvent.keyRepeatDelay, repeatEvery = NSEvent.keyRepeatInterval
    private var buttons: Set<UInt8> = []
    private var clicks = (count: Int64(0), at: CGPoint.zero, time: UInt64(0), button: UInt8(0))
    private var held: UInt8 = 0
    private var keys: [UInt32: CGEvent] = [:]
    private var repeating: DispatchSourceTimer?
    private var scrolling = false

    /// On the main thread, which macOS wants for the keyboard's layout.
    init() { layout = Self.keys() }

    func run(_ block: @escaping () -> Void) { queue.async(execute: block) }

    // MARK: Pointer

    func move(_ at: CGPoint) {
        guard let button = buttons.first else { return mouse(.mouseMoved, at, .left) }
        mouse([.leftMouseDragged, .rightMouseDragged, .otherMouseDragged][Int(button)], at, Self.names[Int(button)])
    }

    func press(_ button: UInt8, down: Bool, _ at: CGPoint) {
        guard button < 3, buttons.contains(button) != down else { return }
        if down {
            buttons.insert(button)
            let again = clicks.button == button && now() - clicks.time < UInt64(NSEvent.doubleClickInterval * 1e9)
                && abs(clicks.at.x - at.x) < 5 && abs(clicks.at.y - at.y) < 5
            clicks = (again ? clicks.count + 1 : 1, at, now(), button)
        } else { buttons.remove(button) }
        let types: [[CGEventType]] = [[.leftMouseDown, .leftMouseUp], [.rightMouseDown, .rightMouseUp], [.otherMouseDown, .otherMouseUp]]
        mouse(types[Int(button)][down ? 0 : 1], at, Self.names[Int(button)])
    }

    private static let names: [CGMouseButton] = [.left, .right, .center]

    private func mouse(_ type: CGEventType, _ at: CGPoint, _ button: CGMouseButton) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: button) else { return }
        if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: clicks.count) }
        event.flags = flags
        event.post(tap: .cgSessionEventTap)
    }

    /// By this many points. `phase` as in the message: 0 moves, 1 the fingers left, 2 a
    /// notch of a wheel.
    func scroll(_ by: CGVector, phase: UInt8, _ at: CGPoint) {
        if buttons.isEmpty { mouse(.mouseMoved, at, .left) }
        guard phase != 1 || scrolling,
              let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(by.dy.rounded()), wheel2: Int32(by.dx.rounded()), wheel3: 0)
        else { return }
        if phase != 2 {
            // As from a trackpad, so that a page can bounce and a view can snap.
            let step: CGScrollPhase = phase == 1 ? .ended : scrolling ? .changed : .began
            event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(step.rawValue))
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: by.dy)
            event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: by.dx)
            scrolling = phase == 0
        }
        event.flags = flags
        event.post(tap: .cgSessionEventTap)
    }

    // MARK: Keys

    private var flags: CGEventFlags {
        var flags = CGEventFlags()
        for (bit, flag, _) in Self.modifiers where held & bit != 0 { flags.insert(flag) }
        return flags
    }

    private static let modifiers: [(UInt8, CGEventFlags, Int)] = [
        (1, .maskShift, kVK_Shift), (2, .maskControl, kVK_Control), (4, .maskAlternate, kVK_Option), (8, .maskCommand, kVK_Command),
    ]

    func hold(_ modifiers: UInt8) {
        for (bit, _, code) in Self.modifiers where (held ^ modifiers) & bit != 0 {
            held ^= bit
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: held & bit != 0)
            event?.flags = flags
            event?.post(tap: .cgSessionEventTap)
        }
    }

    /// `usage` is the key of a US keyboard that types the character.
    func key(_ usage: UInt32, _ modifiers: UInt8, down: Bool) {
        if !down {
            guard let event = keys.removeValue(forKey: usage) else { return }
            if keys.isEmpty { repeating = nil }
            event.type = .keyUp
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
            event.post(tap: .cgSessionEventTap)
            return
        }
        hold(modifiers)
        var event: CGEvent?
        if let code = Self.named[usage] {
            event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true)
            event?.flags = flags
        } else if let character = Self.character(usage, shift: modifiers & 1 != 0) { event = typing(character) }
        guard let event else { return }
        event.post(tap: .cgSessionEventTap)
        keys[usage] = event
        // macOS repeats only the keys of a real keyboard.
        guard repeatEvery > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + repeatAfter, repeating: repeatEvery)
        timer.setEventHandler {
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
            event.post(tap: .cgSessionEventTap)
        }
        timer.resume()
        repeating = timer
    }

    func type(_ text: String) {
        for character in text {
            guard let event = typing(String(character)) else { continue }
            event.post(tap: .cgSessionEventTap)
            event.type = .keyUp
            event.post(tap: .cgSessionEventTap)
        }
    }

    /// The key that types this on the Mac's own layout. Without one, the event only
    /// carries the text.
    private func typing(_ text: String) -> CGEvent? {
        let key = layout[text]
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key?.code ?? 0, keyDown: true) else { return nil }
        event.flags = key?.shift == true ? flags.union(.maskShift) : key != nil && held & ~1 == 0 ? flags.subtracting(.maskShift) : flags
        // An event with a text of its own is no shortcut for an app.
        if key == nil || held & ~1 == 0 {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        return event
    }

    /// Lets go of everything, as the Mac would keep it pressed. Waits until that is done.
    func finish() {
        queue.sync {
            for usage in Array(keys.keys) { key(usage, 0, down: false) }
            hold(0)
            for button in buttons { press(button, down: false, clicks.at) }
        }
    }

    private static let named: [UInt32: Int] = {
        var keys: [UInt32: Int] = [
            0x28: kVK_Return, 0x29: kVK_Escape, 0x2A: kVK_Delete, 0x2B: kVK_Tab, 0x2C: kVK_Space, 0x4A: kVK_Home, 0x4B: kVK_PageUp, 0x4C: kVK_ForwardDelete,
            0x4D: kVK_End, 0x4E: kVK_PageDown, 0x4F: kVK_RightArrow, 0x50: kVK_LeftArrow, 0x51: kVK_DownArrow, 0x52: kVK_UpArrow,
        ]
        for (i, code) in [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12].enumerated() { keys[0x3A + UInt32(i)] = code }
        return keys
    }()

    private static func character(_ usage: UInt32, shift: Bool) -> String? {
        let keys = Array(shift ? "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()     _+{}|~:\"~<>?" : "abcdefghijklmnopqrstuvwxyz1234567890     -=[]\\#;'`,./")
        guard usage >= 4, usage - 4 < keys.count, keys[Int(usage - 4)] != " " else { return nil }
        return String(keys[Int(usage - 4)])
    }

    /// Each character that the Mac's layout types with a key alone or with Shift.
    private static func keys() -> [String: (code: CGKeyCode, shift: Bool)] {
        var keys: [String: (code: CGKeyCode, shift: Bool)] = [:]
        guard let layout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(), let raw = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData) else { return keys }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        data.withUnsafeBytes { bytes in
            let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress!
            for shift in [false, true] {
                for code in CGKeyCode(0)..<0x33 where keys.count < 256 {
                    var (dead, length, units) = (UInt32(0), 0, [UniChar](repeating: 0, count: 4))
                    let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), shift ? UInt32(shiftKey >> 8) : 0, UInt32(LMGetKbdType()),
                                                OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, units.count, &length, &units)
                    let text = String(utf16CodeUnits: units, count: length)
                    if status == noErr, length > 0, keys[text] == nil { keys[text] = (code, shift) }
                }
            }
        }
        return keys
    }
}
