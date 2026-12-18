import CoreAudio
import StudioToolsRT
import Foundation

// Synthetic stand-ins for process-level tests of the background service: real
// separate processes, real mixer, real heartbeat and locks, but no Core Audio
// devices, no capture and no sound. Selected with `--synthetic-world <file>`.

/// The audio "hardware" all test processes share: a JSON file updated under an
/// exclusive lock, with a log of every write.
public struct SyntheticWorld: Codable, Equatable {
    public var devices: [String]
    public var defaultUID: String?
    public var volumes: [String: Double]
    public var mutes: [String: Bool]
    /// "<wall seconds> <pid> <operation>" per write, oldest first.
    public var log: [String] = []
    /// The synthetic source plays silence instead of a signal.
    public var inputSilent = false

    public init(devices: [String], defaultUID: String?, volumes: [String: Double], mutes: [String: Bool]) {
        self.devices = devices
        self.defaultUID = defaultUID
        self.volumes = volumes
        self.mutes = mutes
    }

    static let catalog = [SampleSetup.leftSpeakers, SampleSetup.rightSpeakers, SampleSetup.headphones, SampleSetup.nativeOutput]

    /// Both screens, headphones and the native output, which is selected.
    public static func desk(selected: String? = NativeOutput.uid) -> SyntheticWorld {
        let uids = catalog.map(\.uid)
        var v = Dictionary(uniqueKeysWithValues: uids.map { ($0, 0.8) })
        v[NativeOutput.uid] = 0.5
        return SyntheticWorld(devices: uids, defaultUID: selected, volumes: v, mutes: Dictionary(uniqueKeysWithValues: uids.map { ($0, false) }))
    }

    public func write(_ url: URL) throws { try writePrivateFile(try JSONEncoder().encode(self), to: url) }

    public static func read(_ url: URL) -> SyntheticWorld? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SyntheticWorld.self, from: d)
    }
}

public final class FileBackedAudioSystem: AudioSystem {
    public let url: URL
    public init(_ url: URL) { self.url = url }

    @discardableResult
    private func access<T>(write: Bool, _ body: (inout SyntheticWorld) throws -> T) throws -> T {
        let fd = open(url.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw AudioSystemError.status("Synthetic world", errno) }
        defer { close(fd) }
        flock(fd, write ? LOCK_EX : LOCK_SH)
        defer { flock(fd, LOCK_UN) }
        let size = Int(lseek(fd, 0, SEEK_END))
        var bytes = [UInt8](repeating: 0, count: size)
        _ = pread(fd, &bytes, size, 0)
        var world = try JSONDecoder().decode(SyntheticWorld.self, from: Data(bytes))
        let result = try body(&world)
        if write {
            let out = [UInt8](try JSONEncoder().encode(world))
            ftruncate(fd, 0)
            _ = pwrite(fd, out, out.count, 0)
        }
        return result
    }

    private func read<T>(_ body: (SyntheticWorld) -> T) -> T? { try? access(write: false) { body($0) } }

    /// Changes the world as an outside actor would (the user picking headphones), logged.
    public func mutate(_ op: String, _ body: (inout SyntheticWorld) throws -> Void) throws {
        try access(write: true) { w in
            try body(&w)
            w.log.append(String(format: "%.3f %d %@", Date().timeIntervalSince1970, getpid(), op))
        }
    }

    public func outputs() -> [AudioOutputInfo] {
        read { w in SyntheticWorld.catalog.filter { w.devices.contains($0.uid) } } ?? []
    }
    public func defaultOutputUID() -> String? { read { $0.defaultUID } ?? nil }
    public func setDefaultOutput(uid: String) throws {
        try mutate("default \(uid)") { w in
            guard w.devices.contains(uid) else { throw AudioSystemError.deviceMissing(uid) }
            w.defaultUID = uid
        }
    }
    public func volume(uid: String) -> Double? { read { $0.devices.contains(uid) ? $0.volumes[uid] : nil } ?? nil }
    public func setVolume(_ value: Double, uid: String) throws {
        try mutate("volume \(uid) \(String(format: "%.4f", value))") { $0.volumes[uid] = value }
    }
    public func isMuted(uid: String) -> Bool? { read { $0.devices.contains(uid) ? $0.mutes[uid] : nil } ?? nil }
    public func setMuted(_ muted: Bool, uid: String) throws { try mutate("mute \(uid) \(muted)") { $0.mutes[uid] = muted } }

    public func aggregateExists(uid: String) -> Bool { false }
    public func aggregateSubdevices(uid: String) -> [String]? { nil }
    public func createAggregate(_ plan: AggregatePlan) throws { throw AudioSystemError.status("Synthetic aggregates", -1) }
    public func destroyAggregate(uid: String) throws {}
    public func stereoChannels(uid: String) -> (Int, Int)? { nil }
    public func setStereoChannels(_ channels: (Int, Int), uid: String) throws {}

    public var inputSilent: Bool { read { $0.inputSilent } ?? false }
}

/// Preferences in a JSON file, for test processes (never the user's real defaults).
public final class FilePreferencesStore: PreferencesStore {
    public let url: URL
    public init(_ url: URL) { self.url = url }
    public func load() -> Preferences {
        guard let d = try? Data(contentsOf: url), let p = try? JSONDecoder().decode(Preferences.self, from: d) else { return Preferences() }
        return p
    }
    public func save(_ prefs: Preferences) {
        if let d = try? JSONEncoder().encode(prefs) { try? writePrivateFile(d, to: url) }
    }
}

/// The real `FanOutMixer` driven by a thread paced like an audio device (256-frame
/// callbacks at 48 kHz) with a synthetic source: left +0.1, right −0.1. Counts any
/// callback where a speaker channel carries the wrong side, so isolation is checked
/// on the real render path. Holds the engine lock like the real engine.
public final class SyntheticFanOutEngine: FanOutEngine, @unchecked Sendable {
    public static let sampleRate = 48_000.0
    public static let frames = 256

    private let audio: FileBackedAudioSystem
    private let engineLock: FileLock?
    private var mixer: FanOutMixer?
    private var thread: Thread?
    private let stopFlag = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
    private let done = DispatchSemaphore(value: 0)
    private var pulse: UnsafeMutablePointer<UInt64>?
    private var gain: Float = 0
    private var delay: (Double, Double) = (0, 0)
    /// Callbacks with a speaker channel carrying the wrong side (should stay 0).
    public private(set) var violations = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)

    /// While this file exists the synthetic device stops calling back (a stalled HAL).
    private let stallFile: URL?

    public init(audio: FileBackedAudioSystem, engineLock: URL?, stallFile: URL? = nil) {
        self.audio = audio
        self.stallFile = stallFile
        self.engineLock = engineLock.map(FileLock.init)
        stopFlag.initialize(to: 0)
        violations.initialize(to: 0)
    }

    public var runningRoute: FanOutRoute? { mixer?.route }
    public var receivingSound: Bool { mixer?.receivedSound() ?? false }

    public func attachPulse(_ page: UnsafeMutablePointer<UInt64>?) {
        pulse = page
        mixer?.attachPulse(page)
    }

    public func start(plan: AggregatePlan, source: FanOutSource) throws {
        stop()
        if let engineLock, !engineLock.tryLock() { throw FanOutEngineBusy() }
        let route = FanOutRoute(plan, source: source.kind)
        let m = FanOutMixer(route: route, sampleRate: Self.sampleRate, gain: gain, delay: delay)
        m.attachPulse(pulse)
        mixer = m
        st_store(stopFlag, 0)
        let silent = audio.inputSilent
        let stall = stallFile?.path
        let t = Thread { [stopFlag, violations, done] in
            Self.run(mixer: m, silent: silent, stall: stall, stop: stopFlag, violations: violations)
            done.signal()
        }
        t.qualityOfService = .userInteractive
        t.start()
        thread = t
    }

    public func stop() {
        guard thread != nil else { return }
        st_store(stopFlag, 1)
        done.wait()
        thread = nil
        mixer = nil
        engineLock?.unlock()
    }

    public func setGain(_ gain: Float) {
        self.gain = gain
        mixer?.setGain(gain)
    }

    public func setDelay(left: Double, right: Double) {
        delay = (left, right)
        mixer?.setDelay(leftMilliseconds: left, rightMilliseconds: right)
    }

    public var clicksPlaying: Bool { mixer?.clicksPlaying == true }
    public func stopClicks() { mixer?.stopClicks() }

    public func play(_ signal: TestSignal, plan: AggregatePlan) throws {
        guard let mixer else { throw AudioSystemError.status("Synthetic engine not running", -1) }
        mixer.start(signal)
    }

    private static func run(mixer: FanOutMixer, silent: Bool, stall: String?, stop: UnsafeMutablePointer<UInt64>, violations: UnsafeMutablePointer<UInt64>) {
        let n = frames
        let route = mixer.route
        let input = AudioBufferList.allocate(maximumBuffers: 1)
        let inData = UnsafeMutablePointer<Float>.allocate(capacity: 2 * n)
        for i in 0..<n { inData[2 * i] = silent ? 0 : 0.1; inData[2 * i + 1] = silent ? 0 : -0.1 }
        input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(8 * n), mData: inData)
        let half = route.lanes / 2
        let output = AudioBufferList.allocate(maximumBuffers: 2)
        let outData = UnsafeMutablePointer<Float>.allocate(capacity: route.lanes * n)
        output[0] = AudioBuffer(mNumberChannels: UInt32(half), mDataByteSize: UInt32(4 * half * n), mData: outData)
        output[1] = AudioBuffer(mNumberChannels: UInt32(route.lanes - half), mDataByteSize: UInt32(4 * (route.lanes - half) * n), mData: outData + half * n)
        defer {
            inData.deallocate(); outData.deallocate()
            free(input.unsafeMutablePointer); free(output.unsafeMutablePointer)
        }
        let period = UInt64(Double(n) / sampleRate * 1e9)
        var next = st_uptime_ns()
        var count = 0
        while st_load(stop) == 0 {
            count += 1
            if let stall, count % 16 == 0, access(stall, F_OK) == 0 {
                usleep(20_000)
                next = st_uptime_ns()
                count -= 1
                continue
            }
            mixer.render(input: UnsafePointer(input.unsafeMutablePointer), output: output.unsafeMutablePointer, frames: n)
            // Lane l lives in buffer l / half at channel l % half.
            func sample(_ lane: Int, _ i: Int) -> Float {
                let b = lane / half, c = lane % half, ch = b == 0 ? half : route.lanes - half
                return outData[b * half * n + i * ch + c]
            }
            var bad = false
            for i in stride(from: 0, to: n, by: 32) {
                for l in route.leftTargets where sample(l, i) < 0 { bad = true }
                for r in route.rightTargets where sample(r, i) > 0 { bad = true }
                for lane in 0..<route.lanes where !route.leftTargets.contains(lane) && !route.rightTargets.contains(lane) && sample(lane, i) != 0 { bad = true }
            }
            if bad { _ = st_add(violations, 1) }
            next += period
            let now = st_uptime_ns()
            if next > now { usleep(useconds_t((next - now) / 1000)) } else if now - next > 100_000_000 { next = now }
        }
    }
}
