import Foundation

/// The background renderer: plays the stereo pair independently of the menu app.
/// Runs as a per-user launchd agent (or a synthetic test process), owns the playback
/// engine, publishes a heartbeat and status, and answers the menu app's commands.
///
/// Exits cleanly (heartbeat `cleanExit`, no output change) on SIGTERM, which is how
/// launchd stops it at logout, shutdown or when background playback is turned off.
/// A start after an unclean exit is recorded; three within two minutes pause
/// playback until the user clicks Start.
@MainActor
public final class RendererService {
    public let paths: ServicePaths
    public let version: String
    public private(set) var model: DisplaysModel!
    private let audio: AudioSystem
    private let store: PreferencesStore
    private let engine: FanOutEngine
    private let diagnostics: () -> [String: Double]?
    private let wall: () -> Date
    private let lock: FileLock
    private var page: HeartbeatPage!
    private var server: ServiceServer?
    private var timer: Timer?
    private var ticks = 0
    private var lastOutput: String?
    private var lastStatus: ServiceStatus?
    public private(set) var tripped = false

    public init(paths: ServicePaths, audio: AudioSystem, store: PreferencesStore, engine: FanOutEngine, version: String,
                diagnostics: @escaping () -> [String: Double]? = { nil }, wall: @escaping () -> Date = Date.init) {
        self.paths = paths
        self.audio = audio
        self.store = store
        self.engine = engine
        self.version = version
        self.diagnostics = diagnostics
        self.wall = wall
        lock = FileLock(paths.rendererLock)
    }

    /// Takes the renderer lock (one renderer per user), records an unclean previous
    /// exit, then starts playback if the pair is selected and opted in.
    public func start() throws {
        try paths.prepare()
        // The guardian probes this lock briefly; retry past a probe.
        var locked = lock.tryLock()
        for _ in 0..<20 where !locked {
            usleep(100_000)
            locked = lock.tryLock()
        }
        guard locked else { throw ServiceError.alreadyRunning("StudioTools renderer") }

        let previous = (try? HeartbeatPage(paths.heartbeat, writable: false))?.snapshot()
        if let previous, !previous.flags.contains(.cleanExit) {
            if CrashLedger(paths.crashLedger).record(wall()) >= CrashLedger.limit {
                try? writePrivateFile(Data(), to: paths.tripped)
            }
        }
        tripped = FileManager.default.fileExists(atPath: paths.tripped.path)
        page = try HeartbeatPage(paths.heartbeat, writable: true)
        page.begin(pid: getpid(), now: HeartbeatPage.now, tripped: tripped)
        engine.attachPulse(page.words)

        model = DisplaysModel(brightness: NoDisplays(), audio: audio, store: store, engine: tripped ? nil : engine, now: wall)
        lastOutput = audio.defaultOutputUID()
        busy { model.syncEngineOrFallBack() }

        let s = ServiceServer(socket: paths.socket) { [weak self] command in
            MainActor.assumeIsolated { self?.handle(command) ?? "err stopping" }
        }
        try s.start()
        server = s
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    /// Marks long but legitimate main-thread work so the guardian doesn't call it a hang.
    private func busy<T>(_ work: () -> T) -> T {
        page.store(.busyUntil, HeartbeatPage.now + 5_000_000_000)
        defer {
            page.store(.mainBeat, HeartbeatPage.now)
            page.store(.busyUntil, 0)
        }
        return work()
    }

    public func tick() {
        page.store(.mainBeat, HeartbeatPage.now)
        ticks += 1
        let output = audio.defaultOutputUID()
        let outputChanged = output != lastOutput
        lastOutput = output
        // Every second, or at once when the output changes: pick up the menu app's
        // settings and start or stop to match.
        if outputChanged || ticks % 4 == 0 || model.waitingForEngine {
            let reloaded = model.reloadPreferences()
            if outputChanged && !reloaded { model.refresh() }
            // A sync already reconciles levels and refreshes the model unless the renderer is paused.
            _ = busy { model.syncEngineOrFallBack() }
            if model.engine == nil { model.audioLevelsChanged() }
        } else {
            model.audioLevelsChanged()
        }
        restoreAfterFallback()
        page.expectIO(model.engineRoute != nil && !model.isSleeping, now: HeartbeatPage.now)
        writeStatus()
    }

    /// Back on StudioTools Stereo after the guardian switched away: undo its level change
    /// on an unrelated output. The pair's speakers are left to the one volume.
    private func restoreAfterFallback() {
        guard model.engineRoute?.source == .native, let record = FallbackRecord.read(paths.fallbackRecord) else { return }
        let pair = Set([model.prefs.left.speakerUID, model.prefs.right.speakerUID].compactMap { $0 } + (model.engineRoute?.speakers ?? []))
        try? FallbackPlanner(audio: audio).restore(record, following: pair)
        unlink(paths.fallbackRecord.path)
    }

    private func writeStatus() {
        let state: ServiceStatus.State = tripped ? .pausedAfterCrashes : model.engineRoute != nil ? .playing : model.waitingForEngine ? .waiting : .idle
        var status = ServiceStatus(state: state, route: model.engineRoute, receivingSound: model.receivingSound,
                                   message: tripped ? "Background playback paused after repeated crashes. Click Start to try again." : model.message,
                                   version: version)
        status.diagnostics = diagnostics()
        status.clicksPlaying = engine.clicksPlaying
        // Rewrite on change, and once a second so readers can tell it's fresh.
        var compare = status
        compare.updated = lastStatus?.updated ?? status.updated
        guard compare != lastStatus || ticks % 4 == 0 else { return }
        try? status.write(paths.status)
        lastStatus = status
    }

    public func handle(_ command: ServiceCommand) -> String {
        page.store(.mainBeat, HeartbeatPage.now)
        defer { tick() }
        switch command {
        case .ping:
            return "ok \(getpid())"
        case .sync:
            model.reloadPreferences()
            let ok = busy { model.syncEngineOrFallBack() }
            return ok ? "ok" : "err \(model.message ?? "Couldn't start stereo playback.")"
        case .start:
            if tripped {
                unlink(paths.tripped.path)
                CrashLedger(paths.crashLedger).clear()
                tripped = false
                page.set(.tripped, false)
                model.replaceEngine(engine)
            }
            model.message = nil
            model.reloadPreferences()
            model.refresh()
            let ok = busy { model.syncEngineOrFallBack() }
            if !ok { return "err \(model.message ?? "Couldn't start stereo playback.")" }
            if model.waitingForEngine { return "ok waiting" }
            return model.engineRoute != nil ? "ok playing" : "ok idle"
        case .stopClicks:
            do { try engine.stopClicks(); return "ok" }
            catch { return "err \(error)" }
        case .testLeft, .testRight, .click:
            model.message = nil
            switch command {
            case .testLeft: model.testChannel(.left)
            case .testRight: model.testChannel(.right)
            default: model.playSyncClick()
            }
            return model.message.map { "err \($0)" } ?? "ok"
        }
    }

    public func willSleep() {
        page.set(.sleeping, true)
        model.systemWillSleep()
        page.expectIO(false, now: HeartbeatPage.now)
        writeStatus()
    }

    public func didWake() {
        busy { model.systemDidWake(settle: 0) }
        page.set(.sleeping, false)
        tick()
    }

    public func devicesChanged() {
        busy { model.devicesChanged() }
        tick()
    }

    /// Clean exit: stop playing, mark it, leave the output alone (launchd starts the
    /// renderer again at next login, or the user turned background playback off).
    public func terminate() {
        timer?.invalidate()
        server?.stop()
        page.expectIO(false, now: HeartbeatPage.now)
        page.set(.cleanExit, true)
        engine.stop()
        try? ServiceStatus(state: .stopping, version: version).write(paths.status)
        lock.unlock()
    }
}

/// The renderer never touches brightness.
final class NoDisplays: BrightnessSystem {
    func displays() -> [DisplayInfo] { [] }
    func brightness(runtimeID: UInt32) -> Double? { nil }
    func setBrightness(_ value: Double, runtimeID: UInt32) throws {}
    func autoBrightnessEnabled(runtimeID: UInt32) -> Bool? { nil }
}

/// Watches the renderer from a separate process and moves sound to real speakers
/// when a selected StudioTools output stops playing (crash, hang, stalled audio).
/// Needs no UI and survives both the menu app and the renderer.
public final class GuardianService {
    public let paths: ServicePaths
    private let audio: AudioSystem
    private let store: PreferencesStore
    private let ownExecutable: String?
    private let lock: FileLock
    private var policy: GuardianPolicy
    private var page: HeartbeatPage?
    private var timer: Timer?
    public var interval: TimeInterval = 0.2
    /// Called after each action (tests, logs).
    public var onAction: ((GuardianAction, FallbackPlanner.Outcome?) -> Void)?

    public init(paths: ServicePaths, audio: AudioSystem, store: PreferencesStore, limits: GuardianPolicy.Limits = .init()) {
        self.paths = paths
        self.audio = audio
        self.store = store
        policy = GuardianPolicy(limits: limits)
        ownExecutable = executablePath(of: getpid())
        lock = FileLock(paths.guardianLock)
    }

    public func start() throws {
        try paths.prepare()
        guard lock.tryLock() else { throw ServiceError.alreadyRunning("StudioTools guardian") }
        log("guardian started (pid \(getpid()))")
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    public func stop() {
        timer?.invalidate()
        lock.unlock()
    }

    public func observe() -> GuardianObservation {
        if page == nil { page = try? HeartbeatPage(paths.heartbeat, writable: false) }
        let prefs = store.load()
        return GuardianObservation(
            uptime: HeartbeatPage.now, wall: Date().timeIntervalSince1970,
            rendererAlive: FileLock.isHeld(paths.rendererLock), heartbeat: page?.snapshot(),
            appOwnedSelected: FallbackPlanner.isAppOwned(audio.defaultOutputUID()),
            optedIn: prefs.stereoPlaybackOptIn,
            tripped: FileManager.default.fileExists(atPath: paths.tripped.path),
            engineHeld: FileLock.isHeld(paths.engineLock))
    }

    public func poll() {
        let action = policy.evaluate(observe())
        switch action {
        case .none:
            return
        case .fallback(let reason):
            let outcome = fallBack(reason)
            onAction?(action, outcome)
        case .fallbackAndStop(let pid, let reason):
            let outcome = fallBack(reason)
            stopHung(pid)
            onAction?(action, outcome)
        }
    }

    private func fallBack(_ reason: String) -> FallbackPlanner.Outcome {
        let outcome = FallbackPlanner(audio: audio).perform(store.load(), reason: reason)
        if case .failed = outcome { policy.noteFallback(succeeded: false) } else { policy.noteFallback(succeeded: true) }
        switch outcome {
        case .notNeeded: log("\(reason) Output already changed; nothing to do.")
        case .switched(let record):
            try? record.write(paths.fallbackRecord)
            log("\(reason) Switched to \(record.target) (volume \(record.originalVolume.map { String(format: "%.3f", $0) } ?? "?") → \(record.appliedVolume.map { String(format: "%.3f", $0) } ?? "unchanged"), muted \(record.appliedMuted.map(String.init) ?? "unchanged")).")
        case .failed(let why): log("\(reason) Couldn't switch: \(why)")
        }
        return outcome
    }

    /// Stops a hung renderer so launchd starts a fresh one, but only if that process is
    /// this same StudioTools executable and still holds the renderer lock.
    private func stopHung(_ pid: Int32) {
        guard pid > 1, pid != getpid(), let ownExecutable, executablePath(of: pid) == ownExecutable,
              FileLock.isHeld(paths.rendererLock) else { return }
        log("Stopping unresponsive renderer \(pid).")
        kill(pid, SIGKILL)
    }

    private func log(_ line: String) {
        let url = paths.guardianLog
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 64 * 1024 { unlink(url.path) }
        let text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        _ = text.withCString { write(fd, $0, strlen($0)) }
        close(fd)
    }
}
