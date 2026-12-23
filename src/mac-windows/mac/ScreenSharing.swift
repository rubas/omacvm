// A client of this Mac's own Screen Sharing (RFB, on the loopback): its screen in
// raw pixels, pointer and keys. macOS gave Screen Sharing the rights to the
// screen and to input, so this works on a Mac that nobody sits at, over ssh and
// without Screen Recording or Accessibility. It logs in with the user's password.
import CommonCrypto
import CoreVideo
import CryptoKit
import Foundation
import IOKit

final class ScreenSharing {
    private(set) var width = 0
    private(set) var height = 0
    private let socket: Int32
    private var pixels = Data()
    private let lock = NSLock()
    private let sending = NSLock()
    private var lastInput = Date.distantPast
    /// The part of the screen that matters most.
    var wanted = CGRect.infinite

    /// `login` is a file with the password of the user who runs this.
    static func open(login: String) throws -> ScreenSharing {
        try checkSession()
        let password = try String(contentsOfFile: (login as NSString).expandingTildeInPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        // A screensharingd that just started shows its first client only black.
        let first = try ScreenSharing(password: password)
        if first.hasPicture { return first }
        close(first.socket)
        return try ScreenSharing(password: password)
    }

    /// Throws unless this user has the screen, and it is unlocked: Screen Sharing
    /// would show somebody else's session, or type into a password field.
    static func checkSession() throws {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, nil, 0)?.takeRetainedValue() as? [[String: Any]]
        let session = users?.first { $0["kCGSSessionOnConsoleKey"] as? Bool == true }
        guard session?["kCGSSessionUserIDKey"] as? UInt32 == getuid() else { throw WireError("\(NSUserName()) does not have the screen of this Mac") }
        guard session?["CGSSessionScreenIsLocked"] as? Bool != true else { throw WireError("the screen of this Mac is locked") }
    }

    private init(password: String) throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(5900).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { throw WireError("Screen Sharing is off on this Mac") }
        var on: Int32 = 1
        setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &on, 4)

        _ = try read(12)
        send(Data("RFB 003.889\n".utf8))
        let kinds = Int(try read(1)[0])
        guard kinds > 0, try read(kinds).contains(Self.appleLogin) else { throw WireError("Screen Sharing offers no login with a password") }
        send(Data([Self.appleLogin]))
        try logIn(password)
        send(Data([1])) // shared
        let screen = try read(24)
        (width, height) = (screen.big16(0), screen.big16(2))
        _ = try read(screen.big32(20)) // the name
        // 32 bits a pixel: blue, green, red, unused.
        send(Data([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]))
        // Raw pixels, and the pointer apart from them, as the VM has its own.
        send(Data([2, 0, 0, 2]) + big32(0) + big32(Self.cursor))
        pixels = Data(count: width * height * 4)
        request(incremental: false)
        _ = try update()
    }

    private static let appleLogin: UInt8 = 30
    private static let cursor = UInt32(bitPattern: -239)

    private var hasPicture: Bool {
        pixels.withUnsafeBytes { bytes in stride(from: 0, to: bytes.count, by: 4).contains { bytes.load(fromByteOffset: $0, as: UInt32.self) & 0xFFFFFF != 0 } }
    }

    /// Reads the changes of the screen for as long as the program runs.
    func watch(_ changed: @escaping (CGRect) -> Void) {
        // The server sends one changed region at a time, and lets the next one wait
        // for up to a second. So after an input we ask for our part outright.
        Thread.detachNewThread { [self] in
            while true {
                usleep(12_000)
                if Date().timeIntervalSince(lastInput) < 0.4 { request(wanted, incremental: false) }
            }
        }
        Thread.detachNewThread { [self] in
            do {
                while true {
                    request(incremental: true)
                    let part = try update()
                    if !part.isNull { changed(part) }
                }
            } catch {
                note("\(error)")
                exit(1)
            }
        }
    }

    /// A copy of a part of the screen, so that no update comes in between.
    func picture(of part: CGRect) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let part = part.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard part.width >= 2, part.height >= 2 else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(part.width), Int(part.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let row = CVPixelBufferGetBytesPerRow(buffer)
        pixels.withUnsafeBytes { from in
            for y in 0..<Int(part.height) {
                memcpy(CVPixelBufferGetBaseAddress(buffer)! + y * row, from.baseAddress! + ((Int(part.minY) + y) * width + Int(part.minX)) * 4, Int(part.width) * 4)
            }
        }
        return buffer
    }

    /// Bits of `buttons`: left, middle, right, then the wheel up, down, left and right.
    func pointer(_ at: CGPoint, buttons: UInt8) {
        let (x, y) = (UInt16(min(max(at.x, 0), Double(width - 1))), UInt16(min(max(at.y, 0), Double(height - 1))))
        lastInput = Date()
        send(Data([5, buttons]) + big16(x) + big16(y))
    }

    func key(_ keysym: UInt32, down: Bool) {
        lastInput = Date()
        send(Data([4, down ? 1 : 0, 0, 0]) + big32(keysym))
    }

    // MARK: The protocol

    private func request(_ part: CGRect = .infinite, incremental: Bool) {
        let part = part.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let corner = big16(UInt16(part.minX)) + big16(UInt16(part.minY))
        send(Data([3, incremental ? 1 : 0]) + corner + big16(UInt16(part.width)) + big16(UInt16(part.height)))
    }

    /// Reads messages up to the end of one update, and returns what changed.
    private func update() throws -> CGRect {
        while true {
            switch try read(1)[0] {
            case 0:
                var changed = CGRect.null
                for _ in 0..<(try read(3).big16(1)) { changed = changed.union(try rectangle()) }
                return changed
            case 1: _ = try read(6 * (try read(5).big16(3))) // colours
            case 2: break // the bell
            case 3: _ = try read(try read(7).big32(3)) // the clipboard
            case let type: throw WireError("Screen Sharing sent an unknown message \(type)")
            }
        }
    }

    private func rectangle() throws -> CGRect {
        let head = try read(12)
        let (x, y, w, h) = (head.big16(0), head.big16(2), head.big16(4), head.big16(6))
        if head.big32(8) == Int(Self.cursor) {
            _ = try read(w * h * 4 + (w + 7) / 8 * h)
            return .null
        }
        guard head.big32(8) == 0 else { throw WireError("Screen Sharing sent an encoding that nobody asked for") }
        let data = try read(w * h * 4)
        lock.lock()
        defer { lock.unlock() }
        if x == 0, y == 0, w > width || h > height || (w, h) == (width, height) {
            (width, height, pixels) = (w, h, data) // all of it, also after the display changed its size
        } else {
            guard x + w <= width, y + h <= height else { throw WireError("Screen Sharing sent a part outside the screen") }
            var lines: ClosedRange<Int>? // that changed
            pixels.withUnsafeMutableBytes { to in
                data.withUnsafeBytes { from in
                    for line in 0..<h {
                        let (old, new) = (to.baseAddress! + ((y + line) * width + x) * 4, from.baseAddress! + line * w * 4)
                        if memcmp(old, new, w * 4) == 0 { continue }
                        memcpy(old, new, w * 4)
                        lines = (lines?.lowerBound ?? line)...line
                    }
                }
            }
            guard let lines else { return .null }
            return CGRect(x: x, y: y + lines.lowerBound, width: w, height: lines.count)
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Apple's login: a Diffie-Hellman key, then the name and the password under
    /// AES-128 with the MD5 of the shared secret.
    private func logIn(_ password: String) throws {
        let head = try read(4)
        let length = head.big16(2)
        let (prime, theirs) = (try read(length), try read(length))
        var secret = Data(count: 64)
        guard secret.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 64, $0.baseAddress!) }) == errSecSuccess else { throw WireError("no random numbers") }
        let shared = power(theirs, secret, modulo: prime)
        let mine = power(Data(count: length - 2) + head.prefix(2), secret, modulo: prime)
        let key = Data(Insecure.MD5.hash(data: shared))
        func field(_ text: String) throws -> Data {
            let bytes = Data(text.utf8)
            guard bytes.count < 64 else { throw WireError("Screen Sharing takes no name or password of 64 bytes") }
            return bytes + Data(count: 64 - bytes.count)
        }
        let plain = try field(NSUserName()) + field(password)
        var sealed = Data(count: plain.count)
        var written = 0
        let status = sealed.withUnsafeMutableBytes { out in key.withUnsafeBytes { key in plain.withUnsafeBytes {
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), key.baseAddress, key.count, nil,
                    $0.baseAddress, $0.count, out.baseAddress, out.count, &written)
        } } }
        guard status == kCCSuccess else { throw WireError("AES failed") }
        send(sealed + mine)
        guard try read(4).big32(0) == 0 else { throw WireError("Screen Sharing refused the login of \(NSUserName())") }
    }

    private func send(_ data: Data) {
        sending.lock()
        defer { sending.unlock() }
        data.withUnsafeBytes { bytes in
            var at = 0
            while at < bytes.count {
                let n = Darwin.write(socket, bytes.baseAddress! + at, bytes.count - at)
                if n <= 0 && errno != EINTR { return } // the reader finds out
                at += max(n, 0)
            }
        }
    }

    private func read(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var at = 0
        while at < count {
            let n = data.withUnsafeMutableBytes { Darwin.read(socket, $0.baseAddress! + at, count - at) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw WireError("Screen Sharing closed the connection") }
            at += n
        }
        return data
    }
}

private func big16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
private func big32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

private extension Data {
    func big16(_ at: Int) -> Int { withUnsafeBytes { Int(UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt16.self))) } }
    func big32(_ at: Int) -> Int { withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self))) } }
}

/// base ^ exponent mod modulus, for an odd modulus, all big-endian. By
/// Montgomery's method, as CryptoKit has no Diffie-Hellman over a given prime.
private func power(_ base: Data, _ exponent: Data, modulo modulus: Data) -> Data {
    let count = (modulus.count + 3) / 4
    func words(_ data: Data) -> [UInt32] {
        let bytes = [UInt8](data.reversed())
        return (0..<count).map { i in (0..<4).reduce(UInt32(0)) { $0 | (i * 4 + $1 < bytes.count ? UInt32(bytes[i * 4 + $1]) << (8 * $1) : 0) } }
    }
    let n = words(modulus)
    var inverse: UInt32 = 1
    for _ in 0..<5 { inverse = inverse &* (2 &- n[0] &* inverse) }
    let factor = 0 &- inverse

    func reduced(_ a: [UInt32], carry: Bool) -> [UInt32] {
        var out = a
        var borrow: Int64 = 0
        for i in 0..<count {
            let d = Int64(a[i]) - Int64(n[i]) + borrow
            out[i] = UInt32(truncatingIfNeeded: d)
            borrow = d >> 32
        }
        return borrow < 0 && !carry ? a : out
    }
    func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var t = [UInt32](repeating: 0, count: count + 2)
        for i in 0..<count {
            var carry: UInt64 = 0
            for j in 0..<count {
                let sum = UInt64(a[j]) * UInt64(b[i]) + UInt64(t[j]) + carry
                t[j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            var top = UInt64(t[count]) + carry
            t[count] = UInt32(truncatingIfNeeded: top)
            t[count + 1] = UInt32(top >> 32)
            let m = t[0] &* factor
            carry = (UInt64(m) * UInt64(n[0]) + UInt64(t[0])) >> 32
            for j in 1..<count {
                let sum = UInt64(m) * UInt64(n[j]) + UInt64(t[j]) + carry
                t[j - 1] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            top = UInt64(t[count]) + carry
            t[count - 1] = UInt32(truncatingIfNeeded: top)
            t[count] = t[count + 1] + UInt32(top >> 32)
        }
        return reduced(Array(t[0..<count]), carry: t[count] != 0)
    }

    var one = [UInt32](repeating: 0, count: count)
    one[0] = 1
    var square = one // R * R mod n, by doubling 1
    for _ in 0..<(64 * count) {
        var carry: UInt32 = 0
        for i in 0..<count {
            let next = square[i] >> 31
            square[i] = square[i] << 1 | carry
            carry = next
        }
        square = reduced(square, carry: carry != 0)
    }
    let b = multiply(words(base), square)
    var result = multiply(one, square)
    for byte in exponent {
        for bit in (0..<8).reversed() {
            result = multiply(result, result)
            if byte >> UInt8(bit) & 1 != 0 { result = multiply(result, b) }
        }
    }
    result = multiply(result, one)
    return Data(result.reversed().flatMap { [UInt8($0 >> 24), UInt8($0 >> 16 & 255), UInt8($0 >> 8 & 255), UInt8($0 & 255)] }.suffix(modulus.count))
}
