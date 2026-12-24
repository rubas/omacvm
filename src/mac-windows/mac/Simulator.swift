// An iOS Simulator as a source: its screen comes straight from CoreSimulator's
// framebuffer, and input goes in as its own HID messages. So it needs no window
// on the Mac, no Screen Recording and no Accessibility, and works over ssh.
//
// The layout of the Indigo touch message is adapted from idb (Meta Platforms,
// MIT) and OpenDeviceHub (Samuel Abada, MIT); see THIRD_PARTY_NOTICES.md.
import CoreVideo
import Foundation
import IOSurface

final class Simulator {
    static let developerDir: String = {
        let path = (try? run("/usr/bin/xcode-select", ["-p"])).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        return path ?? "/Applications/Xcode.app/Contents/Developer"
    }()
    /// Set in a simulator that this helper started, which it also shuts down.
    private static let ours = "OMACVM"

    let udid: String
    let name: String
    let scale: Double
    let size: CGSize
    private let device: MWSimDevice
    private let descriptor: MWSimDescriptor
    private let queue = DispatchQueue(label: "mac-windows.screen", qos: .userInteractive)
    private let lock = NSLock()
    private var surface: IOSurfaceRef?
    let input: SimulatorInput

    /// Starts the device when it does not run yet.
    init(udid: String) throws {
        let device = try Self.device(udid)
        let started = try Self.start(device)
        var input = try SimulatorInput(device)
        if input.lost, started {
            // Nobody has an app open in there yet, so its input can start anew.
            try input.letGo(device)
            try simctl("spawn", udid, "launchctl", "kickstart", "-k", "user/foreground/com.apple.backboardd")
            input = try SimulatorInput(device)
        }
        self.input = input
        let type = device.deviceType.map { unsafeBitCast($0 as AnyObject, to: MWSimDeviceType.self) }
        guard let io = device.io, let descriptor = Self.screen(of: io) else { throw WireError("the simulator \(udid) has no screen") }
        (self.udid, self.device, self.descriptor) = (udid, device, descriptor)
        name = device.name ?? "Simulator"
        scale = Double(type?.mainScreenScale ?? 3)
        size = descriptor.displaySize
        input.points = CGSize(width: size.width / scale, height: size.height / scale)
        surface = Self.surface(descriptor.framebufferSurface)
    }

    func start(changed: @escaping () -> Void, gone: @escaping () -> Void) {
        DispatchQueue.global().async { [device] in
            while device.stateString == "Booted" { sleep(1) }
            gone()
        }
        descriptor.registerScreenCallbacks(with: UUID(), callbackQueue: queue, frameCallback: changed, surfacesChangedCallback: { [weak self] screen, _ in
            guard let self else { return }
            lock.withLock { self.surface = Self.surface(screen) }
            changed()
        }, propertiesChangedCallback: { _ in })
    }

    func picture() -> CVPixelBuffer? {
        guard let surface = lock.withLock({ surface }) else { return nil }
        var buffer: Unmanaged<CVPixelBuffer>?
        CVPixelBufferCreateWithIOSurface(nil, surface, nil, &buffer)
        return buffer?.takeRetainedValue()
    }

    /// The radius of the screen's corners as a part of its width, read off the
    /// picture that CoreSimulator cuts to the shape of the device.
    var corner: Double {
        guard let masked = Self.surface(descriptor.maskedFramebufferSurface), IOSurfaceGetBytesPerElement(masked) == 4 else { return 0 }
        IOSurfaceLock(masked, .readOnly, nil)
        defer { IOSurfaceUnlock(masked, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(masked)
        let row = IOSurfaceGetBytesPerRow(masked)
        // On the diagonal, a round corner starts at 0.293 of its radius.
        for i in 0..<IOSurfaceGetWidth(masked) / 4 where base.load(fromByteOffset: i * row + i * 4 + 3, as: UInt8.self) > 127 {
            return Double(i) / 0.293 / size.width
        }
        return 0
    }

    /// How its screen is turned now, in quarter turns to the right.
    var quarters: UInt32 {
        // UIInterfaceOrientation, and 0 before the first turn.
        [2: 2, 3: 1, 4: 3][Self.properties(of: descriptor)?.uiOrientation ?? 0] ?? 0
    }

    /// While Xcode 27's Device Hub is open, simctl reports success and changes
    /// nothing. devicectl works then, but older versions of Xcode lack it.
    /// Returns whether the text is there, as one that still starts takes none.
    @discardableResult
    func copy(_ text: Data) -> Bool {
        let there = { [self] in clipboard() == String(decoding: text, as: UTF8.self) }
        feed(text, to: "/usr/bin/xcrun", "simctl", "pbcopy", udid)
        if there() { return true }
        feed(text, to: "/usr/bin/xcrun", "devicectl", "device", "pasteboard", "copy", "--quiet", "--device", udid)
        return there()
    }

    func clipboard() -> String? { (try? simctl("pbpaste", udid)).map { String(decoding: $0, as: UTF8.self) } }

    /// Every pixel of the screen, turned as the person sees it. simctl leaves out
    /// the camera, which our own picture has.
    func screenshot() throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("omacvm-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try simctl("io", udid, "screenshot", "--type=png", file.path)
        return try Data(contentsOf: file)
    }

    /// Turns the device, in quarter turns to the right from upright. Its own
    /// framebuffer stays upright. The layout of the message is from idb.
    func turn(_ quarters: UInt32) {
        let port = device.lookup("PurpleWorkspacePort", error: nil)
        guard port != 0 else { return note("the simulator can't be turned yet") }
        var message = [UInt32](repeating: 0, count: 28)
        message[0] = UInt32(MACH_MSG_TYPE_COPY_SEND)
        message[1] = 108 // bytes
        message[2] = port
        message[5] = 0x7B // a GSEvent
        message[6] = 50 | 0x20000 // the device was turned, says the host
        message[18] = 4 // bytes that follow
        message[19] = [1, 4, 2, 3][Int(quarters)] // UIDeviceOrientation
        let sent = message.withUnsafeMutableBytes {
            mach_msg($0.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self), MACH_SEND_MSG | MACH_SEND_TIMEOUT, 108, 0, 0, 1000, 0)
        }
        if sent != KERN_SUCCESS { note("could not turn the simulator: \(String(cString: mach_error_string(sent)))") }
    }

    // MARK: Finding devices

    private static func device(_ udid: String) throws -> MWSimDevice {
        guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
              let contextClass = NSClassFromString("SimServiceContext") else { throw WireError("Xcode is missing on this Mac, or its simulator support is not installed.") }
        let shared = unsafeBitCast(contextClass as AnyObject, to: MWSimServiceContextClass.self)
        let context = unsafeBitCast(try shared.sharedServiceContext(forDeveloperDir: developerDir) as AnyObject, to: MWSimServiceContext.self)
        let set = unsafeBitCast(try context.defaultDeviceSet() as AnyObject, to: MWSimDeviceSet.self)
        for element in set.devices ?? [] {
            let device = unsafeBitCast(element as AnyObject, to: MWSimDevice.self)
            if device.udid?.uuidString == udid { return device }
        }
        throw WireError("Could not find simulator \(udid) on this Mac.")
    }

    /// The first screen of the device itself, not a port for an external display.
    /// An iPhone that folds has two, and this is the outer one.
    private static func screen(of io: Any) -> MWSimDescriptor? {
        (unsafeBitCast(io as AnyObject, to: MWSimDeviceIO.self).ioPorts ?? []).compactMap { element -> MWSimDescriptor? in
            let port = unsafeBitCast(element as AnyObject, to: MWSimDeviceIOPort.self)
            guard let object = port.descriptor as AnyObject?, let wanted = NSProtocolFromString("SimScreen"), object.conforms(to: wanted) else { return nil }
            let descriptor = unsafeBitCast(object, to: MWSimDescriptor.self)
            guard let state = descriptor.state as AnyObject?, state.responds(to: NSSelectorFromString("displayClass")) else { return nil }
            return unsafeBitCast(state, to: MWSimDisplayState.self).displayClass == 0 ? descriptor : nil
        }.min { (properties(of: $0)?.screenID ?? .max) < (properties(of: $1)?.screenID ?? .max) }
    }

    private static func properties(of descriptor: MWSimDescriptor) -> MWSimScreenProperties? {
        (descriptor.screenProperties as AnyObject?).map { unsafeBitCast($0, to: MWSimScreenProperties.self) }
    }

    private static func surface(_ value: Any?) -> IOSurfaceRef? {
        guard let value, CFGetTypeID(value as AnyObject) == IOSurfaceGetTypeID() else { return nil }
        return unsafeBitCast(value as AnyObject, to: IOSurfaceRef.self)
    }

    /// Boots a device and marks it as ours. One that runs already stays whose it is,
    /// and returns false.
    private static func start(_ device: MWSimDevice) throws -> Bool {
        guard let udid = device.udid?.uuidString else { throw WireError("the simulator is gone") }
        for _ in 0..<60 where device.stateString == "Shutting Down" { usleep(500_000) }
        if device.stateString == "Booted" { return false }
        note("Starting \(device.name ?? "the simulator")…")
        try simctl("boot", udid, setting: ["SIMCTL_CHILD_" + ours: "1"])
        for _ in 0..<120 where device.stateString != "Booted" { usleep(500_000) }
        guard device.stateString == "Booted" else { throw WireError("\(device.name ?? "The simulator") did not start in time.") }
        return true
    }

    /// Shuts a device down that this helper started, once nobody has streamed it
    /// for so long.
    static func leave(_ udid: String, after seconds: Double) throws {
        // The connection ends now, and this goes on.
        setsid()
        for fd in Int32(0)...2 { close(fd); _ = open("/dev/null", O_RDWR) }
        let end = Date(timeIntervalSinceNow: seconds)
        repeat {
            if watched(udid) { return }
            if end > .now { sleep(5) }
        } while end > .now
        guard try device(udid).stateString == "Booted", (try? simctl("getenv", udid, ours)).map({ $0.first == 0x31 }) == true, !watched(udid) else { return }
        try simctl("shutdown", udid)
    }

    private static func watched(_ udid: String) -> Bool {
        guard let all = try? run("/bin/ps", ["-axww", "-o", "args="]) else { return true }
        return String(decoding: all, as: UTF8.self).contains("omacvm-mac-window simulator \(udid)")
    }

    // MARK: The list for the VM

    struct Listed: Codable {
        var udid: String? // none: a type that has no simulator yet
        let name: String
        let type: String
        let system: String // such as iOS 27.3
        let booted: Bool
        let width: Int
        let height: Int
        let scale: Double
    }

    /// The simulators of the Mac, then the types that it has none of. Newest first,
    /// as Xcode sorts its types.
    static func list() throws -> [Listed] {
        struct Kind: Decodable { let name: String; let identifier: String; let productFamily: String; let bundlePath: String }
        struct Runtime: Decodable { let name: String; let identifier: String; let version: String; let isAvailable: Bool; let supportedDeviceTypes: [Kind] }
        struct Device: Decodable { let udid: String; let name: String; let state: String; let isAvailable: Bool; let deviceTypeIdentifier: String? }
        struct All: Decodable { let devicetypes: [Kind]; let runtimes: [Runtime]; let devices: [String: [Device]] }
        let all = try JSONDecoder().decode(All.self, from: simctl("list", "-j"))
        // An Apple TV and a Vision Pro have no touch screen.
        let families = ["iPhone", "iPad", "Apple Watch"]
        let kinds = Dictionary(all.devicetypes.map { ($0.identifier, $0) }) { a, _ in a }
        let order = Dictionary(all.devicetypes.enumerated().map { ($1.identifier, (families.firstIndex(of: $1.productFamily) ?? 9) * 1000 + $0) }) { a, _ in a }
        let runtimes = all.runtimes.filter(\.isAvailable).sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }

        func listed(_ kind: Kind, _ runtime: Runtime, _ device: Device?) -> Listed? {
            guard families.contains(kind.productFamily),
                  let plist = NSDictionary(contentsOfFile: kind.bundlePath + "/Contents/Resources/capabilities.plist"),
                  let screen = plist.value(forKeyPath: "capabilities.ScreenDimensionsCapability") as? [String: Any],
                  let width = screen["main-screen-width"] as? Int, let height = screen["main-screen-height"] as? Int,
                  let scale = screen["main-screen-scale"] as? Double else { return nil }
            return Listed(udid: device?.udid, name: device?.name ?? kind.name, type: kind.name, system: runtime.name, booted: device?.state == "Booted",
                          width: width, height: height, scale: scale)
        }
        var found: [(at: Int, Listed)] = []
        var named = Set<String>()
        for runtime in runtimes {
            for device in all.devices[runtime.identifier] ?? [] where device.isAvailable {
                guard let id = device.deviceTypeIdentifier, let kind = kinds[id], let one = listed(kind, runtime, device) else { continue }
                named.insert(device.name)
                // Xcode's own simulators are named as their type.
                found.append((order[id]! + (device.name == kind.name ? 0 : 100_000), one))
            }
        }
        for runtime in runtimes {
            for kind in runtime.supportedDeviceTypes where named.insert(kind.name).inserted {
                if let one = listed(kind, runtime, nil) { found.append(((order[kind.identifier] ?? 9000) + 200_000, one)) }
            }
        }
        return found.sorted { $0.at < $1.at }.map(\.1)
    }

    static func create(_ type: String) throws -> String {
        String(decoding: try simctl("create", type, type), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@discardableResult
private func simctl(_ arguments: String..., setting: [String: String] = [:]) throws -> Data {
    try run("/usr/bin/xcrun", ["simctl"] + arguments, setting: setting)
}

extension Simulator {
    final class Stream: Source {
        private let simulator: Simulator
        private let device: SimulatorInput
        private var reshaped: () -> Void = {}, gone: (String) -> Void = { _ in }
        private var kept: String?, typed = 0, held: Data? // the VM's clipboard. All on the device's queue
        private(set) var hello: Hello
        let title: String

        init(_ simulator: Simulator) {
            self.simulator = simulator
            device = simulator.input
            title = simulator.name
            device.turn = simulator.quarters
            hello = Hello(width: UInt32(simulator.size.width), height: UInt32(simulator.size.height), scale: Float32(simulator.scale),
                          corner: Float32(simulator.corner), touch: 1, turn: device.turn)
        }

        func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void, gone: @escaping (String) -> Void) {
            (self.reshaped, self.gone) = (reshaped, gone)
            simulator.start(changed: changed, gone: { [title] in gone("\(title) was shut down on the Mac.") })
        }

        func picture() -> CVPixelBuffer? { simulator.picture() }
        func screenshot() throws -> Data { try simulator.screenshot() }

        func input(_ type: FromGuest, _ fields: inout Fields) throws {
            if device.lost, type != .modifiers {
                return gone("\(title) ignores input because Xcode's Device Hub has it open on the Mac. Shut it down in Device Hub and try again.")
            }
            switch type {
            case .touch:
                let (x, y) = (try fields.fraction(), try fields.fraction())
                let phase = try fields.next(UInt8.self)
                if phase == 0 { device.after { [self] in putBack() } }
                let two = try fields.next(UInt8.self) == 2
                let second = two ? CGPoint(x: try fields.fraction(), y: try fields.fraction()) : nil
                device.touch(x: x, y: y, second: second, phase: phase)
            case .scroll:
                device.scroll(x: try fields.fraction(), y: try fields.fraction(), dx: try fields.distance(), dy: try fields.distance(),
                              phase: try fields.next(UInt8.self))
            case .key:
                let (usage, modifiers, down) = (try fields.next(UInt32.self), try fields.next(UInt8.self), try fields.next(UInt8.self) != 0)
                if modifiers & 8 != 0 { device.after { [self] in putBack() } }
                device.key(usage: usage, modifiers: modifiers, down: down)
            case .modifiers: device.release(to: try fields.next(UInt8.self))
            default: break // a phone has no pointer
            }
        }

        func fit(_: CGSize, scale _: Double) {} // a phone keeps its shape

        func close() -> Bool { true }

        func press(_ action: String) {
            guard let turns: UInt32 = ["left": 3, "right": 1][action] else { return device.press(action) }
            hello.turn = (hello.turn + turns) % 4
            device.after { [self] in device.turn = hello.turn }
            simulator.turn(hello.turn)
            reshaped()
        }

        /// Paste is the only way in for a character without a key. What was in the
        /// clipboard comes back once the person stops typing such characters, or before
        /// they copy, cut or paste.
        func type(_ text: Data) {
            device.after { [self] in
                if kept == nil { kept = simulator.clipboard() ?? "" }
                simulator.copy(text)
                device.paste()
                typed += 1
                device.after(1) { [self, typed] in if typed == self.typed { putBack() } }
            }
        }

        private func putBack() {
            guard let kept else { return }
            simulator.copy(Data(kept.utf8))
            self.kept = nil
        }

        /// Comes each time the window gets the keyboard. The same text again would replace a
        /// picture that the person copied in the simulator.
        func copy(_ text: Data) {
            device.after { [self] in
                guard held != text else { return }
                kept = nil
                held = simulator.copy(text) ? text : nil
            }
        }

        func gave(_ text: String) { device.after { [self] in held = Data(text.utf8) } }

        func clipboard() -> String? { device.now { kept } ?? simulator.clipboard() }
    }
}

/// Touches, keys and buttons for one device.
final class SimulatorInput {
    private typealias Mouse = @convention(c) (UnsafeMutablePointer<CGPoint>, UnsafeMutablePointer<CGPoint>?, UInt32, UInt, CGSize, UInt32) -> UnsafeMutableRawPointer?
    private typealias Keyboard = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias Button = @convention(c) (Int32, Int32, Int32) -> UnsafeMutableRawPointer?

    private static let touchTarget: UInt32 = 0x32
    private static let buttonTarget: Int32 = 0x33

    private let client: MWSimHIDClient
    private let mouse: Mouse
    private let keyboard: Keyboard
    private let button: Button
    var points = CGSize(width: 1, height: 1) // of the screen
    private let queue = DispatchQueue(label: "mac-windows.input", qos: .userInteractive)
    private let sending = DispatchGroup()
    private var refused = false // a message since `keep` looked, on the queue
    /// The simulator ignores us, until it starts anew.
    private(set) var lost = false
    /// Quarter turns to the right that the person sees it with. Changes in `after`.
    var turn: UInt32 = 0
    private var held: UInt8 = 0
    private var edge: UInt32 = 0
    private lazy var drag = ScrollDrag(points: points, queue: queue) { [unowned self] point, down in touch(point, nil, down: down, edge: 0) }

    init(_ device: MWSimDevice) throws {
        // Xcode 27 moved SimulatorKit out of the developer folder.
        let xcode = URL(fileURLWithPath: Simulator.developerDir)
        let paths = [xcode.deletingLastPathComponent().path + "/SharedFrameworks", xcode.path + "/Library/PrivateFrameworks"]
        guard let kit = paths.lazy.compactMap({ dlopen($0 + "/SimulatorKit.framework/SimulatorKit", RTLD_NOW) }).first,
              let mouse = dlsym(kit, "IndigoHIDMessageForMouseNSEvent"),
              let keyboard = dlsym(kit, "IndigoHIDMessageForKeyboardArbitrary"),
              let button = dlsym(kit, "IndigoHIDMessageForButton"),
              let kind = dlsym(kit, "IndigoHIDGetKeyboardType"),
              let made = Self.makeClient(device) else { throw WireError("This Xcode version is not compatible with OmacVM's simulator input.") }
        self.mouse = unsafeBitCast(mouse, to: Mouse.self)
        self.keyboard = unsafeBitCast(keyboard, to: Keyboard.self)
        self.button = unsafeBitCast(button, to: Button.self)
        client = made
        typealias Kind = @convention(c) () -> UInt8
        try? device.setHardwareKeyboardEnabled(true, keyboardType: unsafeBitCast(kind, to: Kind.self)())
        lost = !keep(device)
    }

    private static let theirs = "com.apple.coredevice.dtuhidd.active", kept = "org.omacvm.mac-windows.input"

    /// Xcode's Device Hub has an input service of its own. Once that starts, the
    /// simulator cuts off ours unless it has used them, and iOS 27.3 never brings them
    /// back. So each gets an event that does nothing. Returns whether that was in time.
    private func keep(_ device: MWSimDevice) -> Bool {
        func state(_ name: String) -> UInt64 {
            var state: UInt64 = 0
            try? device.darwinNotificationGetState(&state, name: name)
            return state
        }
        if state(Self.kept) == 1 { return true }
        for _ in 0..<100 {
            refused = false
            touch(CGPoint(x: 0.5, y: 0.5), nil, down: false, edge: 0)
            send(keyboard(0xE1, 2))
            send(button(0, 2, Self.buttonTarget))
            sending.wait()
            guard refused else { break }
            usleep(100_000) // it still starts
        }
        guard state(Self.theirs) == 0 else { return false }
        if refused { note("The simulator took no input yet.") } else { try? device.darwinNotificationSetState(1, name: Self.kept) }
        return true
    }

    /// Makes a simulator whose input starts anew ignore that service.
    func letGo(_ device: MWSimDevice) throws { try device.darwinNotificationSetState(0, name: Self.theirs) }

    private static func makeClient(_ device: MWSimDevice) -> MWSimHIDClient? {
        guard let type = NSClassFromString("SimulatorKit.SimDeviceLegacyHIDClient") else { return nil }
        // Swift can't call an initializer that it does not know, so the runtime does.
        let make = NSSelectorFromString("initWithDevice:error:")
        guard let alloc = class_getClassMethod(type, NSSelectorFromString("alloc")), let start = class_getInstanceMethod(type, make) else { return nil }
        typealias Alloc = @convention(c) (AnyObject, Selector) -> Unmanaged<AnyObject>?
        typealias Start = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject, UnsafeMutablePointer<Unmanaged<NSError>?>?) -> Unmanaged<AnyObject>?
        guard let raw = unsafeBitCast(method_getImplementation(alloc), to: Alloc.self)(type as AnyObject, NSSelectorFromString("alloc")),
              let ready = unsafeBitCast(method_getImplementation(start), to: Start.self)(raw, make, device as AnyObject, nil) else { return nil }
        return unsafeBitCast(ready.takeRetainedValue(), to: MWSimHIDClient.self)
    }

    // MARK: From the VM

    func touch(x: Double, y: Double, second: CGPoint?, phase: UInt8) {
        queue.async { [self] in
            drag.end()
            // A finger that comes from below the screen is the swipe to the Home
            // Screen. The pointer can't start there, so the home bar counts.
            if phase == 0 {
                let (below, side): (Double, UInt32) = [(y, 3), (x, 4), (1 - y, 2), (1 - x, 1)][Int(turn)]
                edge = second == nil && below > 0.975 ? side : 0
            }
            touch(CGPoint(x: x, y: y), second, down: phase != 2, edge: edge)
        }
    }

    func scroll(x: Double, y: Double, dx: Double, dy: Double, phase: UInt8) {
        queue.async { self.drag.scroll(at: CGPoint(x: x, y: y), by: CGVector(dx: dx, dy: dy), phase: phase) }
    }

    /// Bits of `modifiers`: shift, control, option, command.
    func key(usage: UInt32, modifiers: UInt8, down: Bool) {
        guard (0x04...0x73).contains(usage) else { return }
        queue.async { [self] in
            if down { hold(modifiers) }
            send(keyboard(usage, down ? 1 : 2))
        }
    }

    func release(to modifiers: UInt8) { queue.async { self.hold(modifiers) } }

    /// Presses Cmd+V and leaves the app the time to read the clipboard, as the
    /// next character replaces it. Call it from `after`.
    func paste() {
        hold(8)
        send(keyboard(0x19, 1))
        send(keyboard(0x19, 2))
        hold(0)
        usleep(120_000)
    }

    func press(_ action: String) {
        guard let source: Int32 = ["home": 0, "lock": 1][action] else { return }
        queue.async { [self] in
            send(button(source, 1, Self.buttonTarget))
            queue.asyncAfter(deadline: .now() + 0.08) { [self] in send(button(source, 2, Self.buttonTarget)) }
        }
    }

    /// Runs after the input so far.
    func after(_ seconds: Double = 0, _ run: @escaping () -> Void) {
        if seconds == 0 { queue.async(execute: run) } else { queue.asyncAfter(deadline: .now() + seconds, execute: run) }
    }

    func now<T>(_ get: () -> T) -> T { queue.sync(execute: get) }

    // MARK: To the device

    private func hold(_ modifiers: UInt8) {
        for (bit, usage) in [(UInt8(1), UInt32(0xE1)), (2, 0xE0), (4, 0xE2), (8, 0xE3)] where (held ^ modifiers) & bit != 0 {
            send(keyboard(usage, modifiers & bit != 0 ? 1 : 2))
        }
        held = modifiers
    }

    private func send(_ message: UnsafeMutableRawPointer?) {
        guard let message else { return }
        sending.enter()
        client.send(withMessage: message, freeWhenDone: true, completionQueue: queue) { [self] error in
            if error != nil { refused = true }
            sending.leave()
        }
    }

    private func touch(_ point: CGPoint, _ second: CGPoint?, down: Bool, edge: UInt32) {
        var first = point
        var other = second ?? .zero
        let made = second == nil
            ? mouse(&first, nil, Self.touchTarget, down ? 1 : 2, CGSize(width: 1, height: 1), edge)
            : mouse(&first, &other, Self.touchTarget, down ? 1 : 2, CGSize(width: 1, height: 1), edge)
        guard let made else { return }
        func put(_ point: CGPoint, _ offset: Int) {
            made.storeBytes(of: Double(point.x), toByteOffset: offset, as: Double.self)
            made.storeBytes(of: Double(point.y), toByteOffset: offset + 8, as: Double.self)
        }
        put(point, 0x3C)
        if let second {
            // The first finger is in there twice, and the device reads the copy.
            put(point, 0xDC)
            put(second, 0x17C)
            send(made)
            return
        }
        // SimulatorKit builds only messages with two fingers. One finger needs an
        // envelope of its own: a header, and the contact in it twice.
        guard let one = calloc(1, 320) else { free(made); return }
        one.storeBytes(of: 144, toByteOffset: 0x18, as: UInt32.self) // size of a contact's record
        one.storeBytes(of: 2, toByteOffset: 0x1C, as: UInt8.self) // a touch
        one.storeBytes(of: 11, toByteOffset: 0x20, as: UInt32.self) // from the digitizer
        one.storeBytes(of: mach_absolute_time(), toByteOffset: 0x24, as: UInt64.self)
        memcpy(one + 0x30, made + 0x30, 112)
        memcpy(one + 0xB0, one + 0x20, 144)
        one.storeBytes(of: 1, toByteOffset: 0xC0, as: UInt32.self)
        one.storeBytes(of: 2, toByteOffset: 0xC4, as: UInt32.self)
        free(made)
        send(one)
    }
}

/// iOS takes no scroll events from the simulator's keyboard and mouse client, so
/// a scroll is a finger that drags. It lifts when the scrolling ends, and iOS
/// adds its own momentum when the finger was still moving.
private final class ScrollDrag {
    /// iOS starts to scroll once a finger moved this many points.
    private static let slop = 10.0
    private static let wheelStep = 0.35 // of the rest, per tick
    private static let tick = 1.0 / 120
    /// Where a finger may be without touching the bars at the edges.
    private static let range = 0.07...0.92

    private let points: CGSize
    private let queue: DispatchQueue
    private let touch: (CGPoint, Bool) -> Void
    private var finger: CGPoint?
    private var wheel = CGVector.zero
    private var lastEvent: UInt64 = 0
    private var ticking = false

    init(points: CGSize, queue: DispatchQueue, touch: @escaping (CGPoint, Bool) -> Void) {
        (self.points, self.queue, self.touch) = (points, queue, touch)
    }

    func end() {
        if let finger { touch(finger, false) }
        finger = nil
        wheel = .zero
    }

    func scroll(at point: CGPoint, by delta: CGVector, phase: UInt8) {
        lastEvent = now()
        switch phase {
        case 1: end()
        case 2:
            wheel.dx += delta.dx
            wheel.dy += delta.dy
            wheelPoint = point
        default: move(from: point, by: delta)
        }
        watch()
    }

    private var wheelPoint = CGPoint.zero

    private func move(from point: CGPoint, by delta: CGVector) {
        guard delta.dx != 0 || delta.dy != 0 else { return }
        var at = finger ?? start(point, delta)
        at.x += delta.dx
        at.y += delta.dy
        if !Self.range.contains(at.x) || !Self.range.contains(at.y) {
            // The finger ran out of screen: it lifts and takes hold on the other side.
            touch(finger!, false)
            at = start(CGPoint(x: delta.dx > 0 ? 0.1 : delta.dx < 0 ? 0.9 : at.x, y: delta.dy > 0 ? 0.15 : delta.dy < 0 ? 0.85 : at.y), delta)
        }
        finger = at
        touch(at, true)
    }

    /// Puts the finger down and past the distance that iOS ignores, so that the
    /// first event already scrolls and a small scroll is never a tap.
    private func start(_ point: CGPoint, _ delta: CGVector) -> CGPoint {
        var at = CGPoint(x: min(max(point.x, 0.1), 0.9), y: min(max(point.y, 0.12), 0.88))
        touch(at, true)
        if abs(delta.dy) * points.height >= abs(delta.dx) * points.width {
            at.y += (delta.dy < 0 ? -Self.slop : Self.slop) / points.height
        } else {
            at.x += (delta.dx < 0 ? -Self.slop : Self.slop) / points.width
        }
        touch(at, true)
        finger = at
        return at
    }

    private func watch() {
        guard !ticking else { return }
        ticking = true
        queue.asyncAfter(deadline: .now() + Self.tick) { [self] in
            ticking = false
            if wheel != .zero {
                var step = CGVector(dx: wheel.dx * Self.wheelStep, dy: wheel.dy * Self.wheelStep)
                if abs(step.dx) * points.width < 0.5 && abs(step.dy) * points.height < 0.5 { step = wheel }
                wheel.dx -= step.dx
                wheel.dy -= step.dy
                move(from: wheelPoint, by: step)
                lastEvent = now()
            } else if finger != nil, now() - lastEvent > 150_000_000 {
                // A mouse wheel never says that it stopped.
                end()
            }
            if finger != nil || wheel != .zero { watch() }
        }
    }
}
