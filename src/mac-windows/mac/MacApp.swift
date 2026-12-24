// An app of this Mac as a source. It gets a display of its own in the size of the VM's
// window, with its menu bar, and all its windows fill that display.
import AppKit
import CryptoKit

final class MacApp: Source, @unchecked Sendable {
    let title: String
    private let app: NSRunningApplication
    private let element: AXUIElement
    private let started: Bool // by us, so it quits with its last window
    private let fitting = DispatchQueue(label: "mac-windows.fit")
    private var desk: Desk?
    private var hands: Hands?
    private var changed: () -> Void = {}, reshaped: () -> Void = {}, gone: (String) -> Void = { _ in }
    private var observer: AXObserver?
    private var watch: Timer?
    private var hadWindows = false, empty = 0
    private var asked = (size: CGSize.zero, density: UInt32(2)) // by the VM's window. For `fitting`
    private var needs: [AXUIElement: CGSize] = [:] // of windows that don't get as small as the VM's, and of all sheets
    private var menuBar: CGFloat = 0 // its height, or 0 when it hides itself. For the hands

    // MARK: Which app

    /// By its bundle identifier, its path or its name.
    static func find(_ name: String) throws -> URL {
        if name.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return url }
        if name.hasPrefix("/"), FileManager.default.fileExists(atPath: name) { return URL(fileURLWithPath: name) }
        if let url = installed().first(where: { $0.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }) { return url }
        throw WireError("This Mac has no app called \(name). Run omacvm-mac apps to see the list.")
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

    /// The option of macOS 27.3 that asks for one app, as a person can allow only some of
    /// them there. Looked up, as an older Xcode doesn't know it.
    private static let target = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "kAXTrustedCheckOptionTargetBundleIdentifier")
        .map { $0.load(as: CFString.self) }

    private static func controls(_ app: URL, ask: Bool = false) -> Bool {
        var options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as CFString: ask as CFTypeRef]
        if let target, let id = Bundle(url: app)?.bundleIdentifier { options[target] = id as CFString }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// What the person at this Mac still has to allow, or nil.
    static func missing(for app: URL) -> String? {
        let title = app.deletingPathExtension().lastPathComponent
        var steps: [String] = []
        if !CGPreflightScreenCaptureAccess() { steps.append("Switch on OmacVM Mac Windows in \"Screen & System Audio Recording\".") }
        if !controls(app) {
            steps.append(target != nil
                ? "In \"System & App Protection Override\", set OmacVM Mac Windows to \"Override System Protections\" to allow every app. To allow only \(title), add it under \"Choose Apps\" and set it to \"Always\"."
                : "Switch on OmacVM Mac Windows in \"\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? "Device Control and Data Access" : "Accessibility")\".")
        }
        guard !steps.isEmpty else { return nil }
        // Puts us into the lists. macOS shows its dialogs for that, so only the first time,
        // and not for each app that this Mac doesn't let us control.
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if !AXIsProcessTrusted() { _ = controls(app, ask: true) }
        return "The Mac doesn't allow \(title) here yet. On its screen, open System Settings > Privacy & Security. \(steps.joined(separator: " ")) Then try again."
    }

    @MainActor
    static func open(_ url: URL) async throws -> MacApp {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle(url: url)?.bundleIdentifier ?? "").first
        let how = NSWorkspace.OpenConfiguration()
        how.activates = true
        how.addsToRecentItems = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: how)
        // After a lost connection, the app that we started still runs.
        let mark = "started \(url.path)"
        if running == nil { UserDefaults.standard.set(Int(app.processIdentifier), forKey: mark) }
        return MacApp(app, started: UserDefaults.standard.integer(forKey: mark) == Int(app.processIdentifier))
    }

    private init(_ app: NSRunningApplication, started: Bool) {
        (self.app, self.started, element) = (app, started, AXUIElementCreateApplication(app.processIdentifier))
        title = app.localizedName ?? "Mac"
    }

    // MARK: The source

    var hello: Hello {
        let (size, density) = desk.map { ($0.size, $0.density) } ?? (CGSize(width: 1280, height: 800), 2)
        return Hello(width: UInt32(size.width) * density, height: UInt32(size.height) * density, scale: Float32(density), corner: 0, touch: 0, turn: 0)
    }

    func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void, gone: @escaping (String) -> Void) {
        (self.changed, self.reshaped, self.gone) = (changed, reshaped, gone)
    }

    /// The first size makes the display, so that the app starts in the right one. Waiting for
    /// it on the main thread would keep macOS from telling us that it changed.
    func fit(_ window: CGSize, scale: Double) {
        // A pixel of the display is a pixel of the window, which keeps it sharp. The Mac
        // knows only displays with 1 or 2 of them for a point.
        let density: UInt32 = scale < 1.5 ? 1 : 2
        let size = CGSize(width: (window.width / Double(density)).rounded(.down), height: (window.height / Double(density)).rounded(.down))
        fitting.async { [self] in
            asked = (size, density)
            refit()
        }
    }

    private func refit() {
        guard let desk else {
            do {
                let new = try Desk(asked.size, asked.density)
                DispatchQueue.main.sync {
                    (desk, hands) = (new, Hands())
                    follow()
                }
                new.start(changed: changed, reshaped: reshaped, gone: gone)
            } catch { gone("\(error)") }
            return
        }
        let needs = DispatchQueue.main.sync { Array(self.needs.values) }
        let grow = needs.reduce(1) { max($0, $1.width / asked.size.width, $1.height / asked.size.height) }
        do {
            guard try resize(desk, CGSize(width: asked.size.width * grow, height: asked.size.height * grow)) else { return }
            DispatchQueue.main.sync { arrange(windows() ?? []) }
        } catch { note("\(error)") } // The window shows the display in its size from before.
        desk.show()
    }

    /// macOS puts a pointer that a smaller display leaves outside on its lower edge, and there
    /// it brings the Dock. So it waits at the top and then goes back to its place.
    private func resize(_ desk: Desk, _ size: CGSize) throws -> Bool {
        let before = desk.frame, at = CGEvent(source: nil)?.location ?? .zero
        guard before.contains(at) else { return try desk.resize(size, asked.density) }
        CGWarpMouseCursorPosition(CGPoint(x: before.midX, y: before.minY + 100))
        defer {
            let after = desk.frame
            let back = CGPoint(x: after.minX + (at.x - before.minX) / before.width * after.width, y: after.minY + (at.y - before.minY) / before.height * after.height)
            hands?.run { [self] in hands?.move(back) }
        }
        return try desk.resize(size, asked.density)
    }

    func picture() -> CVPixelBuffer? { desk?.picture() }

    // MARK: Its windows

    /// nil while the app is too busy to answer.
    private func windows() -> [AXUIElement]? {
        var windows: CFTypeRef?
        let answer = AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windows)
        return answer == .cannotComplete ? nil : windows as? [AXUIElement] ?? []
    }

    /// Fills the display with these windows. One with a fixed size goes to the middle. A
    /// dialog or a list of suggestions stays where the app puts it, when that is here.
    private func arrange(_ windows: [AXUIElement]) {
        guard let desk else { return }
        let room = desk.room, height = room.minY - desk.frame.minY
        hands?.run { [self] in menuBar = height }
        for window in windows {
            let fills = attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
            guard fills || !room.contains(place(of: window)) else { continue }
            move(window, to: room.origin)
            if fills {
                var size = room.size
                AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
            }
            let left = place(of: window)
            let spare = CGSize(width: room.width - left.width, height: room.height - left.height)
            if spare.width > 1 || spare.height > 1 {
                move(window, to: CGPoint(x: room.minX + max(0, spare.width / 2).rounded(), y: room.minY + max(0, spare.height / 2).rounded()))
            }
            measure(window)
        }
    }

    /// The display grows for a window that is larger, as its rest would be out of reach.
    private func measure(_ window: AXUIElement) {
        guard let desk else { return }
        let room = desk.room, size = place(of: window).size, before = needs[window] ?? .zero
        let need = CGSize(width: size.width > room.width + 1 ? size.width : before.width,
                          height: size.height > room.height + 1 ? size.height + room.minY - desk.frame.minY : before.height)
        guard need != before else { return }
        needs[window] = need
        fitting.async { self.refit() }
    }

    private func attribute(_ window: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, name as CFString, &value) == .success ? value : nil
    }

    private func place(of window: AXUIElement) -> CGRect {
        var frame = CGRect.null
        if let value = attribute(window, kAXPositionAttribute) { AXValueGetValue(value as! AXValue, .cgPoint, &frame.origin) }
        if let value = attribute(window, kAXSizeAttribute) { AXValueGetValue(value as! AXValue, .cgSize, &frame.size) }
        return frame
    }

    private func move(_ window: AXUIElement, to: CGPoint) {
        var corner = to
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &corner)!)
    }

    private func follow() {
        // An app that hangs must not hold us up for long.
        AXUIElementSetMessagingTimeout(element, 1)
        let callback: AXObserverCallback = { _, window, name, me in
            let me = Unmanaged<MacApp>.fromOpaque(me!).takeUnretainedValue(), place = me.place(of: window)
            if name as String == kAXSheetCreatedNotification { return me.needs[window] = .zero }
            // One from the Dock comes back on the display that it was on.
            let new = name as String == kAXWindowCreatedNotification
            guard new || me.desk?.frame.contains(CGPoint(x: place.midX, y: place.midY)) == false else { return }
            me.arrange([window])
            // On macOS 27, one that still opens takes its own size again afterwards.
            if new { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { me.arrange([window]) } }
        }
        if AXObserverCreate(app.processIdentifier, callback, &observer) == .success, let observer {
            for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXSheetCreatedNotification] {
                AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        _ = raise(element)
        arrange(windows() ?? [])
        // An app that starts slowly has no windows to watch yet, and none tells us when its last one closes.
        watch = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [self] _ in
            if app.isTerminated { return gone("") }
            if screenIsLocked() { return gone(screenIsLockedNote) }
            guard let windows = windows() else { return }
            let left = needs.filter { !place(of: $0.key).isNull }
            if left.count != needs.count {
                needs = left
                fitting.async { self.refit() }
            }
            // One for saving grows when the person wants to see the folders.
            for sheet in needs.keys where attribute(sheet, kAXRoleAttribute) as? String == kAXSheetRole { measure(sheet) }
            if !windows.isEmpty {
                if !hadWindows { arrange(windows) }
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

    /// Keys and the menu bar belong to the app in front, so this puts the one there that the
    /// person sees. That is ours, or one that ours opened on its display, such as the browser
    /// for a link, or the one of a dialog there. Returns nil when another one would get the keys.
    private func front() -> AXUIElement? {
        if app.isActive { return element }
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        let seen = onScreen.lazy.compactMap { [desk] window -> NSRunningApplication? in
            guard let layer = window[kCGWindowLayer] as? Int, let frame = CGRect(dictionaryRepresentation: window[kCGWindowBounds] as! CFDictionary),
                  desk?.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) == true,
                  let owner = NSRunningApplication(processIdentifier: window[kCGWindowOwnerPID] as! pid_t) else { return nil }
            // 24 and 25 are the menu bar and its icons.
            return layer == 0 && owner.activationPolicy == .regular || owner.isActive && ![24, 25].contains(layer) ? owner : nil
        }.first ?? app
        if seen == app { return raise(element) ? element : nil }
        guard let url = seen.bundleURL, Self.controls(url) else { return nil }
        let other = AXUIElementCreateApplication(seen.processIdentifier)
        AXUIElementSetMessagingTimeout(other, 1)
        return seen.isActive || raise(other) ? other : nil
    }

    /// The app comes to the front a moment later, and until then another one gets the keys.
    private func raise(_ app: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let deadline = now() + NSEC_PER_SEC / 2
        while attribute(app, kAXFrontmostAttribute) as? Bool != true {
            if now() > deadline { return false }
            usleep(5000)
        }
        // Until then, macOS 27 still opens the menus of the one before.
        usleep(150_000)
        return true
    }

    /// Closes its windows. One with something to save asks, and then stays with its
    /// question until the person answers.
    func close() -> Bool {
        DispatchQueue.main.async { [self] in
            _ = raise(element)
            for window in windows() ?? [] {
                if let button = attribute(window, kAXCloseButtonAttribute) { AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) }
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
                if !down || front() != nil { hands.key(usage, modifiers, down: down) }
            }
        }
        let (x, y) = (try fields.fraction(), try fields.fraction())
        let frame = desk.frame
        let at = CGPoint(x: frame.minX + x * (frame.width - 1), y: frame.minY + y * (frame.height - 1))
        switch type {
        case .motion: hands.run { hands.move(at) }
        case .button:
            let (button, down) = (try fields.next(UInt8.self), try fields.next(UInt8.self) != 0)
            hands.run { [self] in
                // Elsewhere a click brings its app to the front by itself.
                let within = CGPoint(x: at.x - frame.minX, y: at.y - frame.minY)
                if down, within.y < max(menuBar, 24) {
                    guard let app = front() else { return }
                    if chosen, button == 0, within.y < menuBar { openMenu(of: app, within) }
                }
                hands.press(button, down: down, at)
            }
        case .scroll:
            let by = CGVector(dx: try fields.distance() * frame.width, dy: try fields.distance() * frame.height)
            let phase = try fields.next(UInt8.self)
            hands.run { hands.scroll(by, phase: phase, at) }
        default: break // a Mac has no touch screen
        }
    }

    /// This Mac lets us control only the apps that a person chose. The menu bar isn't one of
    /// them, so macOS keeps our clicks from it, and the app has to open the menu itself.
    private let chosen = !CGPreflightPostEventAccess()

    private func openMenu(of app: AXUIElement, _ at: CGPoint) {
        guard let bar = attribute(app, kAXMenuBarAttribute).map({ $0 as! AXUIElement }) else { return }
        let area = place(of: bar), x = area.minX + at.x
        guard at.y < area.height, let menu = (attribute(bar, kAXChildrenAttribute) as? [AXUIElement])?.first(where: {
            let title = place(of: $0)
            return title.minX <= x && x < title.maxX
        }) else { return }
        // The app answers only when the menu closes again.
        AXUIElementSetMessagingTimeout(menu, 0.1)
        AXUIElementPerformAction(menu, kAXPressAction as CFString)
    }

    func type(_ text: Data) {
        hands?.run { [self] in
            if front() != nil { hands?.type(String(decoding: text, as: UTF8.self)) }
        }
    }

    func press(_: String) {}
    func release() { hands?.finish() }

    /// The hash of the text that the VM's clipboard holds. A clipboard of its own, as the
    /// windows of all apps share it. It lasts until the logout, and the text may be a password.
    private let last = NSPasteboard(name: NSPasteboard.Name("org.omacvm.mac-windows"))

    /// Comes each time a window gets the keyboard. The same text again would replace a
    /// picture or a file that the person copied on the Mac.
    func copy(_ text: Data) {
        let text = String(decoding: text, as: UTF8.self)
        guard last.string(forType: .string) != hash(text) else { return }
        gave(text)
        put(text, on: .general)
    }

    func gave(_ text: String) { put(hash(text), on: last) }

    private func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).description }

    private func put(_ text: String, on board: NSPasteboard) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    /// Not a password, as Omarchy keeps what it gets in a history.
    func clipboard() -> String? {
        let board = NSPasteboard.general
        return board.types?.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) == true ? nil : board.string(forType: .string)
    }

    func screenshot() throws -> Data {
        guard let picture = picture() else { throw WireError("there is no picture yet") }
        let image = CIImage(cvPixelBuffer: picture)
        guard let png = CIContext().pngRepresentation(of: image, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) else { throw WireError("the picture did not turn into a PNG") }
        return png
    }
}
