import Foundation
import StudioToolsRT

/// Files shared by the menu app, the background renderer and the guardian. All live
/// in one directory only this user can open (0700); files are 0600. Nothing here
/// holds audio: only state, locks, a heartbeat page and a command socket.
public struct ServicePaths: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    /// ~/Library/Application Support/StudioTools/Service
    public static var standard: ServicePaths {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ServicePaths(directory: base.appendingPathComponent("StudioTools/Service", isDirectory: true))
    }

    private func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    /// Held by the running renderer for its whole life. Free means no renderer.
    public var rendererLock: URL { file("renderer.lock") }
    public var guardianLock: URL { file("guardian.lock") }
    /// Held by whichever process is playing the pair, so two never play at once.
    public var engineLock: URL { file("engine.lock") }
    public var heartbeat: URL { file("heartbeat") }
    public var socket: URL { file("renderer.sock") }
    public var status: URL { file("status.json") }
    public var crashLedger: URL { file("crashes.json") }
    /// Present after repeated renderer crashes: the renderer stays idle until Start.
    public var tripped: URL { file("paused-after-crashes") }
    public var fallbackRecord: URL { file("fallback.json") }
    public var guardianLog: URL { file("guardian.log") }

    /// Creates the directory (0700) and refuses one that is a symlink or not ours.
    public func prepare() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var st = stat()
        guard lstat(directory.path, &st) == 0 else { throw ServiceError.unsafeDirectory(directory.path) }
        guard st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid() else { throw ServiceError.unsafeDirectory(directory.path) }
        if st.st_mode & 0o077 != 0 { chmod(directory.path, 0o700) }
        guard directory.path.utf8.count < 90 else { throw ServiceError.unsafeDirectory("\(directory.path) (path too long for a socket)") }
    }
}

public enum ServiceError: Error, CustomStringConvertible {
    case unsafeDirectory(String)
    case alreadyRunning(String)
    case io(String, Int32)
    case invalid(String)

    public var description: String {
        switch self {
        case .unsafeDirectory(let p): return "StudioTools won't use \(p): it isn't a private folder owned by you."
        case .alreadyRunning(let what): return "Another \(what) is already running."
        case .io(let what, let code): return "\(what) failed (\(String(cString: strerror(code))))."
        case .invalid(let why): return why
        }
    }
}

/// Writes `data` with mode 0600 via a temporary file and rename, so readers never
/// see a partial file.
public func writePrivateFile(_ data: Data, to url: URL) throws {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw ServiceError.io("Writing \(url.lastPathComponent)", errno) }
    let ok = data.withUnsafeBytes { buf in buf.count == 0 || write(fd, buf.baseAddress, buf.count) == buf.count }
    close(fd)
    guard ok, rename(tmp.path, url.path) == 0 else {
        let code = errno
        unlink(tmp.path)
        throw ServiceError.io("Writing \(url.lastPathComponent)", code)
    }
}

/// Exclusive advisory lock (`flock`). The kernel releases it when the holder exits,
/// even on a crash or SIGKILL, so a free lock reliably means the holder is gone.
public final class FileLock: @unchecked Sendable {
    public let path: String
    private var fd: Int32 = -1

    public init(_ url: URL) { path = url.path }
    deinit { unlock() }

    public var isLocked: Bool { fd >= 0 }

    /// Takes the lock without waiting. False if another open file holds it.
    public func tryLock() -> Bool {
        if fd >= 0 { return true }
        let f = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard f >= 0 else { return false }
        // `isHeld` probes hold the lock for microseconds; don't mistake one for an owner.
        var attempts = 0
        while flock(f, LOCK_EX | LOCK_NB) != 0 {
            attempts += 1
            guard attempts < 4 else { close(f); return false }
            usleep(2_000)
        }
        fd = f
        return true
    }

    public func unlock() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    /// Someone (any process, including this one through another open) holds it.
    public static func isHeld(_ url: URL) -> Bool {
        let f = open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard f >= 0 else { return false }
        defer { close(f) }
        if flock(f, LOCK_EX | LOCK_NB) == 0 { flock(f, LOCK_UN); return false }
        return true
    }
}

/// Shared-memory heartbeat the renderer writes and the guardian and menu app read.
/// One page of 64-bit words updated with lock-free atomics; the audio callback writes
/// the I/O words (`st_pulse`), the renderer's main thread the rest. Times use the
/// uptime clock, which stops during sleep.
public final class HeartbeatPage: @unchecked Sendable {
    public enum Word: Int {
        case magic, pid, mainBeat, flags, ioFrames, ioBeat, callbacks, maxGap
        /// The renderer is doing slow, legitimate work (starting playback) until then.
        case busyUntil
    }

    public struct Flags: OptionSet, Sendable {
        public let rawValue: UInt64
        public init(rawValue: UInt64) { self.rawValue = rawValue }
        /// The renderer is playing the pair, so audio callbacks should be arriving.
        public static let expectingIO = Flags(rawValue: 1)
        public static let sleeping = Flags(rawValue: 2)
        /// The renderer exited on purpose (Stop, logout, shutdown, update).
        public static let cleanExit = Flags(rawValue: 4)
        public static let tripped = Flags(rawValue: 8)
    }

    public struct Snapshot: Equatable, Sendable {
        public var pid: Int32
        public var mainBeat: UInt64
        public var flags: Flags
        public var ioFrames: UInt64
        public var ioBeat: UInt64
        public var callbacks: UInt64
        public var maxGap: UInt64
        public var busyUntil: UInt64 = 0
    }

    static let magicValue: UInt64 = 0x5354_5245_4E44_0001 // "STREND" v1
    static let size = 4096

    public let words: UnsafeMutablePointer<UInt64>
    private let writable: Bool

    /// The renderer opens it writable (creating it); others read only.
    public init(_ url: URL, writable: Bool) throws {
        self.writable = writable
        let fd = writable ? open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600) : open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ServiceError.io("Opening the heartbeat", errno) }
        defer { close(fd) }
        if writable {
            fchmod(fd, 0o600)
            guard ftruncate(fd, off_t(Self.size)) == 0 else { throw ServiceError.io("Sizing the heartbeat", errno) }
        } else {
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size >= Self.size else { throw ServiceError.io("Reading the heartbeat", EINVAL) }
        }
        let p = mmap(nil, Self.size, writable ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, 0)
        guard let p, p != MAP_FAILED else { throw ServiceError.io("Mapping the heartbeat", errno) }
        words = p.assumingMemoryBound(to: UInt64.self)
    }

    deinit { munmap(words, Self.size) }

    public func load(_ w: Word) -> UInt64 { st_load(words + w.rawValue) }
    public func store(_ w: Word, _ v: UInt64) { precondition(writable); st_store(words + w.rawValue, v) }

    public var flags: Flags { Flags(rawValue: load(.flags)) }
    public func set(_ f: Flags, _ on: Bool) {
        var current = flags
        if on { current.insert(f) } else { current.remove(f) }
        store(.flags, current.rawValue)
    }

    /// Nil when nothing valid has been written yet.
    public func snapshot() -> Snapshot? {
        guard load(.magic) == Self.magicValue else { return nil }
        return Snapshot(pid: Int32(truncatingIfNeeded: load(.pid)), mainBeat: load(.mainBeat), flags: flags,
                        ioFrames: load(.ioFrames), ioBeat: load(.ioBeat), callbacks: load(.callbacks), maxGap: load(.maxGap), busyUntil: load(.busyUntil))
    }

    /// Start of a new renderer life: own pid, fresh beats, `cleanExit` cleared.
    public func begin(pid: Int32, now: UInt64, tripped: Bool) {
        store(.pid, UInt64(UInt32(bitPattern: pid)))
        store(.mainBeat, now)
        store(.ioBeat, 0)
        store(.ioFrames, 0)
        store(.callbacks, 0)
        store(.maxGap, 0)
        store(.busyUntil, 0)
        store(.flags, tripped ? Flags.tripped.rawValue : 0)
        store(.magic, Self.magicValue)
    }

    /// Audio callbacks are expected from now on; the first one gets `grace` to arrive.
    public func expectIO(_ on: Bool, now: UInt64, grace: UInt64 = 1_000_000_000) {
        if on, !flags.contains(.expectingIO) {
            store(.ioBeat, now + grace)
            store(.maxGap, 0)
        }
        set(.expectingIO, on)
    }

    public static var now: UInt64 { st_uptime_ns() }
}

/// What the renderer is doing, for the menu app (written about once a second and on
/// every change). Contains no audio.
public struct ServiceStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case idle, playing, waiting, pausedAfterCrashes, stopping
    }
    public var state: State
    public var route: FanOutRoute?
    public var receivingSound: Bool
    public var clicksPlaying: Bool?
    public var message: String?
    /// Set only by synthetic test renderers (for example isolation violations).
    public var diagnostics: [String: Double]?
    public var pid: Int32
    public var version: String
    public var updated: Date

    public init(state: State, route: FanOutRoute? = nil, receivingSound: Bool = false, message: String? = nil, pid: Int32 = getpid(), version: String, updated: Date = Date()) {
        self.state = state
        self.route = route
        self.receivingSound = receivingSound
        self.message = message
        self.pid = pid
        self.version = version
        self.updated = updated
    }

    public static func read(_ url: URL) -> ServiceStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder.decode(ServiceStatus.self, from: data)
    }

    public func write(_ url: URL) throws { try writePrivateFile(try Self.encoder.encode(self), to: url) }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }()
}

/// Times of recent renderer crashes. Three within two minutes pause background
/// playback (`ServicePaths.tripped`) until the user clicks Start.
public struct CrashLedger {
    public static let limit = 3
    public static let window: TimeInterval = 120
    public let url: URL

    public init(_ url: URL) { self.url = url }

    public func times() -> [Date] {
        guard let data = try? Data(contentsOf: url), let t = try? JSONDecoder().decode([Double].self, from: data) else { return [] }
        return t.map(Date.init(timeIntervalSince1970:))
    }

    /// Records a crash at `now`; returns how many fall inside the window.
    @discardableResult
    public func record(_ now: Date) -> Int {
        let recent = (times() + [now]).filter { now.timeIntervalSince($0) <= Self.window }.suffix(10)
        try? writePrivateFile(try JSONEncoder().encode(recent.map(\.timeIntervalSince1970)), to: url)
        return recent.count
    }

    public func clear() { unlink(url.path) }
}

/// Executable path of a process, for confirming an IPC peer or a process to stop is
/// StudioTools itself.
public func executablePath(of pid: Int32) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(ST_PATH_MAX))
    guard st_pid_path(pid, &buffer, Int32(buffer.count)) > 0 else { return nil }
    return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
}
