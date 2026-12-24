// macOS gives its permissions to apps, and what ssh starts has none. So an app's
// window comes from our own app bundle, which the Mac starts for its user, and this
// hands it the connection.
import AppKit

private func address(_ path: String) -> sockaddr_un {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8.prefix($0.count - 1)) }
    return address
}

private func with<T>(_ address: sockaddr_un, _ call: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
}

/// Starts this program as an app with these arguments and our stdin, stdout and
/// stderr, and ends when it does.
func becomeApp(_ arguments: String...) throws -> Never {
    var folder = Array((NSTemporaryDirectory() + "omacvm.XXXXXX").utf8CString)
    guard mkdtemp(&folder) != nil else { throw WireError("no temporary folder: \(String(cString: strerror(errno)))") }
    let place = String(cString: folder), path = place + "/s"
    defer { try? FileManager.default.removeItem(atPath: place) }
    let door = socket(AF_UNIX, SOCK_STREAM, 0)
    guard with(address(path), { bind(door, $0, $1) }) == 0, listen(door, 1) == 0 else { throw WireError("no socket: \(String(cString: strerror(errno)))") }
    do { try run("/usr/bin/open", ["-n", "-g", "-a", Bundle.main.bundlePath, "--args", "session", path] + arguments) } catch {
        throw WireError("\(NSUserName()) isn't logged in at the Mac's screen. Log in there first, then try again.")
    }
    var ready = pollfd(fd: door, events: Int16(POLLIN), revents: 0)
    guard poll(&ready, 1, 20_000) == 1 else { throw WireError("\(NSUserName()) isn't logged in at the Mac's screen. Log in there first, then try again.") }
    let app = accept(door, nil, nil)
    var (user, group) = (uid_t(0), gid_t(0))
    guard app >= 0, getpeereid(app, &user, &group) == 0, user == getuid(), mw_send_fds(app, [0, 1, 2]) == 0 else { throw WireError("the app did not answer") }
    try? FileManager.default.removeItem(atPath: place)
    // Nothing comes, and it ends with the app.
    var byte = UInt8(0)
    while read(app, &byte, 1) > 0 || errno == EINTR {}
    exit(0)
}

/// The other end: takes over the connection.
func takeConnection(_ path: String) throws {
    let door = socket(AF_UNIX, SOCK_STREAM, 0)
    guard with(address(path), { connect(door, $0, $1) }) == 0 else { throw WireError("nobody waits for this app") }
    var fds: [Int32] = [-1, -1, -1]
    guard mw_receive_fds(door, &fds) == 0 else { throw WireError("no connection came") }
    for (to, fd) in fds.enumerated() {
        dup2(fd, Int32(to))
        close(fd)
    }
}

/// Shows an app of this Mac until its last window closes or the VM goes away.
func streamApp(_ name: String) -> Never {
    let wire = Wire()
    func end(_ reason: String) -> Never {
        wire.send(.bye, reason)
        exit(0)
    }
    NSApplication.shared.setActivationPolicy(.accessory)
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    if session?["CGSSessionScreenIsLocked"] as? Bool == true { end("The Mac's screen is locked. Unlock it, then try again.") }
    let missing = MacApp.missing()
    if !missing.isEmpty {
        MacApp.ask()
        // macOS takes the wish down only while the app runs.
        sleep(2)
        end("The Mac needs permission once. On its screen, open System Settings > Privacy & Security and switch on OmacVM Mac Windows in \(missing.joined(separator: " and in ")). Then try again.")
    }
    Task { @MainActor in
        do {
            let app = try await MacApp.open(name)
            Thread.detachNewThread {
                do { _ = try stream(app, over: wire, ended: { app.release(); exit(0) }) } catch { note("\(error)") }
                app.release()
                exit(0)
            }
        } catch { end(error is WireError ? "\(error)" : "\(name) does not open: \(error.localizedDescription)") }
    }
    NSApplication.shared.run()
    exit(0)
}
