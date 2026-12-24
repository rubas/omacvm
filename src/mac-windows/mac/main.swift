// omacvm-mac-window: shows a simulator of this Mac in a window of the VM. The VM
// starts it over ssh and talks to it on stdin and stdout.
import Foundation

/// Runs a tool of the Mac and returns what it prints. A failure says why in the
/// tool's own words.
@discardableResult
func run(_ command: String, _ arguments: [String], setting: [String: String] = [:]) throws -> Data {
    let run = Process()
    run.executableURL = URL(fileURLWithPath: command)
    run.arguments = arguments
    run.environment = ProcessInfo.processInfo.environment.merging(setting) { $1 }
    run.standardInput = FileHandle.nullDevice
    let (out, err) = (Pipe(), Pipe())
    (run.standardOutput, run.standardError) = (out, err)
    try run.run()
    // Both at the same time, as a full pipe would stop the tool.
    var complaint = Data()
    let reading = DispatchGroup()
    DispatchQueue.global().async(group: reading) { complaint = err.fileHandleForReading.readDataToEndOfFile() }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    reading.wait()
    run.waitUntilExit()
    guard run.terminationStatus == 0 else {
        let last = String(decoding: complaint, as: UTF8.self).split(whereSeparator: \.isNewline).last
        throw WireError(last.map(String.init) ?? "\(([command] + arguments).joined(separator: " ")) failed")
    }
    return data
}

/// Starts this program again with other arguments.
func become(_ arguments: String...) -> Never {
    var argv: [UnsafeMutablePointer<CChar>?] = ([CommandLine.arguments[0]] + arguments).map { strdup($0) }
    argv.append(nil)
    execv(Bundle.main.executablePath ?? CommandLine.arguments[0], argv)
    note("could not start again: \(String(cString: strerror(errno)))")
    exit(1)
}

func streamSimulator(_ udid: String) -> Never {
    var wait = "0"
    do {
        let source = Simulator.Stream(try Simulator(udid: udid))
        // A lost connection may come back, and then the apps are still open.
        wait = "600"
        if try stream(source, over: Wire(), ended: { become("leave", udid, "0") }) { wait = "0" }
    } catch { note("\(error)") }
    become("leave", udid, wait)
}

let usage = """
omacvm-mac-window apps                  the apps of this Mac, as JSON
omacvm-mac-window app NAME              open one, and stream it on stdin and stdout
omacvm-mac-window simulators            the simulators of this Mac, as JSON
omacvm-mac-window create TYPE           make one, and print its UDID
omacvm-mac-window simulator UDID        start it, and stream it on stdin and stdout
omacvm-mac-window leave UDID SECONDS    shut it down unless somebody opens it before
"""

setvbuf(stdout, nil, _IOLBF, 0)
// The VM sends each argument percent-encoded, so no shell on the way reads it.
let arguments = CommandLine.arguments.dropFirst().map { $0.removingPercentEncoding ?? $0 }
do {
    switch (arguments.first, arguments.count) {
    case ("apps", 1): print(String(decoding: try JSONEncoder().encode(MacApp.list()), as: UTF8.self))
    case ("app", 2): try becomeApp(arguments[1])
    case ("session", 3):
        try takeConnection(arguments[1])
        streamApp(arguments[2])
    case ("simulators", 1): print(String(decoding: try JSONEncoder().encode(Simulator.list()), as: UTF8.self))
    case ("create", 2): print(try Simulator.create(arguments[1]))
    case ("simulator", 2): streamSimulator(arguments[1])
    case ("leave", 3): try Simulator.leave(arguments[1], after: Double(arguments[2]) ?? 0)
    default:
        note(usage)
        exit(2)
    }
} catch {
    note("\(error)")
    exit(1)
}
