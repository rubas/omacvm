// Turns the newest picture of a source into HEVC frames as fast as the VM takes
// them. It never queues: while frames are on their way, newer pictures replace
// each other, so a slow network lowers the frame rate and not the response.
import CoreVideo
import Foundation
import VideoToolbox

struct FrameHeader {
    var sequence: UInt32
    var stamp: UInt32 // the last input that the Mac had when it took the picture
    var captured: UInt64 // ns, this Mac's clock
    var sent: UInt64
    var width: UInt32 // of the picture; the frame may be larger, at the right and the bottom
    var height: UInt32
    var key: UInt32
    var changed: UInt32 // 0: the same picture again, only sharper
}

final class Streamer {
    /// Frames that may be on their way to the VM. Two keep 60 fps over a round
    /// trip of up to about 20 ms.
    private static let mostInFlight: UInt32 = 3
    /// A still picture is sent again this often, and each time sharper.
    private static let refinements = 3
    private static let refineAfter: UInt64 = 90_000_000 // ns
    private static let fps = 60
    private static let bitsPerPixel = 0.12
    /// A little under one frame, so a source at exactly this rate loses none.
    private static let interval = UInt64(0.7 * Double(NSEC_PER_SEC) / Double(fps))

    private let wire: Wire
    private let queue = DispatchQueue(label: "mac-windows.stream", qos: .userInteractive)
    private let source: Source
    private let failed: (String) -> Void

    private var asked = (width: 0, height: 0) // by the VM
    private var size = (width: 0, height: 0)
    /// The VM's decoder works in blocks of 16 pixels and its surfaces hide the real
    /// size, so the picture sits at the top left of a frame of whole blocks.
    private var padded: (width: Int, height: Int) { ((size.width + 15) & ~15, (size.height + 15) & ~15) }
    private var session: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?

    private var dirty = false
    private var wantsKey = true
    private var refine = 0
    private var sequence: UInt32 = 0
    private var acknowledged: UInt32 = 0
    private var lastSent: UInt64 = 0
    private var wake = DispatchTime.distantFuture // when `later` pumps again
    private var stamp: UInt32 = 0

    init(_ source: Source, over wire: Wire, failed: @escaping (String) -> Void) {
        (self.source, self.wire, self.failed) = (source, wire, failed)
    }

    /// The source has a new picture.
    func changed() {
        queue.async { [self] in
            dirty = true
            refine = Self.refinements
            pump()
        }
    }

    func input(_ stamp: UInt32) {
        queue.async { self.stamp = stamp }
    }

    func acknowledge(_ sequence: UInt32) {
        queue.async { [self] in
            // Only a frame that was sent, so the VM can't open the window wider.
            guard sequence > acknowledged, sequence <= self.sequence else { return }
            acknowledged = sequence
            pump()
        }
    }

    func refresh() {
        queue.async { [self] in
            wantsKey = true
            dirty = true
            pump()
        }
    }

    func resize(width: Int, height: Int) {
        queue.async { [self] in
            asked = (width, height)
            fit()
        }
    }

    /// The source has another size. The VM asks for its picture anew when it hears that.
    func reshaped() { queue.async { self.size = (0, 0) } }

    private func fit() {
        // Never more pixels than the source has.
        let best = source.hello
        let part = min(1, Double(best.width) / Double(asked.width), Double(best.height) / Double(asked.height))
        let new = (width: Int(Double(asked.width) * part) & ~1, height: Int(Double(asked.height) * part) & ~1)
        guard new != size, asked.width > 0 else { return }
        size = new
        do { try open() } catch { return failed("\(error)") }
        wantsKey = true
        dirty = true
        pump()
    }

    private func pump() {
        guard let session, let pool, let transfer, size.width > 0 else { return }
        guard dirty || refine > 0, sequence - acknowledged < Self.mostInFlight else { return }
        let time = now()
        let pause = dirty ? Self.interval : Self.refineAfter
        if time - lastSent < pause {
            later(pause - (time - lastSent))
            return
        }
        guard let picture = source.picture() else { return }
        var scaled: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scaled)
        guard let scaled, VTPixelTransferSessionTransferImage(transfer, from: picture, to: scaled) == noErr else { return }

        sequence += 1
        let number = sequence
        var header = FrameHeader(sequence: sequence, stamp: stamp, captured: time, sent: 0, width: UInt32(size.width),
                                 height: UInt32(size.height), key: 0, changed: dirty ? 1 : 0)
        if !dirty { refine -= 1 }
        dirty = false
        lastSent = time
        let options = wantsKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        wantsKey = false
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: scaled, presentationTimeStamp: CMTime(value: CMTimeValue(time), timescale: CMTimeScale(NSEC_PER_SEC)),
            duration: .invalid, frameProperties: options, infoFlagsOut: nil
        ) { [self] status, flags, sample in
            guard status == noErr, !flags.contains(.frameDropped), let sample, let unit = accessUnit(sample) else {
                // The VM never acknowledges a frame that it does not get.
                queue.async { self.acknowledged = max(self.acknowledged, number); self.dirty = true; self.pump() }
                return
            }
            header.key = unit.key ? 1 : 0
            header.sent = now()
            withUnsafeBytes(of: &header) { head in
                unit.bytes.withUnsafeBytes { wire.send(.frame, [head, $0]) }
            }
        }
        if status != noErr {
            note("the encoder refused a frame: \(status)")
            acknowledged = number
        }
        if refine > 0 { later(Self.refineAfter) }
    }

    /// Pumps again after `ns`, unless that happens sooner anyway. A new picture so
    /// never waits for the refinement of the one before.
    private func later(_ ns: UInt64) {
        let time = DispatchTime.now() + .nanoseconds(Int(ns))
        guard time < wake else { return }
        wake = time
        queue.asyncAfter(deadline: time) { [self] in
            guard time == wake else { return }
            wake = .distantFuture
            pump()
        }
    }

    private func open() throws {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil

        var made: VTCompressionSession?
        let spec = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ] as CFDictionary
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(padded.width), height: Int32(padded.height), codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let made else { throw WireError("Could not start the video encoder for \(size.width)x\(size.height) (error \(status)).") }

        let rate = max(4_000_000, Int(Double(size.width * size.height * Self.fps) * Self.bitsPerPixel))
        let settings: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_ExpectedFrameRate, Self.fps as CFNumber),
            (kVTCompressionPropertyKey_AverageBitRate, rate as CFNumber),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000 as CFNumber),
            (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ]
        for (key, value) in settings {
            let status = VTSessionSetProperty(made, key: key, value: value)
            if status != noErr && status != kVTPropertyNotSupportedErr { note("the encoder refused \(key): \(status)") }
        }
        VTCompressionSessionPrepareToEncodeFrames(made)

        var move: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &move)
        guard let move else { throw WireError("Could not start video scaling on the Mac.") }
        let place = [
            kCVImageBufferCleanApertureWidthKey: size.width, kCVImageBufferCleanApertureHeightKey: size.height,
            kCVImageBufferCleanApertureHorizontalOffsetKey: Double(size.width - padded.width) / 2,
            kCVImageBufferCleanApertureVerticalOffsetKey: Double(size.height - padded.height) / 2,
        ] as CFDictionary
        for (key, value) in [
            (kVTPixelTransferPropertyKey_ScalingMode, kVTScalingMode_CropSourceToCleanAperture),
            (kVTPixelTransferPropertyKey_DestinationCleanAperture, place),
            (kVTPixelTransferPropertyKey_DownsamplingMode, kVTDownsamplingMode_Average),
            (kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            // The window shows sRGB, so the picture keeps that curve.
            (kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_sRGB),
            (kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] as [(CFString, CFTypeRef)] { VTSessionSetProperty(move, key: key, value: value) }

        var buffers: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: padded.width, kCVPixelBufferHeightKey: padded.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ] as CFDictionary, &buffers)
        guard let buffers else { throw WireError("Could not allocate video buffers on the Mac.") }
        (session, transfer, pool) = (made, move, buffers)
    }

    /// The frame as Annex B, with the parameter sets in front of a key frame.
    private func accessUnit(_ sample: CMSampleBuffer) -> (bytes: Data, key: Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        let start = Data([0, 0, 0, 1])
        var out = Data()
        if key {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                               parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var bytes: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                                                                   parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let bytes { out += start; out.append(bytes, count: size) }
            }
        }
        var body = Data(count: CMBlockBufferGetDataLength(block))
        let copied = body.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        guard copied == noErr else { return nil }
        // Each NAL unit starts with its length in 4 bytes, as long as a start code.
        var at = 0
        while at + 4 <= body.count {
            let length = body.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
            body.replaceSubrange(at..<at + 4, with: start)
            at += 4 + length
        }
        return (out + body, key)
    }
}
