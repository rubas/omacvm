// The stream between the Mac helper and the window in the VM, over the stdin and
// stdout of ssh. ssh logs in and encrypts, so nothing here listens on a port.
//
// Both ways: type (1 byte), 3 zero bytes, length (4 bytes), payload. Numbers
// are little-endian, coordinates are fractions of the picture (0 to 1).
// The same list is in guest/wire.h.
import Darwin
import Foundation

enum ToGuest: UInt8 {
    case hello = 1 // Hello, then the title in UTF-8
    case frame = 2 // FrameHeader, then one HEVC access unit (Annex B)
    case clipboard = 3 // UTF-8
    case pong = 4 // the ping's 8 bytes, then this Mac's clock in ns
    case bye = 5 // UTF-8: why the stream ends
    case image = 6 // a screenshot as a PNG
}

enum FromGuest: UInt8 {
    case size = 1 // width, height: the pixels the picture gets; then those of the window, and 120 times its scale
    case ack = 2 // sequence number of a frame that arrived
    case touch = 3 // stamp, x, y, phase: 0 down, 1 move, 2 up; second finger x, y when fingers = 2
    case button = 4 // stamp, x, y, button (0 left, 1 right, 2 middle), down
    case motion = 5 // stamp, x, y
    case scroll = 6 // stamp, x, y, dx, dy, phase: 0 moves, 1 the fingers left, 2 a wheel notch
    case key = 7 // stamp, HID usage, modifiers, down
    case modifiers = 8 // modifiers held
    case text = 9 // UTF-8 that no key of a US keyboard types
    case clipboard = 10 // UTF-8
    case ping = 11 // 8 bytes
    case refresh = 12 // send a key frame
    case action = 13 // UTF-8: home, lock, left, right, copy, screenshot, close
}

struct WireError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func note(_ message: String) {
    FileHandle.standardError.write(Data("mac-windows: \(message)\n".utf8))
}

/// Reads fields off a payload that the VM sent, and never past its end.
struct Fields {
    private let data: Data
    private var at = 0
    init(_ data: Data) { self.data = data }

    mutating func next<T>(_: T.Type) throws -> T where T: BitwiseCopyable {
        let size = MemoryLayout<T>.size
        guard at + size <= data.count else { throw WireError("a message is too short") }
        defer { at += size }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: T.self) }
    }

    /// A coordinate inside the picture.
    mutating func fraction() throws -> Double {
        let value = Double(try next(Float32.self))
        guard value.isFinite else { throw WireError("a coordinate is not a number") }
        return min(max(value, 0), 1)
    }

    /// A distance, at most 4 pictures long.
    mutating func distance() throws -> Double {
        let value = Double(try next(Float32.self))
        guard value.isFinite else { throw WireError("a distance is not a number") }
        return min(max(value, -4), 4)
    }
}

final class Wire: @unchecked Sendable {
    /// The VM is untrusted: its longest message is a clipboard.
    static let longestMessage = 4 << 20
    /// The VM pings once a second, so after this it is asleep or gone.
    private static let silence: Int32 = 15_000 // ms

    private let input: Int32
    private let output: Int32
    private let lock = NSLock()
    private var gone = false

    /// Takes stdout away from everything else in this process, as a stray
    /// print of a framework would break the stream.
    init() {
        input = 0
        output = dup(1)
        dup2(2, 1)
        _ = fcntl(output, F_SETFL, fcntl(output, F_GETFL) | O_NONBLOCK)
        signal(SIGPIPE, SIG_IGN)
    }

    func send(_ type: ToGuest, _ parts: [UnsafeRawBufferPointer]) {
        let length = parts.reduce(0) { $0 + $1.count }
        var head: (UInt32, UInt32) = (UInt32(type.rawValue).littleEndian, UInt32(length).littleEndian)
        lock.lock()
        defer { lock.unlock() }
        withUnsafeBytes(of: &head) { write($0) }
        parts.forEach(write)
    }

    func send(_ type: ToGuest, _ data: Data) {
        data.withUnsafeBytes { send(type, [$0]) }
    }

    func send(_ type: ToGuest, _ text: String) { send(type, Data(text.utf8)) }

    private func write(_ bytes: UnsafeRawBufferPointer) {
        var rest = bytes
        while !rest.isEmpty, !gone {
            let n = Darwin.write(output, rest.baseAddress, rest.count)
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN {
                // The reader answers pings and must not wait here for a VM that is asleep.
                var ready = pollfd(fd: output, events: Int16(POLLOUT), revents: 0)
                gone = poll(&ready, 1, Self.silence) == 0
                continue
            }
            // The connection is gone, as the reader finds out too.
            if n <= 0 { return }
            rest = UnsafeRawBufferPointer(rebasing: rest[n...])
        }
    }

    /// Hands each message to `handle` until that returns false. Returns false
    /// itself when the VM is gone before.
    func readAll(_ handle: (FromGuest, Data) throws -> Bool) throws -> Bool {
        while let head = try read(8) {
            let length = head.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))) }
            guard length <= Self.longestMessage else { throw WireError("a message of \(length) bytes is too long") }
            guard let body = length == 0 ? Data() : try read(length) else { return false }
            guard let type = FromGuest(rawValue: head[0]) else { throw WireError("unknown message \(head[0])") }
            if try !handle(type, body) { return true }
        }
        return false
    }

    private func read(_ count: Int) throws -> Data? {
        var data = Data(count: count)
        var at = 0
        while at < count {
            var ready = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            if poll(&ready, 1, Self.silence) == 0 { return nil }
            let n = data.withUnsafeMutableBytes { Darwin.read(input, $0.baseAddress! + at, count - at) }
            // sshd may give us one socket for both ways, which doesn't wait then either.
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            if n < 0 { throw WireError(String(cString: strerror(errno))) }
            if n == 0 { return nil }
            at += n
        }
        return data
    }
}
