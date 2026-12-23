// omacvm-mac-window: shows a simulator or an app of this Mac in a window of the
// VM. The VM starts it over ssh and talks to it on stdin and stdout.
import Foundation

@discardableResult
func shell(_ command: String, _ arguments: String...) throws -> String {
    let run = Process()
    run.executableURL = URL(fileURLWithPath: command)
    run.arguments = arguments
    let out = Pipe()
    run.standardOutput = out
    run.standardInput = FileHandle.nullDevice
    try run.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    run.waitUntilExit()
    guard run.terminationStatus == 0 else { throw WireError("\(([command] + arguments).joined(separator: " ")) failed") }
    return String(decoding: data, as: UTF8.self)
}

struct Hello {
    let width: UInt32
    let height: UInt32
    let scale: Float32
    let corner: Float32 // the radius of the screen's corners, as a part of its width
    let touch: UInt32
}

/// Starts this program again with other arguments, on the same stdin and stdout.
func become(_ arguments: [String]) -> Never {
    var argv: [UnsafeMutablePointer<CChar>?] = ([CommandLine.arguments[0]] + arguments).map { strdup($0) }
    argv.append(nil)
    execv(Bundle.main.executablePath ?? CommandLine.arguments[0], argv)
    note("could not start again: \(String(cString: strerror(errno)))")
    exit(1)
}

func streamSimulator(_ wanted: String) throws {
    let udid = try Simulator.boot(wanted)
    // The UDID in the process list tells whoever cleans up simulators that this
    // one is in use.
    if udid != wanted { become(["simulator", udid]) }
    let wire = Wire()
    let simulator = try Simulator(udid: udid)
    let input = try simulator.input()
    let streamer = Streamer(wire: wire, fps: 60, bitsPerPixel: 0.12) { simulator.picture() }
    var hello = Hello(width: UInt32(simulator.size.width), height: UInt32(simulator.size.height), scale: Float32(simulator.scale),
                      corner: Float32(simulator.corner), touch: 1)
    withUnsafeBytes(of: &hello) { head in Data(simulator.name.utf8).withUnsafeBytes { wire.send(.hello, [head, $0]) } }
    simulator.start(changed: streamer.changed)

    var lastCopied: String?
    func sendClipboard() {
        guard let text = simulator.clipboard(), !text.isEmpty, text != lastCopied else { return }
        lastCopied = text
        wire.send(.clipboard, text)
    }

    try wire.readAll { type, data in
        var fields = Fields(data)
        func stamp() throws { streamer.input(try fields.next(UInt32.self)) }
        switch type {
        case .size:
            let (width, height) = (Int(try fields.next(UInt32.self)), Int(try fields.next(UInt32.self)))
            guard (64...8192).contains(width), (64...8192).contains(height) else { throw WireError("no window is \(width)x\(height)") }
            // Never more pixels than the screen has.
            let fit = min(1, Double(simulator.size.width) / Double(width), Double(simulator.size.height) / Double(height))
            streamer.resize(width: Int(Double(width) * fit), height: Int(Double(height) * fit))
        case .ack: streamer.acknowledge(try fields.next(UInt32.self))
        case .touch:
            try stamp()
            let (x, y) = (try fields.fraction(), try fields.fraction())
            let phase = try fields.next(UInt8.self)
            let two = try fields.next(UInt8.self) == 2
            let second = two ? CGPoint(x: try fields.fraction(), y: try fields.fraction()) : nil
            input.touch(x: x, y: y, second: second, phase: phase)
        case .scroll:
            try stamp()
            input.scroll(x: try fields.fraction(), y: try fields.fraction(), dx: try fields.distance(), dy: try fields.distance(),
                         phase: try fields.next(UInt8.self))
        case .key:
            try stamp()
            input.key(usage: try fields.next(UInt32.self), modifiers: try fields.next(UInt8.self), down: try fields.next(UInt8.self) != 0)
        case .modifiers: input.hold(modifiers: try fields.next(UInt8.self))
        case .text:
            input.after {
                // Paste is the only way in for a character without a key.
                simulator.copy(data)
                input.key(usage: 0x19, modifiers: 8, down: true)
                input.key(usage: 0x19, modifiers: 8, down: false)
                input.hold(modifiers: 0)
            }
        case .clipboard:
            lastCopied = String(decoding: data, as: UTF8.self)
            input.after { simulator.copy(data) }
        case .ping:
            var time = now().littleEndian
            data.withUnsafeBytes { ping in withUnsafeBytes(of: &time) { wire.send(.pong, [ping, $0]) } }
        case .refresh: streamer.refresh()
        case .action:
            let action = String(decoding: data, as: UTF8.self)
            if action == "copy" { DispatchQueue.global().asyncAfter(deadline: .now() + 0.15, execute: sendClipboard) } else { input.press(action) }
        case .button, .motion: break
        }
    }
}

let usage = """
omacvm-mac-window simulators          the simulators of this Mac, as JSON
omacvm-mac-window simulator <name>    stream one, by name or UDID, on stdin and stdout
"""

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch (arguments.first, arguments.count) {
    case ("simulators", 1): print(String(decoding: try JSONEncoder().encode(Simulator.list()), as: UTF8.self))
    case ("simulator", 2): try streamSimulator(arguments[1])
    default:
        note(usage)
        exit(2)
    }
} catch {
    note("\(error)")
    exit(1)
}
exit(0)
