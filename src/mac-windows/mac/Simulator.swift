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
        let path = (try? shell("/usr/bin/xcode-select", "-p"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return path ?? "/Applications/Xcode.app/Contents/Developer"
    }()

    let udid: String
    let name: String
    let scale: Double
    let size: CGSize
    private let device: MWSimDevice
    private let descriptor: MWSimDescriptor
    private let queue = DispatchQueue(label: "mac-windows.screen", qos: .userInteractive)
    private let lock = NSLock()
    private var surface: IOSurfaceRef?

    /// Opens a device that is booted.
    init(udid: String) throws {
        let device = try Self.device(udid)
        guard device.stateString == "Booted" else { throw WireError("the simulator \(udid) is \(device.stateString ?? "gone")") }
        let type = device.deviceType.map { unsafeBitCast($0 as AnyObject, to: MWSimDeviceType.self) }
        guard let io = device.io, let descriptor = Self.screen(of: io) else { throw WireError("the simulator \(udid) has no screen") }
        (self.udid, self.device, self.descriptor) = (udid, device, descriptor)
        name = device.name ?? "Simulator"
        scale = Double(type?.mainScreenScale ?? 3)
        size = descriptor.displaySize
        surface = Self.surface(descriptor.framebufferSurface)
    }

    func start(changed: @escaping () -> Void) {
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

    func input() throws -> SimulatorInput { try SimulatorInput(device: device, points: CGSize(width: size.width / scale, height: size.height / scale)) }

    func copy(_ text: Data) { feed(text, to: "/usr/bin/xcrun", "simctl", "pbcopy", udid) }

    func clipboard() -> String? { try? shell("/usr/bin/xcrun", "simctl", "pbpaste", udid) }

    // MARK: Finding devices

    private static func device(_ udid: String) throws -> MWSimDevice {
        guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
              let contextClass = NSClassFromString("SimServiceContext") else { throw WireError("no Xcode on this Mac: CoreSimulator is missing") }
        let shared = unsafeBitCast(contextClass as AnyObject, to: MWSimServiceContextClass.self)
        let context = unsafeBitCast(try shared.sharedServiceContext(forDeveloperDir: developerDir) as AnyObject, to: MWSimServiceContext.self)
        let set = unsafeBitCast(try context.defaultDeviceSet() as AnyObject, to: MWSimDeviceSet.self)
        for element in set.devices ?? [] {
            let device = unsafeBitCast(element as AnyObject, to: MWSimDevice.self)
            if device.udid?.uuidString == udid { return device }
        }
        throw WireError("no simulator \(udid)")
    }

    /// The first screen of the device itself, not a port for an external display.
    private static func screen(of io: Any) -> MWSimDescriptor? {
        for element in unsafeBitCast(io as AnyObject, to: MWSimDeviceIO.self).ioPorts ?? [] {
            let port = unsafeBitCast(element as AnyObject, to: MWSimDeviceIOPort.self)
            guard let object = port.descriptor as AnyObject?, let wanted = NSProtocolFromString("SimScreen"), object.conforms(to: wanted) else { continue }
            let descriptor = unsafeBitCast(object, to: MWSimDescriptor.self)
            guard let state = descriptor.state as AnyObject?, state.responds(to: NSSelectorFromString("displayClass")) else { continue }
            if unsafeBitCast(state, to: MWSimDisplayState.self).displayClass == 0 { return descriptor }
        }
        return nil
    }

    private static func surface(_ value: Any?) -> IOSurfaceRef? {
        guard let value, CFGetTypeID(value as AnyObject) == IOSurfaceGetTypeID() else { return nil }
        return unsafeBitCast(value as AnyObject, to: IOSurfaceRef.self)
    }

    struct Listed: Codable {
        let udid: String
        let name: String
        let state: String
        let runtime: String
    }

    static func list() throws -> [Listed] {
        struct Entry: Codable { let udid: String; let name: String; let state: String }
        struct Output: Codable { let devices: [String: [Entry]] }
        let json = try shell("/usr/bin/xcrun", "simctl", "list", "devices", "available", "-j")
        return try JSONDecoder().decode(Output.self, from: Data(json.utf8)).devices.flatMap { runtime, list in
            list.map { Listed(udid: $0.udid, name: $0.name, state: $0.state, runtime: runtime.components(separatedBy: ".").last ?? runtime) }
        }.sorted { ($0.name, $0.udid) < ($1.name, $1.udid) }
    }

    /// The UDID of a booted device: the one with this name or UDID, else one of
    /// ours of this type. It makes ours when it is missing, so it never touches
    /// the simulators that Xcode or somebody else set up.
    static func boot(_ wanted: String) throws -> String {
        let all = try list()
        let ours = "OmacVM " + wanted
        var udid = all.first { $0.udid == wanted }?.udid ?? all.first { $0.name == ours }?.udid
        if udid == nil, !["iPhone", "iPad", "Apple Watch"].contains(where: wanted.hasPrefix) { udid = all.first { $0.name == wanted }?.udid }
        if udid == nil { udid = try shell("/usr/bin/xcrun", "simctl", "create", ours, wanted).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let udid else { throw WireError("no simulator \"\(wanted)\" on this Mac") }
        if all.first(where: { $0.udid == udid })?.state != "Booted" { try shell("/usr/bin/xcrun", "simctl", "bootstatus", udid, "-b") }
        return udid
    }
}

extension Simulator {
    final class Stream: Source {
        private let simulator: Simulator
        private let device: SimulatorInput
        let hello: Hello
        let title: String

        init(_ simulator: Simulator) throws {
            self.simulator = simulator
            device = try simulator.input()
            title = simulator.name
            hello = Hello(width: UInt32(simulator.size.width), height: UInt32(simulator.size.height), scale: Float32(simulator.scale),
                          corner: Float32(simulator.corner), touch: 1)
        }

        func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void) { simulator.start(changed: changed) }
        func picture() -> CVPixelBuffer? { simulator.picture() }

        func input(_ type: FromGuest, _ fields: inout Fields) throws {
            switch type {
            case .touch:
                let (x, y) = (try fields.fraction(), try fields.fraction())
                let phase = try fields.next(UInt8.self)
                let two = try fields.next(UInt8.self) == 2
                let second = two ? CGPoint(x: try fields.fraction(), y: try fields.fraction()) : nil
                device.touch(x: x, y: y, second: second, phase: phase)
            case .scroll:
                device.scroll(x: try fields.fraction(), y: try fields.fraction(), dx: try fields.distance(), dy: try fields.distance(),
                              phase: try fields.next(UInt8.self))
            case .key: device.key(usage: try fields.next(UInt32.self), modifiers: try fields.next(UInt8.self), down: try fields.next(UInt8.self) != 0)
            case .modifiers: device.release(to: try fields.next(UInt8.self))
            default: break // a phone has no pointer
            }
        }

        func fit(_: CGSize) {} // a phone keeps its shape
        func press(_ action: String) { device.press(action) }

        /// Paste is the only way in for a character without a key.
        func type(_ text: Data) {
            device.after { [self] in
                simulator.copy(text)
                device.paste()
            }
        }

        func copy(_ text: Data) { device.after { self.simulator.copy(text) } }
        func clipboard() -> String? { simulator.clipboard() }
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
    private let points: CGSize
    private let queue = DispatchQueue(label: "mac-windows.input", qos: .userInteractive)
    private var held: UInt8 = 0
    private var edge: UInt32 = 0
    private lazy var drag = ScrollDrag(points: points, queue: queue) { [unowned self] point, down in touch(point, nil, down: down, edge: 0) }

    init(device: MWSimDevice, points: CGSize) throws {
        self.points = points
        // Xcode 27 moved SimulatorKit out of the developer folder.
        let xcode = URL(fileURLWithPath: Simulator.developerDir)
        let paths = [xcode.deletingLastPathComponent().path + "/SharedFrameworks", xcode.path + "/Library/PrivateFrameworks"]
        guard let kit = paths.lazy.compactMap({ dlopen($0 + "/SimulatorKit.framework/SimulatorKit", RTLD_NOW) }).first,
              let mouse = dlsym(kit, "IndigoHIDMessageForMouseNSEvent"),
              let keyboard = dlsym(kit, "IndigoHIDMessageForKeyboardArbitrary"),
              let button = dlsym(kit, "IndigoHIDMessageForButton"),
              let kind = dlsym(kit, "IndigoHIDGetKeyboardType"),
              let made = Self.makeClient(device) else { throw WireError("this Xcode's SimulatorKit takes no input from us") }
        self.mouse = unsafeBitCast(mouse, to: Mouse.self)
        self.keyboard = unsafeBitCast(keyboard, to: Keyboard.self)
        self.button = unsafeBitCast(button, to: Button.self)
        client = made
        typealias Kind = @convention(c) () -> UInt8
        try? device.setHardwareKeyboardEnabled(true, keyboardType: unsafeBitCast(kind, to: Kind.self)())
    }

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
            if phase == 0 { edge = second == nil && y > 0.975 ? 3 : 0 }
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
        hold(UInt8(8))
        send(keyboard(0x19, 1))
        send(keyboard(0x19, 2))
        hold(UInt8(0))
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
    func after(_ delay: Double = 0, _ run: @escaping () -> Void) { queue.asyncAfter(deadline: .now() + delay, execute: run) }

    // MARK: To the device

    private func hold(_ modifiers: UInt8) {
        for (bit, usage) in [(UInt8(1), UInt32(0xE1)), (2, 0xE0), (4, 0xE2), (8, 0xE3)] where (held ^ modifiers) & bit != 0 {
            send(keyboard(usage, modifiers & bit != 0 ? 1 : 2))
        }
        held = modifiers
    }

    private func send(_ message: UnsafeMutableRawPointer?) {
        guard let message else { return }
        client.send(withMessage: message, freeWhenDone: true, completionQueue: queue) { error in
            if let error { note("the simulator refused input: \(error.localizedDescription)") }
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
