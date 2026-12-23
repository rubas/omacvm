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
    try stream(Simulator.Stream(Simulator(udid: udid)), over: wire)
}

func streamScreen(_ app: String?, login: String) throws {
    let wire = Wire()
    try stream(MacScreen(app: app, login: login), over: wire)
}

let usage = """
omacvm-mac-window simulators            the simulators of this Mac, as JSON
omacvm-mac-window simulator NAME        stream one, by type, name or UDID, on stdin and stdout
omacvm-mac-window desktop LOGIN         stream the screen of this Mac
omacvm-mac-window app LOGIN NAME        open an app and stream its window

LOGIN is a file with the password of this user, for Screen Sharing on the loopback.
"""

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch (arguments.first, arguments.count) {
    case ("simulators", 1): print(String(decoding: try JSONEncoder().encode(Simulator.list()), as: UTF8.self))
    case ("simulator", 2): try streamSimulator(arguments[1])
    case ("desktop", 2): try streamScreen(nil, login: arguments[1])
    case ("app", 3): try streamScreen(arguments[2], login: arguments[1])
    default:
        note(usage)
        exit(2)
    }
} catch {
    note("\(error)")
    exit(1)
}
exit(0)
