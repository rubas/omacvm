// How long a new picture waits in the Mac helper's stream (mac/Streamer.swift), with a
// made-up source and the Mac's own video encoder. The frames go to stdout, which
// run.sh throws away, and the result to stderr. No window, no simulator, no VM.
import CoreVideo
import Foundation

final class Pictures: Source {
    let hello = Hello(width: 640, height: 480, scale: 2, corner: 0, touch: 1, turn: 0)
    let title = "Test"
    /// Pictures that the stream took, each for one frame.
    private(set) var count: UInt32 = 0
    private let taken = DispatchSemaphore(value: 0)
    private let still: CVPixelBuffer = {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        return made!
    }()

    func picture() -> CVPixelBuffer? {
        count += 1
        taken.signal()
        return still
    }
    /// Milliseconds until the stream takes a picture.
    func wait() -> Double {
        let start = now()
        guard taken.wait(timeout: .now() + 5) == .success else { finish("FAIL the stream takes no picture", 1) }
        return Double(now() - start) / 1e6
    }

    func start(changed: @escaping () -> Void, reshaped: @escaping () -> Void, gone: @escaping (String) -> Void) {}
    func fit(_ window: CGSize, scale: Double) {}
    func input(_ type: FromGuest, _ fields: inout Fields) throws {}
    func press(_ action: String) {}
    func close() -> Bool { true }
    func type(_ text: Data) {}
    func copy(_ text: Data) {}
    func clipboard() -> String? { nil }
    func gave(_ text: String) {}
    func screenshot() throws -> Data { Data() }
}

func finish(_ line: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data("\(line)\n".utf8))
    exit(code)
}

@main enum StreamTest {
    static func main() {
        let source = Pictures()
        let streamer = Streamer(source, over: Wire()) {
            // A virtual Mac has no video encoder.
            $0.hasPrefix("Could not start the video encoder") ? finish("skip the stream: \($0)", 0) : finish("FAIL \($0)", 1)
        }
        streamer.resize(width: 640, height: 480)
        _ = source.wait()
        var waits: [Double] = []
        for _ in 0..<9 {
            streamer.acknowledge(source.count)
            streamer.changed()
            _ = source.wait()
            // The next picture comes sooner than a frame lasts, and the VM hasn't answered yet.
            usleep(5_000)
            streamer.changed()
            waits.append(source.wait())
            // Then the same picture three times more, each sharper.
            for _ in 0..<3 {
                streamer.acknowledge(source.count)
                _ = source.wait()
            }
        }
        let median = waits.sorted()[4]
        let line = String(format: "a new picture right after another one waits %.0f ms", median)
        finish(median < 30 ? "ok   \(line)" : "FAIL \(line), wanted under 30", median < 30 ? 0 : 1)
    }
}
