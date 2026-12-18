import Combine
import Foundation

/// State and actions for the Displays feature. Reads are side-effect free;
/// every hardware write is the direct result of a user action or of mirroring
/// a brightness change the user made on one of the linked displays.
@MainActor
public final class DisplaysModel: ObservableObject {
    public let brightnessSystem: BrightnessSystem
    public let audio: AudioSystem
    public let store: PreferencesStore
    /// Copies each stereo side to both front speakers of its screen. Optional so
    /// tests and previews can run without one. The menu app swaps it for a proxy to
    /// the background renderer when background playback is on.
    public private(set) var engine: FanOutEngine?
    public let pair: StereoPairController
    public let volume: SharedVolume
    private let now: () -> Date

    @Published public private(set) var prefs: Preferences
    @Published public private(set) var displays: [DisplayInfo] = []
    @Published public private(set) var outputs: [AudioOutputInfo] = []
    @Published public private(set) var left = SideAssignment()
    @Published public private(set) var right = SideAssignment()
    @Published public private(set) var brightness: [DisplayKey: Double] = [:]
    @Published public private(set) var autoBrightnessDisplays: [String] = []
    @Published public private(set) var brightnessTrial: BrightnessTrial?
    @Published public private(set) var trialProblem: String?
    @Published public private(set) var pairState: StereoPairState = .unassigned
    @Published public private(set) var volumeReading: SharedVolume.Reading?
    /// The StudioTools Stereo virtual output is installed.
    @Published public private(set) var nativeInstalled = false
    /// The pair uses the native output (system volume, mute and keys work natively).
    @Published public private(set) var usesNative = false
    @Published public private(set) var defaultOutputName: String?
    /// Edits (swap, speakers) the running stereo pair doesn't use yet.
    @Published public private(set) var pendingChanges: [String] = []
    /// Route the fan-out engine is playing, nil when stopped.
    @Published public private(set) var engineRoute: FanOutRoute?
    /// Apps' sound reached the engine in the last few seconds.
    @Published public private(set) var receivingSound = false
    @Published public private(set) var clicksPlaying = false
    @Published public var message: String?
    @Published public private(set) var paused = false
    /// Another StudioTools process is playing the pair; this one starts when it stops.
    @Published public private(set) var waitingForEngine = false
    /// Playback failed and no safe output could be selected yet; retried with backoff.
    @Published public private(set) var recoveryPending = false
    public static let maxRecoveryAttempts = 5
    private var recoveryAttempts = 0
    private var nextRecoveryAt: Date?
    private var speakerRetryAt: Date?
    private var speakerProblem: String?

    private var linker: BrightnessLinker
    private var resumeAt: Date?
    private var sleeping = false
    /// What the store held after this model last loaded or saved, so a reload only
    /// picks up changes made by another process.
    private var storeSnapshot: Preferences

    public init(brightness: BrightnessSystem, audio: AudioSystem, store: PreferencesStore, engine: FanOutEngine? = nil, now: @escaping () -> Date = Date.init) {
        brightnessSystem = brightness
        self.audio = audio
        self.store = store
        self.engine = engine
        self.now = now
        pair = StereoPairController(audio: audio)
        volume = SharedVolume(audio: audio)
        let loaded = store.load()
        prefs = loaded
        storeSnapshot = loaded
        linker = BrightnessLinker(displays: [])
        refresh()
    }

    /// Writes only the settings this model changed since it last loaded or saved,
    /// keeping anything another StudioTools process (menu app or renderer) saved
    /// meanwhile, and adopts the merged result.
    private func save() {
        let merged = Preferences.merge(base: storeSnapshot, mine: prefs, theirs: store.load())
        store.save(merged)
        prefs = merged
        storeSnapshot = store.load()
    }

    /// The renderer marks its sleep in the heartbeat so the guardian waits.
    public var isSleeping: Bool { sleeping }

    /// Picks up preferences another StudioTools process saved (the menu app or the
    /// background renderer). Returns true if anything changed; the caller decides
    /// whether to sync playback.
    @discardableResult
    public func reloadPreferences() -> Bool {
        let stored = store.load()
        guard stored != storeSnapshot else { return false }
        storeSnapshot = stored
        prefs = stored
        linker.reset()
        refresh()
        return true
    }

    /// Swaps the playback engine (in-process ↔ background renderer). The old one is
    /// stopped first so two never play at once.
    public func replaceEngine(_ newEngine: FanOutEngine?) {
        if clicksPlaying { stopSyncClicks() }
        engine?.stop()
        engine = newEngine
        waitingForEngine = false
        readAudio()
    }

    // MARK: Derived

    public func display(_ side: Side) -> DisplayInfo? {
        let key = side == .left ? left.display : right.display
        return displays.first { $0.key == key }
    }

    public func speaker(_ side: Side) -> AudioOutputInfo? {
        let uid = side == .left ? left.speakerUID : right.speakerUID
        return outputs.first { $0.uid == uid }
    }

    public var candidateDisplays: [DisplayInfo] { PairingAdvisor.candidateDisplays(displays) }
    public var candidateSpeakers: [AudioOutputInfo] { PairingAdvisor.candidateSpeakers(outputs) }

    public var linkedKeys: [DisplayKey] {
        guard let l = left.display, let r = right.display, l != r else { return [] }
        return [l, r]
    }

    public var canLinkBrightness: Bool {
        linkedKeys.count == 2 && linkedKeys.allSatisfy { k in displays.contains { $0.key == k && $0.canChangeBrightness } }
    }

    public var calibration: BrightnessCalibration? { linker.calibration }

    public var calibrationScreens: (studio: DisplayInfo, xdr: DisplayInfo)? {
        let pair = displays.filter { linkedKeys.contains($0.key) && !$0.isBuiltin }
        guard canLinkBrightness, pair.count == 2,
              let studio = pair.first(where: { $0.name == "Studio Display" }),
              let xdr = pair.first(where: { $0.name == "Studio Display XDR" }) else { return nil }
        return (studio, xdr)
    }

    public var sharedBrightness: Double? {
        if let c = calibration, let studio = brightness[c.studio], let xdr = brightness[c.xdr] {
            if studio >= 1 - BrightnessLinker.tolerance {
                return xdr > c.matches[0] + BrightnessLinker.tolerance ? c.sharedLevel(forXDR: xdr) : 1
            }
            return studio
        }
        for k in linkedKeys { if let v = brightness[k] { return linker.sharedLevel(from: k, value: v) } }
        return nil
    }

    public var brightnessMismatch: Double? {
        if let c = calibration {
            guard let level = sharedBrightness, let xdr = brightness[c.xdr] else { return nil }
            return abs(xdr - c.xdrSetting(for: level))
        }
        let keys = linkedKeys
        guard keys.count == 2, let a = brightness[keys[0]], let b = brightness[keys[1]] else { return nil }
        return abs((a - prefs.trim(for: keys[0])) - (b - prefs.trim(for: keys[1])))
    }

    public var speakerUIDs: [String] { [speaker(.left)?.uid, speaker(.right)?.uid].compactMap { $0 } }

    /// Devices that the volume slider and mute act on: the native output in
    /// native mode; otherwise the speakers the pair is built from while it
    /// exists, or the assigned ones.
    public var volumeUIDs: [String] {
        pair.usesNative ? [NativeOutput.uid] : speakerLevelUIDs
    }

    /// The screens' own speakers (applied route first).
    public var speakerLevelUIDs: [String] {
        pair.liveRoute(effectivePrefs)?.subdevices ?? speakerUIDs
    }

    public var plan: AggregatePlan? {
        guard let left = speaker(.left), let right = speaker(.right) else { return nil }
        return try? StereoPlanner.plan(left: left, right: right)
    }

    private var effectivePrefs: Preferences {
        var p = prefs
        p.left = left
        p.right = right
        return p
    }

    // MARK: Reads

    /// Re-reads displays, outputs and levels. Never writes hardware.
    public func refresh() {
        displays = brightnessSystem.displays()
        outputs = audio.outputs()
        (left, right) = PairingAdvisor.resolve(prefs, displays: displays, outputs: outputs)
        configureLinker()
        readBrightness()
        if let trial = brightnessTrial, !canContinue(trial) { interruptTrial() }
        readAudio(pair.snapshot(effectivePrefs, outputs: outputs))
    }

    private func configureLinker() {
        let keys = linkedKeys
        var trims: [DisplayKey: Double] = [:]
        for k in keys { trims[k] = prefs.trim(for: k) }
        if linker.displays != keys { linker = BrightnessLinker(displays: keys, trims: trims) }
        linker.trims = trims
        linker.calibration = prefs.brightnessCalibration.flatMap { curve in
            keys.contains(curve.studio) && keys.contains(curve.xdr) ? curve : nil
        }
    }

    private func readBrightness() {
        var values: [DisplayKey: Double] = [:]
        var auto: [String] = []
        for d in displays where linkedKeys.contains(d.key) {
            if let v = brightnessSystem.brightness(runtimeID: d.runtimeID) { values[d.key] = v }
            if brightnessSystem.autoBrightnessEnabled(runtimeID: d.runtimeID) == true { auto.append(d.name) }
        }
        if brightness != values { brightness = values }
        if autoBrightnessDisplays != auto { autoBrightnessDisplays = auto }
    }

    private func readAudio(_ snapshot: StereoPairController.Snapshot? = nil, playback: FanOutPlaybackState? = nil) {
        let current = snapshot ?? pair.snapshot(effectivePrefs)
        pairState = current.state
        pendingChanges = current.pendingChanges
        nativeInstalled = current.nativeInstalled
        usesNative = current.usesNative
        let uids = usesNative ? [NativeOutput.uid] : (current.liveRoute?.subdevices ?? speakerUIDs)
        volumeReading = uids.count == (usesNative ? 1 : 2) ? volume.read(uids) : nil
        defaultOutputName = current.outputs.first { $0.uid == current.defaultUID }?.name
        pushGain()
        let state = playback ?? engine?.playbackState
        engineRoute = state?.route
        receivingSound = state?.receivingSound ?? false
        clicksPlaying = state?.clicksPlaying ?? false
    }

    /// Native mode: the engine applies StudioTools Stereo's volume and mute (the
    /// HAL doesn't scale what the tap reads, so this is the only place gain is
    /// applied). Unreadable volume plays silent rather than loud. The older
    /// aggregate has no volume of its own, so it plays at unity.
    ///
    /// Gain follows the source the engine is reading (or is about to start), never
    /// the currently selected output: when the output moves to headphones, a native
    /// engine that is still running keeps its volume and mute until it stops.
    private func pushGain(for starting: FanOutSource.Kind? = nil) {
        guard let engine, !engine.isRemote else { return }
        switch starting ?? engine.runningRoute?.source {
        case .pairAggregate, .xdr:
            engine.setGain(1)
        case nil:
            return // Nothing running; every start sets its gain first.
        case .native:
            let r = volume.read([NativeOutput.uid])
            guard prefs.screensFollowVolume else {
                // Before the switch to screen-applied volume (older settings).
                engine.setGain(r.map { NativeVolume.gain(scalar: $0.level, muted: $0.muted) } ?? 0)
                return
            }
            guard let r, !r.muted, r.level > 0 else { engine.setGain(0); return }
            engine.setGain(screensAtMost(r.level) ? 1 : 0)
        }
    }

    /// The screens are applying the volume: each is muted or no louder than `level`.
    /// Otherwise the renderer stays silent until they are (a stuck screen must never
    /// play above the chosen volume).
    private func screensAtMost(_ level: Double) -> Bool {
        let uids = [prefs.left.speakerUID, prefs.right.speakerUID].compactMap { $0 }
        guard uids.count == 2 else { return false }
        return uids.allSatisfy { uid in
            audio.isMuted(uid: uid) == true || (audio.volume(uid: uid).map { $0 <= level + 0.02 } ?? false)
        }
    }

    /// Engine delays for `plan`'s speakers from the saved timing.
    private func pushDelay(_ plan: AggregatePlan?) {
        guard let engine, let plan else { return }
        let d = prefs.speakerTiming.delays(for: plan.subdevices.map(\.uid))
        engine.setDelay(left: d.left, right: d.right)
    }

    // MARK: Brightness link

    /// Periodic poll. Mirrors a change made on one linked display to the other.
    public func tick() {
        if let resumeAt {
            guard now() >= resumeAt else { return }
            self.resumeAt = nil
            paused = false
            linker.reset()
        }
        readBrightness()
        if let trial = brightnessTrial {
            if !canContinue(trial) { interruptTrial() }
            return
        }
        guard prefs.brightnessLinked, canLinkBrightness else { return }
        apply(linker.observe(brightness, now: now()))
    }

    public func setLinked(_ linked: Bool) {
        guard brightnessTrial == nil else { return }
        prefs.brightnessLinked = linked
        persistAssignments()
        linker.reset()
        if linked { _ = linker.observe(brightness, now: now()) }
    }

    /// User moved the shared slider.
    public func setSharedBrightness(_ level: Double) {
        guard brightnessTrial == nil, canLinkBrightness else { return }
        apply(linker.setShared(level, current: brightness, now: now()))
    }

    /// User moved one display's own slider while unlinked, or with the link on (mirrors).
    public func setBrightness(_ value: Double, for key: DisplayKey) {
        guard brightnessTrial == nil, let d = displays.first(where: { $0.key == key }) else { return }
        do {
            try brightnessSystem.setBrightness(value, runtimeID: d.runtimeID)
            brightness[key] = value
            if prefs.brightnessLinked { apply(linker.match(reference: key, current: brightness, now: now())) }
        } catch {
            message = "Couldn't set brightness on \(d.name)."
        }
    }

    public func matchNow(reference side: Side) {
        guard brightnessTrial == nil else { return }
        guard let key = side == .left ? left.display : right.display else { return }
        readBrightness()
        apply(linker.match(reference: key, current: brightness, now: now()))
    }

    public func setTrim(_ trim: Double, for key: DisplayKey) {
        guard brightnessTrial == nil, calibration == nil else { return }
        let t = min(max(trim, -BrightnessLinker.maxTrim), BrightnessLinker.maxTrim)
        prefs.brightnessTrim[key.description] = abs(t) < 0.005 ? nil : t
        persistAssignments()
        configureLinker()
        guard prefs.brightnessLinked, let reference = linkedKeys.first(where: { $0 != key }) else { return }
        apply(linker.match(reference: reference, current: brightness, now: now()))
    }

    private func apply(_ writes: [BrightnessWrite]) {
        for w in writes {
            guard let d = displays.first(where: { $0.key == w.display }) else { continue }
            do {
                try brightnessSystem.setBrightness(w.value, runtimeID: d.runtimeID)
                brightness[w.display] = w.value
            } catch {
                message = "Couldn't set brightness on \(d.name)."
                linker.reset()
            }
        }
    }

    // MARK: Visual brightness matching

    public func beginBrightnessTrial() {
        guard brightnessTrial == nil else { return }
        refresh()
        guard !paused, let pair = calibrationScreens, brightness[pair.studio.key] != nil,
              let xdr = brightness[pair.xdr.key] else {
            message = "Connect both Studio Displays and check that you can adjust their brightness."
            return
        }
        guard autoBrightnessDisplays.isEmpty else {
            message = "Turn off automatic brightness in Displays settings before matching."
            return
        }
        message = nil
        trialProblem = nil
        let trial = BrightnessTrial(studio: pair.studio, xdr: pair.xdr, original: brightness,
                                    originalCalibration: prefs.brightnessCalibration,
                                    setting: calibration?.matches[0] ?? max(0.01, (xdr * 100).rounded() / 100))
        preview(trial)
    }

    private func canContinue(_ trial: BrightnessTrial) -> Bool {
        guard !paused, let pair = calibrationScreens else { return false }
        return pair.studio == trial.studio && pair.xdr == trial.xdr && autoBrightnessDisplays.isEmpty
            && brightness[trial.studio.key] != nil && brightness[trial.xdr.key] != nil
    }

    private func interruptTrial() {
        message = "Matching stopped. Check both displays and turn off automatic brightness before trying again."
        cancelBrightnessTrial()
    }

    private func preview(_ trial: BrightnessTrial) {
        brightnessTrial = trial
        guard trialScreensConnected(trial) else { interruptTrial(); return }
        trialProblem = nil
        do {
            try brightnessSystem.setBrightness(trial.reference, runtimeID: trial.studio.runtimeID)
            try brightnessSystem.setBrightness(trial.setting, runtimeID: trial.xdr.runtimeID)
        } catch {
            message = "Couldn’t set both displays for brightness matching."
            cancelBrightnessTrial()
        }
    }

    private func trialScreensConnected(_ trial: BrightnessTrial) -> Bool {
        let live = brightnessSystem.displays()
        return live.contains(trial.studio) && live.contains(trial.xdr)
    }

    public func adjustTrialXDR(_ value: Double) {
        guard var trial = brightnessTrial, (0.01...1).contains(value) else { return }
        guard trial.setting != value else { return }
        guard trialScreensConnected(trial) else { interruptTrial(); return }
        do {
            try brightnessSystem.setBrightness(value, runtimeID: trial.xdr.runtimeID)
            trial.setting = value
            brightnessTrial = trial
            trialProblem = nil
        } catch {
            trialProblem = "Couldn’t adjust the XDR. Try again or cancel."
        }
    }

    public func previousBrightnessStep() {
        guard var trial = brightnessTrial, let value = trial.matches.popLast() else { return }
        trial.setting = value
        preview(trial)
    }

    public func acceptBrightnessStep() {
        guard var trial = brightnessTrial else { return }
        refresh()
        guard brightnessTrial != nil, let studio = brightness[trial.studio.key],
              let xdr = brightness[trial.xdr.key] else { return }
        guard abs(studio - trial.reference) <= 0.005, abs(xdr - trial.setting) <= 0.005 else {
            trialProblem = "Brightness changed. Wait for both screens to settle or retry this step."
            return
        }
        guard trial.previous.map({ trial.setting < $0 }) ?? true else {
            trialProblem = "Choose a lower XDR setting than the previous match, or go back to adjust it."
            return
        }
        guard trial.setting >= Double(BrightnessCalibration.levels.count - trial.step) / 100 else {
            trialProblem = "Choose a higher XDR setting to leave room for the dimmer steps."
            return
        }
        let matches = trial.matches + [trial.setting]
        if !trial.isLast {
            let lastReference = trial.reference
            trial.matches = matches
            let estimate = trial.setting * trial.reference / lastReference
            trial.setting = max(0.01, calibration?.matches[trial.step] ?? (estimate * 100).rounded() / 100)
            preview(trial)
            return
        }
        guard let curve = BrightnessCalibration(studio: trial.studio.key, xdr: trial.xdr.key, matches: matches) else {
            trialProblem = "Check that each XDR setting is lower than the one before it."
            return
        }
        guard store.load().brightnessCalibration == trial.originalCalibration else {
            trialProblem = "The saved matches changed elsewhere. Cancel and reopen matching."
            return
        }
        guard saveCalibration(curve) else {
            trialProblem = "Couldn’t save the matches. Try again or cancel."
            return
        }
        finishTrial(trial, applying: curve)
    }

    public func retryBrightnessStep() {
        if let trial = brightnessTrial { preview(trial) }
    }

    private func saveCalibration(_ curve: BrightnessCalibration?) -> Bool {
        prefs.brightnessCalibration = curve
        if curve != nil { prefs.brightnessLinked = true }
        save()
        prefs = storeSnapshot
        configureLinker()
        linker.reset()
        return prefs.brightnessCalibration == curve && (curve == nil || prefs.brightnessLinked)
    }

    public func removeBrightnessCalibration() {
        guard brightnessTrial == nil, calibration != nil else { return }
        guard store.load().brightnessCalibration == calibration else {
            reloadPreferences()
            message = "The saved matches changed elsewhere. Review them before removing."
            return
        }
        if !saveCalibration(nil) { message = "Couldn’t remove the brightness matches." }
    }

    public func cancelBrightnessTrial() {
        if let trial = brightnessTrial { finishTrial(trial, applying: nil) }
    }

    private func finishTrial(_ trial: BrightnessTrial, applying curve: BrightnessCalibration?) {
        let connected = brightnessSystem.displays()
        var target = trial.original
        if let curve, let level = target[curve.studio] { target[curve.xdr] = curve.xdrSetting(for: level) }
        for screen in [trial.studio, trial.xdr] {
            guard let live = connected.first(where: { $0.key == screen.key && $0.canChangeBrightness }),
                  let value = target[screen.key] else {
                message = "Couldn’t restore brightness on \(screen.name). Check it when you reconnect."
                continue
            }
            do {
                try brightnessSystem.setBrightness(value, runtimeID: live.runtimeID)
            } catch {
                message = "Couldn’t restore brightness on \(screen.name). Check Displays settings."
            }
        }
        linker.reset(settleFrom: now())
        readBrightness()
        trialProblem = nil
        brightnessTrial = nil
    }

    // MARK: Assignments

    public func assignDisplay(_ key: DisplayKey?, to side: Side) {
        var a = side == .left ? left : right
        a.display = key
        if let key, let d = displays.first(where: { $0.key == key }), let s = PairingAdvisor.speaker(for: d, in: outputs) {
            a.speakerUID = s.uid
        }
        update(side, a)
    }

    public func assignSpeaker(_ uid: String?, to side: Side) {
        var a = side == .left ? left : right
        a.speakerUID = uid
        update(side, a)
    }

    public func swapSides() {
        let l = left
        prefs.left = right
        prefs.right = l
        persistAndRefresh()
    }

    private func update(_ side: Side, _ a: SideAssignment) {
        prefs.left = left
        prefs.right = right
        prefs[side] = a
        persistAndRefresh()
    }

    private func persistAssignments() {
        prefs.left = left
        prefs.right = right
        save()
    }

    private func persistAndRefresh() {
        save()
        linker.reset()
        refresh()
    }

    // MARK: Stereo pair

    /// Explicit user action, and the only way stereo playback (system audio
    /// capture) gets switched on.
    public func enableStereoPair() {
        prefs.left = left
        prefs.right = right
        do {
            prefs = try pair.enable(prefs)
            prefs.stereoPlaybackOptIn = true
            save()
            message = nil
        } catch {
            message = "Couldn't turn on the stereo pair: \(describe(error))"
            refresh()
            return
        }
        refresh()
        clearRecovery()
        syncEngineOrFallBack()
    }

    /// Explicit user action: rebuild or remap the running pair to match the edits.
    public func applyPendingChanges() {
        prefs.left = left
        prefs.right = right
        do {
            prefs = try pair.apply(prefs)
            save()
            message = nil
        } catch {
            message = "Couldn't apply the changes: \(describe(error))"
        }
        refresh()
        clearRecovery()
        syncEngineOrFallBack()
    }

    /// Stop Stereo Pair. While a StudioTools output is selected, the output that takes
    /// over is first set no louder than what was playing (muted if StudioTools Stereo
    /// was muted or its level is unknown), then selected and verified, all while the
    /// pair keeps playing. If no output can be prepared safely, nothing stops. A
    /// different output the user already selected is left alone.
    public func disableStereoPair() {
        if clicksPlaying { stopSyncClicks() }
        if pair.selectedSource != nil {
            let outcome = FallbackPlanner(audio: audio).perform(prefs, reason: "Stop Stereo Pair", previousFirst: true, now: now())
            if case .failed(let why) = outcome {
                message = "Didn't stop, so sound keeps playing through both screens: \(describe(AudioSystemError.verification(why))) Choose an output in Sound settings, then click Stop Stereo Pair."
                refresh()
                return
            }
        }
        engine?.stop()
        clearRecovery()
        do {
            prefs = try pair.disable(prefs)
            prefs.stereoPlaybackOptIn = false
            save()
            message = nil
        } catch {
            message = "Couldn't turn off the stereo pair: \(describe(error))"
        }
        refresh()
    }

    /// Called on Quit. Stops the renderer and, only when a StudioTools output is the
    /// selected output (so nothing would play once StudioTools exits), switches back
    /// to the output in use before the pair, else a speaker, and verifies it. The
    /// switch is level-protected like any automatic one: the new output is set no
    /// louder than what was heard (or muted when that isn't known) before it's selected.
    /// Headphones or any other selected output are left alone. Preferences, the
    /// applied route and the playback opt-in are kept, so relaunching and selecting
    /// StudioTools Stereo again works. Returns a problem to show instead of quitting
    /// silently into a StudioTools output.
    public func prepareToQuit() -> String? {
        engine?.stop()
        guard pair.selectedSource != nil else { return nil }
        let current = defaultOutputName ?? NativeOutput.name
        guard pair.fallbackOutput(prefs) != nil else {
            refresh()
            return "\(current) is the selected output and no other output is available to switch to, so sound will stop once StudioTools quits."
        }
        switch FallbackPlanner(audio: audio).perform(prefs, reason: "StudioTools quit", previousFirst: true, now: now()) {
        case .switched, .notNeeded:
            refresh()
            return nil
        case .failed(let why):
            refresh()
            return "Couldn't switch the output away from \(current): \(describe(AudioSystemError.verification(why))) Sound will stop once StudioTools quits unless you choose another output in Sound settings."
        }
    }

    /// Quit was cancelled after a cleanup failure: resume playback as before.
    public func resumeAfterCancelledQuit() {
        syncEngineOrFallBack()
        refresh()
    }

    /// Short tone on one side through the same fan-out as real playback: the
    /// running route while the pair plays, otherwise the edited setup.
    public func testChannel(_ side: Side) { play(.tone(side)) }

    public func playSyncClick() { play(.click) }

    public func stopSyncClicks() {
        do {
            try engine?.stopClicks()
            clicksPlaying = false
        } catch {
            message = "Couldn't stop sync clicks: \(describe(error))"
        }
    }

    private func play(_ signal: TestSignal) {
        guard let engine else { return }
        guard let p = testPlan else {
            message = "Choose two connected speakers first."
            return
        }
        pushDelay(p)
        do {
            try engine.play(signal, plan: p)
            clicksPlaying = signal == .click
        } catch {
            message = "Couldn't play the test \(signal == .click ? "click" : "tone"): \(describe(error))"
        }
    }

    /// Route tests use: the running route while the pair plays, otherwise the edited setup.
    private var testPlan: AggregatePlan? {
        (engine?.runningRoute != nil ? pair.appliedPlan(prefs) : nil) ?? plan
    }

    // MARK: Speaker timing

    public var speakerTiming: SpeakerTiming { prefs.speakerTiming }

    /// Side whose speakers are delayed in the route tests and playback use.
    public var delayedSide: Side? {
        guard speakerTiming.milliseconds > 0, let uid = speakerTiming.delayedSpeakerUID, let p = testPlan else { return nil }
        let uids = p.subdevices.map(\.uid)
        return uids.first == uid ? .left : uids.dropFirst().first == uid ? .right : nil
    }

    /// For example "Studio Display XDR Speakers delayed by 2.3 ms".
    public var timingSummary: String {
        guard let side = delayedSide else {
            return speakerTiming.milliseconds > 0 ? "The delayed speakers aren't part of the pair" : "No delay; both screens play together"
        }
        let name = speaker(side)?.name ?? "\(side.title) screen"
        return "\(name) delayed by \(String(format: "%.1f", speakerTiming.milliseconds)) ms"
    }

    /// Delays the speakers on `side` by `milliseconds` (0...50, 0.1 ms steps). The
    /// other screen plays undelayed. Applies smoothly to playback and tests.
    public func setSpeakerDelay(_ milliseconds: Double, side: Side) {
        guard let p = testPlan else { return }
        let uid = p.subdevices.map(\.uid)[side == .left ? 0 : 1]
        prefs.speakerTiming = SpeakerTiming(delayedSpeakerUID: uid, milliseconds: milliseconds)
        persistAssignments()
        pushDelay(p)
    }

    public func resetSpeakerTiming() {
        prefs.speakerTiming = SpeakerTiming()
        persistAssignments()
        pushDelay(testPlan)
    }

    /// Runs the fan-out only while the pair is the selected output and its applied
    /// speakers are present; stops it for headphones, other outputs, standby, sleep
    /// or missing speakers. Restarts it when the applied route changed.
    /// Returns a failure description when the engine should run but couldn't start.
    @discardableResult
    public func syncEngine() -> String? {
        guard let engine else { return nil }
        let current = pair.snapshot(effectivePrefs)
        guard !sleeping, prefs.stereoPlaybackOptIn, let kind = current.source, let p = current.appliedPlan else {
            // The renderer can be calibrating a temporary output while the pair is idle.
            if !engine.isRemote, engine.runningRoute == nil, engine.clicksPlaying { pushDelay(plan) }
            engine.stop()
            waitingForEngine = false
            readAudio(current)
            return nil
        }
        pushDelay(p)
        let playback = engine.playbackState
        if playback.route == FanOutRoute(p, source: kind) {
            pushGain()
            matchPairSpeakers()
            readAudio(current, playback: playback)
            return nil
        }
        // A different source is starting: stop first so the old route never plays
        // at the new source's gain, then set the gain before audio flows.
        defer { readAudio() }
        if playback.route != nil { engine.stop() }
        pushGain(for: kind)
        do {
            try engine.start(plan: p, source: FanOutSource(kind, uid: kind == .native ? NativeOutput.uid : AggregatePlan.uid))
            waitingForEngine = false
            matchPairSpeakers()
            return nil
        } catch is FanOutEngineBusy {
            waitingForEngine = true
            return nil
        } catch {
            engine.stop()
            return describe(error)
        }
    }

    /// The pair is the selected output but the fan-out isn't running, so each
    /// screen would play only one speaker (for example a pair left selected by an
    /// older version). Needs an explicit Start; never started automatically.
    public var playbackNeedsStart: Bool {
        engine != nil && !sleeping && pairState == .active && engineRoute == nil && !waitingForEngine
    }

    /// Launch, wake, Apply, device changes and enable all use this. If the engine
    /// should run but can't, playback moves to real speakers through the same
    /// level-protected switch as the guardian: the new output is set no louder than
    /// what was heard (or muted when that isn't known) before it's selected. Only once
    /// a safe output is verified is the pair turned off. Otherwise StudioTools Stereo
    /// stays selected (silent), stereo stays on, and this retries with backoff.
    @discardableResult
    public func syncEngineOrFallBack() -> Bool {
        guard let failure = syncEngine() else {
            clearRecovery()
            return true
        }
        engine?.stop()
        // Bounded: wait out the backoff, and stop switching after the last attempt
        // (the engine itself is still retried; the guardian works independently).
        if recoveryAttempts >= Self.maxRecoveryAttempts { return false }
        if let at = nextRecoveryAt, now() < at { return false }
        switch FallbackPlanner(audio: audio).perform(prefs, reason: failure, previousFirst: true, now: now()) {
        case .switched(let record):
            finishRecovery(failure, levelNote: Self.levelNote(record))
        case .notNeeded:
            finishRecovery(failure, levelNote: nil)
        case .failed(let why):
            recoveryAttempts += 1
            recoveryPending = recoveryAttempts < Self.maxRecoveryAttempts
            nextRecoveryAt = now().addingTimeInterval(pow(2, Double(recoveryAttempts)))
            refresh()
            message = "Couldn't start stereo playback (\(failure)), and couldn't safely switch to speakers: \(why) StudioTools Stereo is still selected, so nothing plays. "
                + (recoveryPending ? "Trying again shortly." : "Choose an output in Sound settings or click Stop Stereo Pair.")
        }
        return false
    }

    /// Called about once a second by the app and the renderer.
    public func retryRecoveryIfDue() {
        guard recoveryPending else { return }
        syncEngineOrFallBack()
    }

    /// An explicit user action starts a fresh set of attempts.
    private func clearRecovery() {
        recoveryPending = false
        recoveryAttempts = 0
        nextRecoveryAt = nil
    }

    /// A safe output is selected: now turn the pair off and say what changed.
    private func finishRecovery(_ failure: String, levelNote: String?) {
        clearRecovery()
        var problems: [String] = []
        if audio.aggregateExists(uid: AggregatePlan.uid) {
            do { try audio.destroyAggregate(uid: AggregatePlan.uid) } catch { problems.append("the StudioTools pair device couldn't be removed (\(describe(error)))") }
        }
        prefs.previousOutputUID = nil
        prefs.appliedRoute = nil
        prefs.stereoPlaybackOptIn = false
        save()
        refresh()
        let output = defaultOutputName ?? "no output"
        var text = "Couldn't start stereo playback, so the pair was turned off. Now playing through \(output)"
        if let levelNote { text += " (\(levelNote))" }
        text += ". Reason: \(failure)"
        if !problems.isEmpty { text += " Also, \(problems.joined(separator: "; "))." }
        message = text
    }

    static func levelNote(_ r: FallbackRecord) -> String? {
        if r.appliedMuted == true { return "muted, because the level you were hearing isn't known" }
        if let v = r.appliedVolume { return "volume lowered to \(Int((v * 100).rounded()))% to match what you were hearing" }
        return nil
    }

    // MARK: Volume

    public func setVolume(_ level: Double) {
        do { try volume.set(level, uids: volumeUIDs); message = nil } catch { message = describe(error) }
        matchPairSpeakers()
        readAudio()
    }

    public func setMuted(_ muted: Bool) {
        do { try volume.setMuted(muted, uids: volumeUIDs); message = nil } catch { message = describe(error) }
        matchPairSpeakers()
        readAudio()
    }

    /// While this process plays the pair through StudioTools Stereo, sets both
    /// screens' own speakers to StudioTools Stereo's volume and mute (muted when it
    /// can't be read), so that one volume covers the screens' full range. Undoes drift,
    /// a stale mute, a level left by a protected fallback, or a reset after wake or
    /// reconnect. Never runs for headphones or other outputs, for the pair aggregate,
    /// or in the menu app while the background renderer plays (it owns the levels).
    ///
    /// The first time, it switches from the older scheme without getting louder: the
    /// screens go down to the level that sounds like what was heard, StudioTools
    /// Stereo's volume is set to that level, and only then does the renderer go to unity.
    private func matchPairSpeakers() {
        guard let engine, !engine.isRemote, let route = engine.runningRoute, route.source == .native,
              pair.selectedSource == .native, route.speakers.count == 2 else { return }
        if let at = speakerRetryAt, now() < at { return }
        let levels = PairSpeakerLevels(audio: audio)
        let native = volume.read([NativeOutput.uid])
        do {
            if prefs.screensFollowVolume {
                try levels.reconcile(route.speakers, level: native?.level ?? 0, muted: native?.muted ?? true)
            } else {
                guard let native else { throw AudioSystemError.verification("StudioTools Stereo's volume can't be read.") }
                let master = levels.migratedMaster(route.speakers, nativeLevel: native.level)
                try levels.reconcile(route.speakers, level: master, muted: native.muted)
                try audio.setVolume(master, uid: NativeOutput.uid)
                guard let back = audio.volume(uid: NativeOutput.uid), abs(back - master) <= 0.01 else {
                    throw AudioSystemError.verification("StudioTools Stereo's volume didn't take.")
                }
                prefs.screensFollowVolume = true
                save()
            }
            speakerRetryAt = nil
            if let p = speakerProblem, message == p { message = nil }
            speakerProblem = nil
        } catch {
            speakerRetryAt = now().addingTimeInterval(2)
            let text = "Couldn't set the screens' speakers to the volume, so one may be quieter or silent: \(describe(error))"
            speakerProblem = text
            message = text
        }
        pushGain()
    }

    public func setVolumeKeysEnabled(_ on: Bool) {
        prefs.volumeKeysEnabled = on
        persistAssignments()
    }

    /// Returns true if the key was consumed. Keys are consumed whenever the pair
    /// is the selected output, even if a write failed (the failure is shown);
    /// they pass through untouched for any other output.
    public func handleVolumeKey(_ key: SharedVolume.Key) -> Bool {
        guard prefs.volumeKeysEnabled, !pair.usesNative else { return false }
        switch volume.handle(key, uids: volumeUIDs) {
        case .passThrough:
            return false
        case .handled:
            message = nil
            readAudio()
            return true
        case .failed(let error):
            message = "Volume key: \(describe(error))"
            readAudio()
            return true
        }
    }

    /// Error text with device UIDs replaced by their names.
    private func describe(_ error: Error) -> String {
        var text = "\(error)"
        for o in outputs.sorted(by: { $0.uid.count > $1.uid.count }) { text = text.replacingOccurrences(of: o.uid, with: o.name) }
        return text
    }

    // MARK: System events

    /// `stopAudio` is false when only the screens sleep: speakers keep playing.
    public func systemWillSleep(stopAudio: Bool = true) {
        cancelBrightnessTrial()
        if stopAudio {
            if clicksPlaying { stopSyncClicks() }
            sleeping = true
            engine?.stop()
            readAudio()
        }
        paused = true
        resumeAt = .distantFuture
        linker.reset()
    }

    /// Wait for panels to settle, then take a fresh baseline without writing.
    public func systemDidWake(settle: TimeInterval = 3) {
        cancelBrightnessTrial()
        paused = true
        resumeAt = now().addingTimeInterval(settle)
        linker.reset()
        sleeping = false
        refresh()
        syncEngineOrFallBack()
    }

    /// Display or audio device list changed (plug/unplug, wake).
    public func devicesChanged() {
        linker.reset()
        refresh()
        do {
            if try pair.reconcile(effectivePrefs) { readAudio() }
        } catch {
            message = "Stereo pair: \(describe(error))"
        }
        syncEngineOrFallBack()
    }

    /// Volume, mute or device levels changed (or the periodic poll). Re-matches the
    /// screens' speakers when this process plays the pair, then re-reads.
    public func audioLevelsChanged(playback: FanOutPlaybackState? = nil) {
        matchPairSpeakers()
        readAudio(playback: playback)
    }
}
