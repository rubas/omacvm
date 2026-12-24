// A display of its own for one app: it exists only in memory and has the size of the
// VM's window. macOS lets no app cover it from another display.
import AppKit
import ScreenCaptureKit

final class Desk: NSObject, SCStreamOutput, SCStreamDelegate {
    /// macOS makes nothing smaller with 1 or 2 pixels for a point. The VM's window shows it smaller.
    private static let least = [(long: 640.0, short: 480.0), (long: 800.0, short: 540.0)]
    /// In pixels. macOS makes no display that is 7680 wide.
    private static let most = CGSize(width: 7678, height: 4800)
    private static let vendor: UInt32 = 0x4F4D

    private(set) var size: CGSize // points
    private(set) var density: UInt32 // pixels for each, 1 or 2
    private let display: CGVirtualDisplay
    private var standIn: CGVirtualDisplay?
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "mac-windows.desk", qos: .userInteractive)
    private let lock = NSLock()
    private var newest: CVPixelBuffer? // in the size from above
    private var changed: () -> Void = {}, reshaped: () -> Void = {}
    private var gone: (String) -> Void = { _ in }

    var id: CGDirectDisplayID { display.displayID }
    /// In the points of all displays, from the top left of the main one.
    var frame: CGRect { CGDisplayBounds(id) }
    /// Below the menu bar.
    var room: CGRect {
        let bar = NSScreen.screens.first { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID == id }
            .map { $0.frame.maxY - $0.visibleFrame.maxY } ?? 0
        return CGRect(x: frame.minX, y: frame.minY + bar, width: frame.width, height: frame.height - bar)
    }

    init(_ size: CGSize, _ density: UInt32) throws {
        (self.size, self.density) = (Self.fitting(size, density), density)
        standIn = try Self.standInForScreen()
        display = try Self.make("OmacVM", product: 1, self.size, density)
        super.init()
    }

    /// In the shape of the window, so that it fills it.
    static func fitting(_ size: CGSize, _ density: UInt32) -> CGSize {
        let least = least[Int(density) - 1]
        let grow = max(1, least.long / max(size.width, size.height), least.short / min(size.width, size.height))
        let (width, height) = (most.width / Double(density), most.height / Double(density))
        return CGSize(width: min((size.width * grow).rounded(.up), width), height: min((size.height * grow).rounded(.up), height))
    }

    private static func make(_ name: String, product: UInt32, _ size: CGSize, _ density: UInt32) throws -> CGVirtualDisplay {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = .main
        descriptor.name = name
        (descriptor.vendorID, descriptor.productID, descriptor.serialNum) = (vendor, product, UInt32(getpid()))
        (descriptor.maxPixelsWide, descriptor.maxPixelsHigh) = (UInt32(most.width), UInt32(most.height))
        descriptor.sizeInMillimeters = CGSize(width: size.width * 0.23, height: size.height * 0.23)
        guard let display = CGVirtualDisplay(descriptor: descriptor) else { throw WireError("macOS makes no display for the app") }
        try set(display, size, density)
        return display
    }

    private static func set(_ display: CGVirtualDisplay, _ size: CGSize, _ density: UInt32) throws {
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = density - 1
        settings.modes = [CGVirtualDisplayMode(width: UInt32(size.width), height: UInt32(size.height), refreshRate: 60)]
        guard display.apply(settings) else { throw WireError("macOS makes no display of \(Int(size.width)) x \(Int(size.height))") }
        // Everybody hears of it a moment later. For some shapes, macOS then picks the mode with
        // a point for each pixel, and needs to hear which one we want.
        func fits(_ mode: CGDisplayMode) -> Bool {
            mode.width == Int(size.width) && mode.height == Int(size.height) && mode.pixelWidth == mode.width * Int(density)
        }
        let id = display.displayID, all = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let deadline = now() + 10 * NSEC_PER_SEC
        var next = now() + NSEC_PER_SEC / 2
        while CGDisplayBounds(id).size != size || CGDisplayCopyDisplayMode(id).map(fits) != true {
            guard now() < deadline else { throw WireError("the display for the app did not change to \(Int(size.width)) x \(Int(size.height))") }
            if now() > next, let mode = (CGDisplayCopyAllDisplayModes(id, all) as? [CGDisplayMode])?.first(where: { fits($0) && $0.isUsableForDesktopGUI() }) {
                CGDisplaySetDisplayMode(id, mode, nil)
                next = now() + NSEC_PER_SEC / 2
            }
            usleep(5000)
        }
    }

    /// A Mac without a screen shows its desktop on one that it makes up, and drops
    /// that one as soon as it has another. This keeps the desktop out of our window. Each
    /// window brings its own, as the one of another window goes with it.
    private static func standInForScreen() throws -> CGVirtualDisplay? {
        var (ids, count) = ([CGDirectDisplayID](repeating: 0, count: 16), UInt32(0))
        CGGetOnlineDisplayList(16, &ids, &count)
        if ids.prefix(Int(count)).contains(where: { CGDisplayVendorNumber($0) != vendor && CGDisplayScreenSize($0) != .zero }) { return nil }
        return try make("Desktop", product: 2, CGDisplayBounds(CGMainDisplayID()).size, 1)
    }

    /// The picture follows with `show`.
    func resize(_ new: CGSize, _ density: UInt32) throws -> Bool {
        let new = Self.fitting(new, density)
        guard new != size || density != self.density else { return false }
        // First, so that the way back is a change too when this fails.
        lock.withLock { (size, self.density, newest) = (new, density, nil) }
        try Self.set(display, new, density)
        return true
    }

    func show() {
        stream?.updateConfiguration(configuration) { [self] in if let error = $0 { gone("No picture from the Mac: \(error.localizedDescription)") } }
    }

    // MARK: The picture

    private var configuration: SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        (configuration.width, configuration.height) = (Int(size.width) * Int(density), Int(size.height) * Int(density))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        configuration.queueDepth = 4
        configuration.showsCursor = false // the VM has its own
        return configuration
    }

    /// Calls `reshaped` before the first picture in another size.
    func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void, gone: @escaping (String) -> Void) {
        (self.changed, self.reshaped, self.gone) = (changed, reshaped, gone)
        Task { @MainActor in
            do {
                // The display takes a moment to get into the list.
                var found: SCDisplay?
                for _ in 0..<40 where found == nil {
                    found = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false).displays.first { $0.displayID == id }
                    if found == nil { try await Task.sleep(nanoseconds: 50_000_000) }
                }
                guard let found else { throw WireError("macOS does not show the display of the app") }
                let stream = SCStream(filter: SCContentFilter(display: found, excludingWindows: []), configuration: configuration, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await stream.startCapture()
                self.stream = stream
                // The window may have another size by now.
                try await stream.updateConfiguration(configuration)
            } catch { gone("No picture from the Mac: \(error.localizedDescription)") }
        }
    }

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of _: SCStreamOutputType) {
        // A frame without a picture says that nothing changed.
        guard let buffer = sample.imageBuffer else { return }
        // Until `show`, macOS draws the new display into a picture of the old size.
        let first = lock.withLock { () -> Bool? in
            guard CVPixelBufferGetWidth(buffer) == Int(size.width) * Int(density), CVPixelBufferGetHeight(buffer) == Int(size.height) * Int(density) else { return nil }
            defer { newest = buffer }
            return newest == nil
        }
        guard let first else { return }
        if first { reshaped() }
        changed()
    }

    func stream(_: SCStream, didStopWithError error: Error) { gone("The Mac stopped the picture: \(error.localizedDescription)") }

    func picture() -> CVPixelBuffer? { lock.withLock { newest } }
}
