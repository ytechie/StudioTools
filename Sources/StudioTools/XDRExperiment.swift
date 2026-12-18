import AppKit
import CoreAudio
import ServiceManagement
import StudioToolsCore
import UniformTypeIdentifiers

@MainActor
func runXDRExperiment(checkOnly: Bool) {
    guard #available(macOS 26, *) else { print("The XDR trial requires macOS 26 or later."); exit(1) }
    let audio = CoreAudioSystem()
    let engine = TapFanOutEngine(audio: audio, paths: checkOnly ? nil : .standard)
    do {
        let playback = try XDRPlayback(audio: audio, engine: engine, timing: UserDefaultsPreferencesStore().load().speakerTiming)
        playback.teamsOnXDROnly = StereoDisplays.savedTeamsPreference(.standard)
        let plan = try playback.plan()
        guard let id = audio.deviceID(uid: playback.master),
              HAL.streamCount(id, scope: kAudioObjectPropertyScopeOutput) == 1,
              audio.defaultOutputUID() == playback.master else {
            throw AudioSystemError.verification("Select Studio Display XDR Speakers as the Mac output. One XDR stream is required.")
        }
        let description = try TapFanOutEngine.xdrTap(uid: playback.master, own: HAL.ownProcessObject(), extra: playback.tapExclusions)
        print("XDR input 1/2. \(FanOutRoute(plan, source: .xdr).summary). Exclusions: \(description.bundleIDs.joined(separator: ", "))")
        if checkOnly { return }
        let trial = XDRMonitor(audio: audio, engine: engine, playback: playback)
        print("Press Control-C to stop.")
        trial.run()
    } catch {
        print("XDR trial: \(error)")
        exit(1)
    }
}

@MainActor
private final class XDRMonitor {
    let audio: CoreAudioSystem
    let engine: TapFanOutEngine
    let playback: XDRPlayback
    private var sleeping = false
    private var stopping = false
    private var updating = false
    var report: (String) -> Void = { print($0) }
    var levelChanged: ((FanOutMixer, Double) -> Void)?
    private weak var configuredMixer: FanOutMixer?
    private var configuredLevel: Double?
    private var lastStatus = ""
    private var frames: UInt64 = 0
    private var lastProgress = ProcessInfo.processInfo.systemUptime
    private var retryAfter = 0.0
    private var nextDeviceCheck = 0.0

    init(audio: CoreAudioSystem, engine: TapFanOutEngine, playback: XDRPlayback) {
        self.audio = audio
        self.engine = engine
        self.playback = playback
    }

    func run() {
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { self.stopping = true }
            source.resume()
            return source
        }
        let center = NSWorkspace.shared.notificationCenter
        let sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                self.sleep()
            }
        }
        let wake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                self.wake()
            }
        }
        defer {
            center.removeObserver(sleep)
            center.removeObserver(wake)
            signals.forEach { $0.cancel() }
            playback.stop()
        }
        audio.observeChanges { [weak self] in self?.devicesChanged() }
        while !stopping {
            update()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
    }

    func sleep() {
        sleeping = true
        if !updating { playback.stop() }
    }

    func wake() {
        sleeping = false
        nextDeviceCheck = 0
        retryAfter = ProcessInfo.processInfo.systemUptime + 1
    }

    func stop() {
        stopping = true
        audio.stopObservingLevels()
        if !updating { playback.stop() }
    }

    func devicesChanged() {
        nextDeviceCheck = 0
        update()
    }

    func update() {
        let now = ProcessInfo.processInfo.systemUptime
        // Building the private aggregate pumps the run loop and can reenter this method.
        guard !updating, !stopping, !sleeping, now >= retryAfter else { return }
        updating = true
        defer {
            if sleeping || stopping { playback.stop() }
            updating = false
        }
        // Notifications drive route changes. Keep a slow rescan for missed events,
        // independent of the callback watchdog and live volume checks.
        let rescan = now >= nextDeviceCheck
        if rescan {
            nextDeviceCheck = now + 10
            audio.observeLevels(uid: playback.master) { [weak self] in self?.update() }
        } else if engine.runningRoute == nil { return }
        let status: String
        do {
            if engine.runningRoute == nil || frames != engine.renderedFrames {
                lastProgress = now
                frames = engine.renderedFrames
            } else if now - lastProgress > 3 {
                throw AudioSystemError.timeout("Waiting for the XDR audio callback")
            }
            status = try playback.update(refreshDevices: rescan)
            if let mixer = engine.measurementMixer, let level = playback.masterLevel,
               configuredMixer !== mixer || configuredLevel != level {
                configuredMixer = mixer
                configuredLevel = level
                levelChanged?(mixer, level)
            }
        } catch {
            playback.stop()
            nextDeviceCheck = 0
            retryAfter = ProcessInfo.processInfo.systemUptime + 5
            status = "Stereo stopped: \(error) Retrying in five seconds."
        }
        if status != lastStatus { report(status); lastStatus = status }
    }
}

@MainActor
final class StereoDisplays: ObservableObject {
    private struct SavedMatch: Codable {
        let profile: SpeakerMatch
        let enabled: Bool
        var adaptive: AdaptiveMatch?
        var target: TargetCurve?

        var selection: TargetCurve {
            guard enabled else { return .original }
            return profile.supportsTargets ? target ?? .matched : .matched
        }
    }
    private struct Calibration {
        let speakers: [String]
        let mic: String
        let volume: Double
        let levels: [Double]?
        var positions: [[FrequencyResponse.Result]] = []
    }
    private static let matchKey = "stereoDisplays.match.v1"
    @Published private var savedMatch: SavedMatch?
    @Published private var calibration: Calibration?
    @Published private(set) var verification: SpeakerMatch.Verification?
    var profile: SpeakerMatch? { savedMatch?.profile }
    var adaptive: AdaptiveMatch? { savedMatch?.adaptive }
    var adaptiveSetup: Bool { calibration?.levels != nil }
    var setupLevels: [Double] { calibration?.levels ?? [] }
    var volumeCurves: [(level: Double, bands: [Int: Double])] {
        if let calibration {
            guard let levels = calibration.levels, let center = calibration.positions.first else { return [] }
            return zip(levels, center).map { level, result in
                (level, Dictionary(uniqueKeysWithValues: result.bands.map { ($0.id, $0.difference) }))
            }
        }
        return adaptive?.anchors.map { ($0.volume, $0.center) } ?? []
    }
    @Published private(set) var currentVolume: Double?
    @Published private(set) var verificationLevel: Double?
    var curve: TargetCurve { calibration == nil ? savedMatch?.selection ?? .original : .original }
    var matched: Bool { curve != .original }
    var sharedCuts: Int {
        guard let active = adaptive?.profile(at: currentVolume ?? profile?.volume ?? 0) ?? profile,
              curve.shapesTone else { return 0 }
        return (active.filters(for: curve).count - active.cuts.count) / 2
    }
    var position: Int? { calibration?.positions.count }
    let measurement: MicrophoneMeasurement
    private static let pairKey = "stereoDisplays.speakers"
    private static let appsKey = "stereoDisplays.exclusions"
    private static let teamsKey = "stereoDisplays.teamsOnXDROnly"
    @Published private(set) var teamsOnXDROnly = true

    static func savedTeamsPreference(_ defaults: UserDefaults) -> Bool {
        defaults.register(defaults: [teamsKey: true])
        return defaults.bool(forKey: teamsKey)
    }
    @Published private(set) var enabled = false
    @Published private(set) var status = ""
    @Published private(set) var waitingForAudio = false
    @Published private(set) var clicksPlaying = false
    @Published private(set) var apps: [String: String] = [:]
    @Published private(set) var login = SMAppService.Status.notRegistered
    @Published var problem: String?
    private let audio = CoreAudioSystem()
    private var monitor: XDRMonitor?
    private var sleeping = false
    private var settings: UserDefaults?

    init(preview: Bool? = nil, exampleMatch: SpeakerMatch? = nil, exampleAdaptive: AdaptiveMatch? = nil) {
        measurement = MicrophoneMeasurement(preview: preview != nil)
        if let preview {
            currentVolume = 0.35
            if let exampleMatch {
                savedMatch = SavedMatch(profile: exampleMatch, enabled: true, adaptive: exampleAdaptive, target: .balanced)
            }
            enabled = preview
            if preview { status = "Stereo · Studio Display left, XDR right" }
            return
        }
        guard #available(macOS 26, *) else { return }
        settings = .standard
        teamsOnXDROnly = Self.savedTeamsPreference(.standard)
        apps = settings?.dictionary(forKey: Self.appsKey) as? [String: String] ?? [:]
        enabled = settings?.data(forKey: Self.pairKey) != nil
        login = SMAppService.mainApp.status
        audio.observeChanges { [weak self] in
            self?.monitor?.devicesChanged()
            self?.measurement.refresh()
        }
    }

    func setEnabled(_ on: Bool, timing: SpeakerTiming) {
        problem = nil
        if !on {
            measurement.cancel()
            cancelMatch()
            savedMatch = nil
            currentVolume = nil
            verification = nil
            stopClicks()
            monitor?.stop()
            monitor = nil
            settings?.removeObject(forKey: Self.pairKey)
            waitingForAudio = false
            enabled = false
            status = ""
            return
        }
        do {
            let engine = TapFanOutEngine(audio: audio)
            let saved = try settings?.data(forKey: Self.pairKey).map {
                try JSONDecoder().decode(XDRPlayback.Speakers.self, from: $0)
            }
            let playback = try XDRPlayback(audio: audio, engine: engine, timing: timing, saved: saved)
            if saved == nil {
                _ = try playback.plan()
                guard audio.defaultOutputUID() == playback.master else {
                    throw AudioSystemError.verification("Choose Studio Display XDR Speakers in Sound, then turn on Stereo Displays.")
                }
                settings?.set(try JSONEncoder().encode(playback.speakers), forKey: Self.pairKey)
            }
            playback.excludedApps = apps.keys.sorted()
            playback.teamsOnXDROnly = teamsOnXDROnly
            let session = XDRMonitor(audio: audio, engine: engine, playback: playback)
            session.report = { [weak self] message in self?.status = message }
            if let data = settings?.data(forKey: Self.matchKey) {
                do {
                    let stored = try JSONDecoder().decode(SavedMatch.self, from: data)
                    guard stored.profile.valid, stored.adaptive.map({ $0.valid && $0.anchors[1] == stored.profile }) ?? true else {
                        throw AudioSystemError.verification("Invalid speaker profile.")
                    }
                    savedMatch = stored.profile.speakers == [playback.follower, playback.master] ? stored : nil
                } catch {
                    savedMatch = nil
                    problem = "Couldn’t load Auto-Match. Using Original. \(error)"
                }
            }
            session.levelChanged = { [weak self] mixer, level in
                guard let self else { return }
                let changedMixer = self.lastMixer !== mixer
                self.lastMixer = mixer
                self.currentVolume = level
                guard self.matched, changedMixer || self.adaptive != nil else { return }
                do { try mixer.setMatch(self.adaptive?.profile(at: level) ?? self.profile, curve: self.curve) }
                catch {
                    self.savedMatch = self.savedMatch.map { SavedMatch(profile: $0.profile, enabled: false, adaptive: $0.adaptive) }
                    self.problem = "Couldn’t restore Auto-Match. Using Original. \(error)"
                }
            }
            monitor = session
            enabled = true
            status = "Starting stereo…"
            if sleeping { session.sleep() } else { session.update() }
        } catch {
            problem = "\(error)"
        }
    }

    func refresh(timing: SpeakerTiming, legacy: Bool, menuVisible: Bool) {
        guard settings != nil else { return }
        if menuVisible {
            let value = SMAppService.mainApp.status
            if login != value { login = value }
        }
        guard enabled else { return }
        if legacy {
            measurement.cancel()
            cancelMatch()
            stopClicks()
            monitor?.stop()
            monitor = nil
            let message = "Stop the previous stereo pair and turn off background playback to resume."
            if status != message { status = message }
            return
        }
        if monitor == nil, problem == nil { setEnabled(true, timing: timing) }
        monitor?.playback.timing = timing
        monitor?.update()
        if clicksPlaying && monitor?.engine.clicksPlaying != true { clicksPlaying = false }
        guard menuVisible else { return }
        let waiting = monitor?.engine.runningRoute != nil && monitor?.engine.receivingSound == false
        if waiting != waitingForAudio { waitingForAudio = waiting }
    }

    func sleep() { sleeping = true; stopClicks(); monitor?.sleep(); measurement.cancel(shuttingDown: true) }
    func wake() { sleeping = false; monitor?.wake() }
    func quit() { monitor?.stop(); measurement.cancel(shuttingDown: true) }

    private weak var lastMixer: FanOutMixer?
    private func activeProfile(_ saved: SavedMatch?) -> SpeakerMatch? {
        guard let saved, saved.enabled else { return nil }
        let level = audio.volume(uid: saved.profile.speakers[1]) ?? saved.profile.volume
        return saved.adaptive?.profile(at: level) ?? saved.profile
    }

    private func save(_ profile: SpeakerMatch, curve: TargetCurve, adaptive: AdaptiveMatch? = nil) throws {
        guard let settings else { throw AudioSystemError.verification("Settings unavailable.") }
        let saved = SavedMatch(profile: profile, enabled: curve != .original, adaptive: adaptive, target: curve)
        let data = try JSONEncoder().encode(saved)
        try monitor?.engine.measurementMixer?.setMatch(activeProfile(saved), curve: saved.selection)
        settings.set(data, forKey: Self.matchKey)
        guard settings.data(forKey: Self.matchKey) == data else {
            try monitor?.engine.measurementMixer?.setMatch(matched ? activeProfile(savedMatch) : nil, curve: self.curve)
            throw AudioSystemError.verification("Couldn’t save Auto-Match.")
        }
        savedMatch = saved
        verification = nil
    }

    func selectCurve(_ target: TargetCurve) {
        guard !measurement.running, calibration == nil, let profile else { return }
        guard !target.shapesTone || profile.supportsTargets else {
            problem = "Run Auto-Match again to measure shared peaks."
            return
        }
        do { try save(profile, curve: target, adaptive: adaptive); problem = nil }
        catch { problem = "\(error)" }
    }

    func cancelMatch() {
        guard calibration != nil else { return }
        measurement.cancel()
        calibration = nil
        if matched {
            do { try monitor?.engine.measurementMixer?.setMatch(activeProfile(savedMatch), curve: curve) }
            catch { problem = "\(error)" }
        }
    }

    func matchStep(timing: SpeakerTiming, levels: [Double]? = nil) {
        guard !measurement.running else { return }
        guard let monitor, let mixer = monitor.engine.measurementMixer,
              let volume = audio.volume(uid: monitor.playback.master), volume > 0 else {
            problem = "Select the XDR and set an audible volume before matching."
            return
        }
        do {
            if calibration == nil {
                if let levels {
                    _ = try SweepVolume(audio: audio, speakers: mixer.route.speakers, levels: levels)
                }
                try mixer.setMatch(nil)
                calibration = Calibration(speakers: mixer.route.speakers, mic: measurement.selected, volume: volume, levels: levels)
                verification = nil
            }
            guard let run = calibration, run.speakers == mixer.route.speakers,
                  run.mic == measurement.selected, run.levels != nil || abs(run.volume - volume) < 0.005 else {
                throw AudioSystemError.verification("Use the original mic and volume, or cancel and restart Auto-Match.")
            }
            problem = nil
            monitor.playback.timing = timing
            measurement.start(engine: monitor.engine, timing: timing, mode: .response,
                              expectedVolume: run.volume, levels: run.levels) { [weak self] result in
                guard let self, var current = self.calibration else { throw CancellationError() }
                guard monitor.engine.measurementMixer === mixer else {
                    throw AudioSystemError.verification("Stereo restarted. Repeat this position.")
                }
                current.positions.append(result)
                if current.positions.count < 3 {
                    self.calibration = current
                    return
                }
                if let levels = current.levels {
                    let fitted = try AdaptiveMatch.fit(current.positions, levels: levels, speakers: current.speakers,
                                                       mic: current.mic, rate: mixer.sampleRate)
                    let profile = fitted.anchors[1]
                    try self.save(profile, curve: profile.supportsTargets ? .balanced : .matched, adaptive: fitted)
                } else {
                    let profile = try SpeakerMatch.fit(current.positions.map { $0[0] }, speakers: current.speakers,
                                                       microphone: current.mic, volume: current.volume, rate: mixer.sampleRate)
                    try self.save(profile, curve: profile.supportsTargets ? .balanced : .matched)
                }
                self.calibration = nil
            }
        } catch { problem = "\(error)" }
    }

    func measure(timing: SpeakerTiming, mode: MicrophoneMeasurement.Mode = .timing, verify: Bool = false,
                 verifyLevel: Double? = nil) {
        guard let monitor, monitor.engine.runningRoute != nil else {
            problem = "Select the XDR and wait for stereo before measuring."
            return
        }
        problem = nil
        monitor.playback.timing = timing
        var reference: SpeakerMatch?
        if verify, let profile {
            let choices = adaptive?.anchors ?? [profile]
            guard matched, measurement.selected == profile.microphone,
                  let level = audio.volume(uid: monitor.playback.master),
                  let selected = choices.first(where: { anchor in
                      if let verifyLevel { return anchor.volume == verifyLevel && verifyLevel <= level + 0.00001 }
                      return abs(level - anchor.volume) < 0.005
                  }) else {
                let levels = choices.map { "\(Int(($0.volume * 100).rounded()))%" }.joined(separator: ", ")
                problem = "Use the original mic and a calibrated volume: \(levels)."
                return
            }
            reference = selected
        }
        if mode == .response { verification = nil }
        measurement.start(engine: monitor.engine, timing: timing, mode: mode, curve: curve,
                          expectedVolume: reference?.volume, levels: verifyLevel.map { [$0] }) { [weak self] result in
            if let reference, let self {
                self.verification = try reference.verify(result[0])
                self.verificationLevel = reference.volume
            }
        }
    }

    func updateTiming(_ timing: SpeakerTiming) {
        monitor?.playback.timing = timing
    }

    func stopClicks() {
        monitor?.engine.stopClicks()
        if clicksPlaying { clicksPlaying = false }
    }

    func play(_ signal: TestSignal, timing: SpeakerTiming) {
        guard let monitor, monitor.engine.runningRoute != nil else {
            problem = "Select the XDR and wait for stereo before testing."
            return
        }
        do {
            monitor.playback.timing = timing
            try monitor.engine.play(signal, plan: monitor.playback.plan())
            clicksPlaying = monitor.engine.clicksPlaying
            problem = nil
        } catch { problem = "\(error)" }
    }

    func setTeamsOnXDROnly(_ on: Bool) {
        guard on != teamsOnXDROnly, !measurement.running else { return }
        settings?.set(on, forKey: Self.teamsKey)
        teamsOnXDROnly = on
        monitor?.playback.teamsOnXDROnly = on
        monitor?.devicesChanged()
    }

    func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Use XDR Only"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let id = Bundle(url: url)?.bundleIdentifier, id != "local.StudioTools" else {
            problem = "Choose an app with a bundle ID that isn’t already excluded."
            return
        }
        guard !XDRPlayback.teamsExclusions.contains(id) else {
            problem = "Use the Teams checkbox to control Teams and its audio helpers."
            return
        }
        apps[id] = url.deletingPathExtension().lastPathComponent
        saveApps()
    }

    func remove(_ id: String) {
        apps.removeValue(forKey: id)
        saveApps()
    }

    private func saveApps() {
        problem = nil
        settings?.set(apps, forKey: Self.appsKey)
        monitor?.playback.excludedApps = apps.keys.sorted()
        monitor?.devicesChanged()
    }

    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            problem = nil
        } catch { problem = "Couldn’t change Launch at login: \(error.localizedDescription)" }
        login = SMAppService.mainApp.status
    }
}
