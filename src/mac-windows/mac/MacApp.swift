// An app of this Mac as a source. It gets a display of its own in the size of the VM's
// window, with its menu bar, and all its windows fill that display.
import AppKit

final class MacApp: Source {
    let title: String
    private let app: NSRunningApplication
    private let started: Bool // by us, so it quits with its last window
    private var desk: Desk?
    private var hands: Hands?
    private var changed: () -> Void = {}, reshaped: () -> Void = {}, gone: (String) -> Void = { _ in }
    private var observer: AXObserver?
    private var watch: Timer?
    private var hadWindows = false, empty = 0
    private lazy var element = AXUIElementCreateApplication(app.processIdentifier)

    // MARK: Which app

    /// By its bundle identifier, its path or its name.
    static func find(_ name: String) throws -> URL {
        if name.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return url }
        if name.hasPrefix("/"), FileManager.default.fileExists(atPath: name) { return URL(fileURLWithPath: name) }
        if let url = installed().first(where: { $0.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }) { return url }
        throw WireError("This Mac has no app called \(name).")
    }

    private static func installed() -> [URL] {
        ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", NSHomeDirectory() + "/Applications"].flatMap {
            (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: $0), includingPropertiesForKeys: nil)) ?? []
        }.filter { $0.pathExtension == "app" }
    }

    struct Listed: Codable { let id: String, name: String }

    /// The apps for the VM's menu, without those that have no windows.
    static func list() -> [Listed] {
        var seen = Set<String>()
        return installed().compactMap { url -> Listed? in
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, bundle.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true,
                  bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true, id != Bundle.main.bundleIdentifier, seen.insert(id).inserted else { return nil }
            return Listed(id: id, name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: Opening

    /// What this Mac still has to allow, in the words of its System Settings.
    static func missing() -> [String] {
        var lists: [String] = []
        if !CGPreflightScreenCaptureAccess() { lists.append("Screen & System Audio Recording") }
        if !AXIsProcessTrusted() {
            lists.append(ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? "Device Control and Data Access" : "Accessibility")
        }
        return lists
    }

    /// Puts this app into the lists, switched off. macOS asks the person at the Mac.
    static func ask() {
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if !AXIsProcessTrusted() { AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) }
    }

    @MainActor
    static func open(_ name: String) async throws -> MacApp {
        let url = try find(name)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle(url: url)?.bundleIdentifier ?? "").first
        let how = NSWorkspace.OpenConfiguration()
        how.activates = true
        how.addsToRecentItems = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: how)
        // After a lost connection, the app that we started still runs.
        let marked = UserDefaults.standard.string(forKey: "started") == "\(app.processIdentifier)"
        if running == nil { UserDefaults.standard.set("\(app.processIdentifier)", forKey: "started") }
        return MacApp(app, started: running == nil || marked)
    }

    private init(_ app: NSRunningApplication, started: Bool) {
        (self.app, self.started) = (app, started)
        title = app.localizedName ?? "Mac"
    }

    // MARK: The source

    var hello: Hello {
        let size = desk?.size ?? CGSize(width: 1280, height: 800)
        return Hello(width: UInt32(size.width) * 2, height: UInt32(size.height) * 2, scale: 2, corner: 0, touch: 0, turn: 0)
    }

    func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void, gone: @escaping (String) -> Void) {
        (self.changed, self.reshaped, self.gone) = (changed, reshaped, gone)
    }

    /// The first size makes the display, so that the app starts in the right one.
    func fit(_ window: CGSize) {
        DispatchQueue.main.async { [self] in
            // A pixel of the display is a pixel of the window, which keeps it sharp.
            let size = CGSize(width: (window.width / 2).rounded(.down), height: (window.height / 2).rounded(.down))
            do {
                if let desk {
                    guard try desk.resize(size) else { return }
                    arrange(all: true)
                } else {
                    let new = try Desk(size)
                    (desk, hands) = (new, Hands())
                    follow()
                    new.start(changed: changed, gone: gone)
                }
                reshaped()
            } catch { gone("\(error)") }
        }
    }

    func picture() -> CVPixelBuffer? { desk?.picture() }

    // MARK: Its windows

    private func windows() -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    /// Fills the display with each window that isn't there yet, or with all of them. A
    /// dialog and a window with a fixed size only move.
    private func arrange(all: Bool) {
        guard let desk else { return }
        let room = desk.room
        for window in windows() {
            var place = CGPoint.zero, value: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &value) == .success { AXValueGetValue(value as! AXValue, .cgPoint, &place) }
            guard all || !desk.frame.contains(place) else { continue }
            var corner = room.origin, size = room.size
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &corner)!)
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        }
    }

    private func follow() {
        let callback: AXObserverCallback = { _, _, _, me in Unmanaged<MacApp>.fromOpaque(me!).takeUnretainedValue().arrange(all: false) }
        if AXObserverCreate(app.processIdentifier, callback, &observer) == .success, let observer {
            for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification] {
                AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        front()
        arrange(all: true)
        // An app that starts slowly has no windows to watch yet, and none tells us when its last one closes.
        watch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [self] _ in
            if app.isTerminated { return gone("") }
            if !windows().isEmpty {
                if !hadWindows { arrange(all: true) }
                (hadWindows, empty) = (true, 0)
            } else if hadWindows {
                empty += 1
                // Not at once, as some apps close a window to open the next.
                if empty == 4 {
                    if started { app.terminate() }
                    gone("")
                }
            }
        }
    }

    private func front() {
        if !app.isActive { AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue) }
    }

    /// Closes its windows. One with something to save asks, and then stays with its
    /// question until the person answers.
    func close() -> Bool {
        DispatchQueue.main.async { [self] in
            front()
            for window in windows() {
                var button: CFTypeRef?
                if AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button) == .success { AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) }
            }
        }
        return false
    }

    // MARK: Input

    func input(_ type: FromGuest, _ fields: inout Fields) throws {
        guard let desk, let hands else { return }
        if type == .modifiers {
            let modifiers = try fields.next(UInt8.self)
            return hands.run { hands.hold(modifiers) }
        }
        if type == .key {
            let (usage, modifiers, down) = (try fields.next(UInt32.self), try fields.next(UInt8.self), try fields.next(UInt8.self) != 0)
            return hands.run { [self] in
                front()
                hands.key(usage, modifiers, down: down)
            }
        }
        let (x, y) = (try fields.fraction(), try fields.fraction())
        let frame = desk.frame
        let at = CGPoint(x: frame.minX + x * (frame.width - 1), y: frame.minY + y * (frame.height - 1))
        switch type {
        case .motion: hands.run { hands.move(at) }
        case .button:
            let (button, down) = (try fields.next(UInt8.self), try fields.next(UInt8.self) != 0)
            hands.run { hands.press(button, down: down, at) }
        case .scroll:
            let by = CGVector(dx: try fields.distance() * frame.width, dy: try fields.distance() * frame.height)
            let phase = try fields.next(UInt8.self)
            hands.run { hands.scroll(by, phase: phase, at) }
        default: break // a Mac has no touch screen
        }
    }

    func type(_ text: Data) {
        hands?.run { [self] in
            front()
            hands?.type(String(decoding: text, as: UTF8.self))
        }
    }

    func press(_: String) {}
    func release() { hands?.finish() }

    func copy(_ text: Data) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: text, as: UTF8.self), forType: .string)
    }

    func clipboard() -> String? { NSPasteboard.general.string(forType: .string) }

    func screenshot() throws -> Data {
        guard let picture = picture() else { throw WireError("there is no picture yet") }
        let image = CIImage(cvPixelBuffer: picture)
        guard let png = CIContext().pngRepresentation(of: image, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { throw WireError("the picture did not turn into a PNG") }
        return png
    }
}
