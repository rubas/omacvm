// A display of its own for one app: it exists only in memory and has the size of the
// VM's window. macOS lets no app cover it from another display.
import AppKit
import ScreenCaptureKit

final class Desk: NSObject, SCStreamOutput, SCStreamDelegate {
    /// Below this, most apps don't lay out any more. The VM's window shows them smaller.
    private static let least = CGSize(width: 640, height: 420)
    private static let most = CGSize(width: 3840, height: 2400)
    private static let vendor: UInt32 = 0x4F4D
    private enum Kind: UInt32 { case app = 1, standIn = 2 }

    private(set) var size: CGSize // points
    private(set) var density: UInt32 // pixels for each, 1 or 2
    private let display: CGVirtualDisplay
    private var standIn: CGVirtualDisplay?
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "mac-windows.desk", qos: .userInteractive)
    private let lock = NSLock()
    private var newest: CVPixelBuffer?
    private var changed: () -> Void = {}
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
        (self.size, self.density) = (Self.fitting(size), density)
        standIn = try Self.standInForScreen()
        display = try Self.make(.app, "OmacVM", self.size, density)
        super.init()
    }

    private static func fitting(_ size: CGSize) -> CGSize {
        CGSize(width: min(max(size.width.rounded(), least.width), most.width), height: min(max(size.height.rounded(), least.height), most.height))
    }

    private static func make(_ kind: Kind, _ name: String, _ size: CGSize, _ density: UInt32) throws -> CGVirtualDisplay {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.queue = .main
        descriptor.name = name
        (descriptor.vendorID, descriptor.productID, descriptor.serialNum) = (vendor, kind.rawValue, UInt32(getpid()))
        (descriptor.maxPixelsWide, descriptor.maxPixelsHigh) = (UInt32(most.width) * 2, UInt32(most.height) * 2)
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
        // Everybody hears of it a moment later. macOS doesn't always change to the new size
        // by itself, but a display that isn't up yet must not be told.
        let start = Date()
        var chosen = false
        while CGDisplayBounds(display.displayID).size != size {
            let waited = Date().timeIntervalSince(start)
            guard waited < 10 else {
                let now = CGDisplayBounds(display.displayID).size
                throw WireError("the display for the app stays at \(Int(now.width)) x \(Int(now.height)) instead of \(Int(size.width)) x \(Int(size.height))")
            }
            if waited > 0.5, !chosen, CGDisplayIsActive(display.displayID) != 0, let mode = modes(of: display.displayID).first(where: { $0.width == Int(size.width) && $0.height == Int(size.height) }) {
                chosen = CGDisplaySetDisplayMode(display.displayID, mode, nil) == .success
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }

    private static func modes(of id: CGDirectDisplayID) -> [CGDisplayMode] {
        CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? []
    }

    /// A Mac without a screen shows its desktop on one that it makes up, and drops
    /// that one as soon as it has another. This keeps the desktop where it is.
    private static func standInForScreen() throws -> CGVirtualDisplay? {
        var (ids, count) = ([CGDirectDisplayID](repeating: 0, count: 16), UInt32(0))
        CGGetOnlineDisplayList(16, &ids, &count)
        let real = ids.prefix(Int(count)).contains { id in
            CGDisplayVendorNumber(id) == vendor ? CGDisplayModelNumber(id) == Kind.standIn.rawValue : CGDisplayScreenSize(id) != .zero
        }
        if real { return nil }
        return try make(.standIn, "Desktop", CGDisplayBounds(CGMainDisplayID()).size, 1)
    }

    func resize(_ new: CGSize, _ density: UInt32) throws -> Bool {
        let new = Self.fitting(new)
        guard new != size || density != self.density else { return false }
        try Self.set(display, new, density)
        (size, self.density) = (new, density)
        stream?.updateConfiguration(configuration) { if let error = $0 { note("the picture kept its size: \(error.localizedDescription)") } }
        return true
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

    func start(changed: @escaping () -> Void, gone: @escaping (String) -> Void) {
        (self.changed, self.gone) = (changed, gone)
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
            } catch { gone("No picture from the Mac: \(error.localizedDescription)") }
        }
    }

    func stream(_: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of _: SCStreamOutputType) {
        // A frame without a picture says that nothing changed.
        guard let buffer = sample.imageBuffer else { return }
        lock.withLock { newest = buffer }
        changed()
    }

    func stream(_: SCStream, didStopWithError error: Error) { gone("The Mac stopped the picture: \(error.localizedDescription)") }

    func picture() -> CVPixelBuffer? { lock.withLock { newest } }
}
