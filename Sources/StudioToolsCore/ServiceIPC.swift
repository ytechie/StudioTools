import Foundation
import StudioToolsRT

/// Commands the menu app may send the background renderer. A fixed list of short
/// words: no arguments, no audio, nothing run through a shell.
public enum ServiceCommand: String, CaseIterable, Sendable {
    case ping
    /// Reload preferences and start or stop playback to match them.
    case sync
    /// The user clicked Start: clear a crash pause, then sync and report the result.
    case start
    case testLeft = "test-left"
    case testRight = "test-right"
    case click
    case stopClicks = "stop-clicks"

    public static let maxLength = 64
    public static let maxReply = 512
}

/// Unix-domain socket in the private service folder. Only connections from this
/// user *and* this same StudioTools executable are served; every other peer is
/// dropped without reading.
public final class ServiceServer: @unchecked Sendable {
    public typealias Handler = (ServiceCommand) -> String

    private let path: String
    private let handler: Handler
    private let allowedExecutable: String?
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "local.StudioTools.service.ipc")
    /// Peers turned away, for tests and diagnostics.
    public private(set) var rejected = 0

    /// `handler` runs on the main queue. `allowedExecutable` nil means "this process's own".
    public init(socket: URL, allowedExecutable: String? = nil, handler: @escaping Handler) {
        path = socket.path
        self.handler = handler
        self.allowedExecutable = allowedExecutable ?? executablePath(of: getpid())
    }

    deinit { stop() }

    public func start() throws {
        unlink(path)
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw ServiceError.io("Creating the command socket", errno) }
        _ = fcntl(s, F_SETFD, FD_CLOEXEC)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); throw ServiceError.io("Command socket path", ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.utf8CString.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let old = umask(0o077)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(old)
        guard bound == 0, chmod(path, 0o600) == 0, listen(s, 8) == 0 else {
            let code = errno
            close(s)
            throw ServiceError.io("Opening the command socket", code)
        }
        fd = s
        let src = DispatchSource.makeReadSource(fileDescriptor: s, queue: queue)
        src.setEventHandler { [weak self] in self?.accept() }
        src.resume()
        source = src
    }

    public func stop() {
        source?.cancel()
        source = nil
        if fd >= 0 { close(fd); fd = -1; unlink(path) }
    }

    private func accept() {
        let c = Darwin.accept(fd, nil, nil)
        guard c >= 0 else { return }
        _ = fcntl(c, F_SETFD, FD_CLOEXEC)
        var nosig: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        guard peerAllowed(c) else {
            rejected += 1
            close(c)
            return
        }
        setTimeout(c, seconds: 1)
        guard let line = readLine(c, limit: ServiceCommand.maxLength), let command = ServiceCommand(rawValue: line) else {
            send(c, "err unknown command")
            close(c)
            return
        }
        var reply = "err no reply"
        DispatchQueue.main.sync { reply = handler(command) }
        send(c, reply)
        close(c)
    }

    private func peerAllowed(_ c: Int32) -> Bool { peerIs(c, executable: allowedExecutable) }

    private func send(_ c: Int32, _ text: String) {
        let data = Array((String(text.prefix(ServiceCommand.maxReply - 1)) + "\n").utf8)
        _ = data.withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
    }
}

/// The connected peer runs as this user from exactly `executable`.
func peerIs(_ c: Int32, executable: String?) -> Bool {
    var uid = uid_t(0), gid = gid_t(0)
    guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else { return false }
    let pid = st_peer_pid(c)
    guard pid > 0, let executable, let peer = executablePath(of: pid) else { return false }
    return peer == executable
}

func setTimeout(_ fd: Int32, seconds: Double) {
    var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1e6))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
}

/// Reads up to a newline; nil if longer than `limit`, timed out or closed early.
func readLine(_ fd: Int32, limit: Int) -> String? {
    var bytes: [UInt8] = []
    var byte: UInt8 = 0
    while bytes.count <= limit {
        let n = read(fd, &byte, 1)
        guard n == 1 else { return nil }
        if byte == UInt8(ascii: "\n") { return String(decoding: bytes, as: UTF8.self) }
        bytes.append(byte)
    }
    return nil
}

public enum ServiceClient {
    /// Sends one command and returns the renderer's reply (`ok…` or `err…`). Only talks
    /// to a renderer running as this user from this same StudioTools executable.
    public static func send(_ command: ServiceCommand, socket: URL, timeout: Double = 2) throws -> String {
        let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { throw ServiceError.io("Connecting to the renderer", errno) }
        defer { close(s) }
        var nosig: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        setTimeout(s, seconds: timeout)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = socket.path
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw ServiceError.io("Command socket path", ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            path.utf8CString.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { throw ServiceError.io("Connecting to the renderer", errno) }
        guard peerIs(s, executable: executablePath(of: getpid())) else { throw ServiceError.io("Checking the renderer's identity", EPERM) }
        let line = Array((command.rawValue + "\n").utf8)
        guard line.withUnsafeBytes({ write(s, $0.baseAddress, $0.count) }) == line.count else {
            throw ServiceError.io("Sending to the renderer", errno)
        }
        guard let reply = readLine(s, limit: ServiceCommand.maxReply) else {
            throw ServiceError.io("Waiting for the renderer", errno == 0 ? ETIMEDOUT : errno)
        }
        return reply
    }
}
