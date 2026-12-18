import XCTest
@testable import StudioToolsCore

/// Pure guardian policy and fallback planner checks (no processes).
final class GuardianPolicyTests: XCTestCase {
    private let s: UInt64 = 1_000_000_000
    private var policy: GuardianPolicy = {
        var l = GuardianPolicy.Limits()
        l.startupGrace = 2; l.cleanExitWait = 3; l.retry = 2
        return GuardianPolicy(limits: l)
    }()

    private func beat(_ t: UInt64, main: UInt64? = nil, io: UInt64? = nil, flags: HeartbeatPage.Flags = [.expectingIO], busy: UInt64 = 0) -> HeartbeatPage.Snapshot {
        HeartbeatPage.Snapshot(pid: 4242, mainBeat: main ?? t, flags: flags, ioFrames: 0, ioBeat: io ?? t, callbacks: 0, maxGap: 0, busyUntil: busy)
    }

    private func obs(_ t: UInt64, alive: Bool = true, hb: HeartbeatPage.Snapshot?, selected: Bool = true, optedIn: Bool = true,
                     tripped: Bool = false, held: Bool = false, wall: TimeInterval? = nil) -> GuardianObservation {
        GuardianObservation(uptime: t, wall: wall ?? Double(t) / 1e9, rendererAlive: alive, heartbeat: hb, appOwnedSelected: selected,
                            optedIn: optedIn, tripped: tripped, engineHeld: held)
    }

    func testDeadRendererFallsBackAfterTwoPolls() {
        let start = 100 * s
        XCTAssertEqual(policy.evaluate(obs(start, hb: beat(start))), .none)
        let dead = beat(start)
        XCTAssertEqual(policy.evaluate(obs(start + s / 4, alive: false, hb: dead)), .none)
        guard case .fallback = policy.evaluate(obs(start + s / 2, alive: false, hb: dead)) else { return XCTFail("expected fallback") }
    }

    func testUnsafeFallbacksBackOffButKeepTrying() {
        let start = 100 * s
        _ = policy.evaluate(obs(start, hb: beat(start)))
        var t = start + s / 4
        _ = policy.evaluate(obs(t, alive: false, hb: nil))
        var attempts: [UInt64] = []
        while t < start + 40 * s {
            t += s / 4
            if case .fallback = policy.evaluate(obs(t, alive: false, hb: nil)) {
                attempts.append((t - start) / (s / 4))
                policy.noteFallback(succeeded: false)
            }
        }
        // retry 2 s, doubling: gaps of 4, 8, 16 s (in quarter seconds: 16, 32, 64).
        let gaps = zip(attempts.dropFirst(), attempts).map { $0 - $1 }
        XCTAssertEqual(Array(gaps.prefix(3)), [16, 32, 64], "\(attempts)")
        policy.noteFallback(succeeded: true)
        XCTAssertEqual(policy.failedFallbacks, 0)
    }

    func testFrozenRendererIsStoppedEvenWithAnotherOutputSelected() {
        let t = 100 * s
        _ = policy.evaluate(obs(t, hb: beat(t), selected: false))
        let action = policy.evaluate(obs(t + 3 * s, hb: beat(t + 3 * s, main: t, io: t), selected: false))
        XCTAssertEqual(action, .fallbackAndStop(pid: 4242, reason: "The StudioTools renderer stopped responding."))
        // Not stopped again inside the retry gate.
        XCTAssertEqual(policy.evaluate(obs(t + 3 * s + s / 2, hb: beat(t + 3 * s, main: t, io: t), selected: false)), .none)
    }

    func testFrozenProcessIsNotCalledAnIOStall() {
        let t = 100 * s
        _ = policy.evaluate(obs(t, hb: beat(t)))
        // Main thread and callbacks both 1.8 s old: past ioStall but not yet hang.
        XCTAssertEqual(policy.evaluate(obs(t + 1_800_000_000, hb: beat(t, main: t, io: t))), .none)
        XCTAssertEqual(policy.evaluate(obs(t + 2_100_000_000, hb: beat(t, main: t, io: t))),
                       .fallbackAndStop(pid: 4242, reason: "The StudioTools renderer stopped responding."))
    }

    func testAudioStallWithLiveMainThreadFallsBack() {
        let t = 100 * s
        _ = policy.evaluate(obs(t, hb: beat(t)))
        let now = t + 2 * s
        XCTAssertEqual(policy.evaluate(obs(now, hb: beat(now, main: now, io: t))), .fallback(reason: "Audio stopped reaching the screens."))
    }

    func testSilenceSleepAndBusyNeverFallBack() {
        let t = 100 * s
        _ = policy.evaluate(obs(t, hb: beat(t)))
        // Silent audio: callbacks keep arriving.
        for i in 1...20 { let n = t + UInt64(i) * s / 2; XCTAssertEqual(policy.evaluate(obs(n, hb: beat(n))), .none) }
        // Renderer reports sleep: frozen beats are fine.
        let n = t + 20 * s
        XCTAssertEqual(policy.evaluate(obs(n, hb: beat(n, main: t, io: t, flags: [.expectingIO, .sleeping]))), .none)
        // Renderer says it is busy (for example starting the engine) until later.
        XCTAssertEqual(policy.evaluate(obs(n + s, hb: beat(n, main: n, io: t, busy: n + 5 * s))), .none)
    }

    func testWallClockJumpGivesWakeGrace() {
        let t = 100 * s
        _ = policy.evaluate(obs(t, hb: beat(t), wall: 1000))
        // Asleep for an hour: uptime barely moved, wall clock jumped.
        let n = t + s / 2
        XCTAssertEqual(policy.evaluate(obs(n, hb: beat(t, main: t, io: t), wall: 4600.5)), .none)
        XCTAssertEqual(policy.evaluate(obs(n + 4 * s, hb: beat(t, main: n + 4 * s, io: t), wall: 4604.5)), .none)
    }

    func testHeadphonesOrOptOutAreLeftAlone() {
        let t = 100 * s
        _ = policy.evaluate(obs(t, hb: beat(t), selected: false))
        for i in 1...10 {
            let n = t + UInt64(i) * s
            XCTAssertEqual(policy.evaluate(obs(n, alive: false, hb: beat(t, flags: []), selected: false)), .none)
            XCTAssertEqual(policy.evaluate(obs(n, alive: false, hb: beat(t, flags: []), optedIn: false)), .none)
        }
    }

    func testMenuAppPlayingIsNotACrash() {
        let t = 100 * s
        _ = policy.evaluate(obs(t, alive: false, hb: nil, held: true))
        for i in 1...10 { XCTAssertEqual(policy.evaluate(obs(t + UInt64(i) * s, alive: false, hb: nil, held: true)), .none) }
    }

    func testCleanExitWaitsThenFallsBackOnce() {
        let t = 100 * s
        let clean = beat(t, flags: [.cleanExit])
        _ = policy.evaluate(obs(t, alive: false, hb: clean))
        XCTAssertEqual(policy.evaluate(obs(t + 2 * s, alive: false, hb: clean)), .none)
        guard case .fallback = policy.evaluate(obs(t + 3_500_000_000, alive: false, hb: clean)) else { return XCTFail("expected abandoned fallback") }
    }

    func testTrippedFallsBackUnlessSomethingPlays() {
        let t = 100 * s
        guard case .fallback = policy.evaluate(obs(t, alive: false, hb: nil, tripped: true)) else { return XCTFail("expected fallback") }
        var other = policy
        other = GuardianPolicy(limits: policy.limits)
        XCTAssertEqual(other.evaluate(obs(t, alive: false, hb: nil, tripped: true, held: true)), .none)
    }
}

/// Forwards to a FakeAudioSystem and runs a hook when the default output is switched.
private final class RacingAudio: AudioSystem {
    let base: FakeAudioSystem
    var onSwitch: ((FakeAudioSystem) -> Void)?
    var beforeLevel: ((FakeAudioSystem) -> Void)?
    init(_ base: FakeAudioSystem) { self.base = base }
    func outputs() -> [AudioOutputInfo] { base.outputs() }
    func defaultOutputUID() -> String? { base.defaultOutputUID() }
    func setDefaultOutput(uid: String) throws { try base.setDefaultOutput(uid: uid); onSwitch?(base) }
    func volume(uid: String) -> Double? { base.volume(uid: uid) }
    func setVolume(_ value: Double, uid: String) throws { try base.setVolume(value, uid: uid); beforeLevel?(base); beforeLevel = nil }
    func isMuted(uid: String) -> Bool? { base.isMuted(uid: uid) }
    func setMuted(_ muted: Bool, uid: String) throws { try base.setMuted(muted, uid: uid) }
    func aggregateExists(uid: String) -> Bool { base.aggregateExists(uid: uid) }
    func aggregateSubdevices(uid: String) -> [String]? { base.aggregateSubdevices(uid: uid) }
    func createAggregate(_ plan: AggregatePlan) throws { try base.createAggregate(plan) }
    func destroyAggregate(uid: String) throws { try base.destroyAggregate(uid: uid) }
    func stereoChannels(uid: String) -> (Int, Int)? { base.stereoChannels(uid: uid) }
    func setStereoChannels(_ channels: (Int, Int), uid: String) throws { try base.setStereoChannels(channels, uid: uid) }
}

final class FallbackPlannerTests: XCTestCase {
    private var prefs: Preferences {
        var p = Preferences()
        p.left.speakerUID = SampleSetup.leftSpeakers.uid
        p.right.speakerUID = SampleSetup.rightSpeakers.uid
        p.previousOutputUID = SampleSetup.headphones.uid
        return p
    }

    private func native() -> FakeAudioSystem {
        let a = SampleSetup.audioWithNative(defaultUID: NativeOutput.uid)
        a.volumes[SampleSetup.leftSpeakers.uid] = 0.8
        return a
    }

    func testLevelIsSetBeforeSwitchingAndNoLouder() {
        let a = native()
        guard case .switched(let r) = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertEqual(a.log, ["volume fake:studio-display 0.2", "default fake:studio-display"])
        XCTAssertEqual(r.originalVolume, 0.8)
        XCTAssertEqual(r.appliedVolume, 0.2)
    }

    func testMutedStaysMuted() {
        let a = native()
        a.mutes[NativeOutput.uid] = true
        guard case .switched = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertEqual(a.log, ["mute fake:studio-display true", "default fake:studio-display"])
    }

    func testNotAppOwnedDoesNothing() {
        let a = native()
        a.defaultUID = SampleSetup.headphones.uid
        XCTAssertEqual(FallbackPlanner(audio: a).perform(prefs, reason: "t"), .notNeeded)
        XCTAssertTrue(a.log.isEmpty)
    }

    func testUserPicksHeadphonesDuringSwitch() {
        let a = native()
        let racing = RacingAudio(a)
        racing.onSwitch = { $0.defaultUID = SampleSetup.headphones.uid }
        XCTAssertEqual(FallbackPlanner(audio: racing).perform(prefs, reason: "t"), .notNeeded)
        // Level undone, never tried the XDR.
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.8)
        XCTAssertFalse(a.log.contains { $0.contains("xdr") })
    }

    func testUserPicksHeadphonesBeforeSwitch() {
        let a = native()
        let racing = RacingAudio(a)
        racing.beforeLevel = { $0.defaultUID = SampleSetup.headphones.uid }
        XCTAssertEqual(FallbackPlanner(audio: racing).perform(prefs, reason: "t"), .notNeeded)
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.8)
        XCTAssertEqual(a.defaultUID, SampleSetup.headphones.uid)
    }

    func testFailedSwitchTriesNextTargetAndUndoesLevel() {
        let a = native()
        a.failing = ["volume:\(SampleSetup.leftSpeakers.uid)"]
        guard case .switched(let r) = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertEqual(r.target, SampleSetup.rightSpeakers.uid)
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.8)
    }

    func testUnknownOrZeroNativeVolumeFailsSilent() {
        for unknown in [true, false] {
            let a = native()
            if unknown { a.volumes[NativeOutput.uid] = nil } else { a.volumes[NativeOutput.uid] = 0 }
            guard case .switched(let r) = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
            XCTAssertEqual(a.log, ["mute fake:studio-display true", "default fake:studio-display"], "unknown: \(unknown)")
            XCTAssertEqual(r.appliedMuted, true)
            XCTAssertNil(r.appliedVolume, "No substitute level is guessed")
            XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.8)
        }
    }

    func testFixedVolumeTargetIsMutedOrSkipped() {
        // No volume control: can't match the level, so mute it.
        let a = native()
        a.devices = a.devices.map { d in
            guard d.uid == SampleSetup.leftSpeakers.uid else { return d }
            return AudioOutputInfo(uid: d.uid, name: d.name, outputChannels: d.outputChannels, isAggregate: false, hasVolume: false, hasMute: true)
        }
        guard case .switched(let r) = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertEqual(r.target, SampleSetup.leftSpeakers.uid)
        XCTAssertEqual(r.appliedMuted, true)
        XCTAssertFalse(a.log.contains { $0.hasPrefix("volume") })

        // No volume or mute control: never selected at an unknown level.
        let b = native()
        b.devices = b.devices.map { d in
            guard d.uid == SampleSetup.leftSpeakers.uid else { return d }
            return AudioOutputInfo(uid: d.uid, name: d.name, outputChannels: d.outputChannels, isAggregate: false, hasVolume: false, hasMute: false)
        }
        guard case .switched(let r2) = FallbackPlanner(audio: b).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertEqual(r2.target, SampleSetup.rightSpeakers.uid, "Skipped the uncontrollable left speakers")
        XCTAssertFalse(b.log.contains { $0.contains("studio-display ") && !$0.contains("xdr") })
    }

    func testMuteThatDoesNotTakeIsSkipped() {
        let a = native()
        a.mutes[NativeOutput.uid] = true
        a.failing = ["ignore-mute:\(SampleSetup.leftSpeakers.uid)"]
        guard case .switched(let r) = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertEqual(r.target, SampleSetup.rightSpeakers.uid)
        XCTAssertEqual(a.mutes[SampleSetup.rightSpeakers.uid], true)
        XCTAssertFalse(a.log.contains("default \(SampleSetup.leftSpeakers.uid)"))
    }

    func testNoSafeTargetLeavesStudioToolsSelectedAndLevelsUnchanged() {
        let a = native()
        a.mutes[NativeOutput.uid] = true
        a.failing = Set(a.devices.map { "mute:\($0.uid)" })
        guard case .failed(let why) = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertTrue(why.contains("safely"), why)
        XCTAssertEqual(a.defaultUID, NativeOutput.uid, "Silent StudioTools output kept")
        XCTAssertFalse(a.log.contains { $0.hasPrefix("default") || $0.hasPrefix("volume") })
    }

    func testAggregateSourceOnlyKeepsPairSpeakersUnchanged() {
        let a = SampleSetup.audioWithNative(defaultUID: AggregatePlan.uid)
        a.devices.append(AudioOutputInfo(uid: AggregatePlan.uid, name: "StudioTools Stereo", outputChannels: 16, isAggregate: true, hasVolume: false, hasMute: false))
        var p = prefs
        p.left.speakerUID = nil
        p.right.speakerUID = nil
        // Headphones were in use before: the pair's level says nothing about them.
        guard case .switched(let r) = FallbackPlanner(audio: a).perform(p, reason: "t") else { return XCTFail() }
        XCTAssertEqual(r.target, SampleSetup.headphones.uid)
        XCTAssertEqual(r.appliedMuted, true)
        guard case .switched(let r2) = FallbackPlanner(audio: SampleSetup.audioWithNative(defaultUID: AggregatePlan.uid)).perform(prefs, reason: "t") else { return XCTFail() }
        XCTAssertNil(r2.appliedMuted)
        XCTAssertNil(r2.appliedVolume)
    }

    func testRestoreOnlyIfUserDidNotChangeLevel() throws {
        let a = native()
        guard case .switched(let r) = FallbackPlanner(audio: a).perform(prefs, reason: "t") else { return XCTFail() }
        try FallbackPlanner(audio: a).restore(r)
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.8)

        let b = native()
        guard case .switched(let r2) = FallbackPlanner(audio: b).perform(prefs, reason: "t") else { return XCTFail() }
        b.volumes[SampleSetup.leftSpeakers.uid] = 0.6
        try FallbackPlanner(audio: b).restore(r2)
        XCTAssertEqual(b.volumes[SampleSetup.leftSpeakers.uid], 0.6)
    }
}

final class ServiceStateTests: XCTestCase {
    private func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("st-svc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    @MainActor
    func testAudioRefreshUsesOneFreshRendererStatus() throws {
        let paths = ServicePaths(directory: try temp())
        let lock = FileLock(paths.rendererLock)
        XCTAssertTrue(lock.tryLock())
        defer { lock.unlock() }
        var now = Date()
        var reads = 0
        let proxy = ServiceProxyEngine(paths: paths, now: { reads += 1; return now })
        let plan = try StereoPlanner.plan(left: SampleSetup.leftSpeakers, right: SampleSetup.rightSpeakers)
        let route = FanOutRoute(plan, source: .native)
        var status = ServiceStatus(state: .playing, route: route, receivingSound: true, version: "test", updated: now)
        status.clicksPlaying = true
        try status.write(paths.status)
        let model = DisplaysModel(brightness: SampleSetup.brightness(), audio: SampleSetup.audioWithNative(),
                                  store: InMemoryPreferencesStore(), engine: proxy)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.engineRoute, route)
        XCTAssertTrue(model.receivingSound)
        XCTAssertTrue(model.clicksPlaying)

        status.state = .idle
        model.audioLevelsChanged(playback: ServiceProxyEngine.playbackState(from: status))
        XCTAssertEqual(reads, 1)
        XCTAssertNil(model.engineRoute)
        XCTAssertFalse(model.receivingSound)
        XCTAssertTrue(model.clicksPlaying)

        now.addTimeInterval(6)
        model.audioLevelsChanged()
        XCTAssertEqual(reads, 2)
        XCTAssertNil(model.engineRoute)
        XCTAssertFalse(model.receivingSound)
        XCTAssertFalse(model.clicksPlaying)
    }

    func testCrashLedgerCountsWithinWindow() throws {
        let ledger = CrashLedger(try temp().appendingPathComponent("crashes"))
        let t = Date()
        XCTAssertEqual(ledger.record(t.addingTimeInterval(-300)), 1)
        XCTAssertEqual(ledger.record(t.addingTimeInterval(-60)), 1)
        XCTAssertEqual(ledger.record(t.addingTimeInterval(-30)), 2)
        XCTAssertEqual(ledger.record(t), CrashLedger.limit)
        ledger.clear()
        XCTAssertEqual(ledger.record(t), 1)
    }

    func testHeartbeatBeginResetsPreviousLife() throws {
        let url = try temp().appendingPathComponent("hb")
        let page = try HeartbeatPage(url, writable: true)
        page.begin(pid: 1, now: 10, tripped: false)
        page.store(.ioFrames, 500)
        page.store(.callbacks, 7)
        page.set(.cleanExit, true)
        page.begin(pid: 2, now: 20, tripped: true)
        let snap = try XCTUnwrap(try HeartbeatPage(url, writable: false).snapshot())
        XCTAssertEqual(snap.pid, 2)
        XCTAssertEqual(snap.ioFrames, 0)
        XCTAssertEqual(snap.callbacks, 0)
        XCTAssertEqual(snap.flags, [.tripped])
    }
}

/// Registration is intent; only an enabled, answering renderer owns playback.
final class BackgroundOwnershipTests: XCTestCase {
    private func d(_ r: AgentRegistration, _ g: AgentRegistration, responding: Bool = false, since: TimeInterval? = nil) -> BackgroundOwnership {
        BackgroundOwnership.decide(renderer: r, guardian: g, responding: responding, sinceEnabled: since)
    }

    func testOnlyVerifiedRendererOwnsPlayback() {
        XCTAssertEqual(d(.enabled, .enabled, responding: true), .init(phase: .running, intent: true, rendererOwns: true))
        XCTAssertEqual(d(.notRegistered, .notRegistered), .init(phase: .off, intent: false, rendererOwns: false))
    }

    func testApprovalPendingOrRevokedMeansLocalPlayback() {
        // Onboarding, or the user turned the renderer off in Login Items.
        XCTAssertEqual(d(.requiresApproval, .requiresApproval), .init(phase: .needsApproval, intent: true, rendererOwns: false))
        XCTAssertEqual(d(.requiresApproval, .enabled), .init(phase: .needsApproval, intent: true, rendererOwns: false))
        // Guardian revoked but the renderer is playing: it keeps playing, flagged.
        XCTAssertEqual(d(.enabled, .requiresApproval, responding: true), .init(phase: .needsApproval, intent: true, rendererOwns: true))
    }

    func testMissingOrPartialAgents() {
        XCTAssertEqual(d(.notFound, .enabled), .init(phase: .missing, intent: true, rendererOwns: false))
        XCTAssertEqual(d(.notRegistered, .enabled), .init(phase: .missing, intent: true, rendererOwns: false))
        XCTAssertEqual(d(.enabled, .notFound, responding: true), .init(phase: .unguarded, intent: true, rendererOwns: true))
    }

    func testStartupGraceThenLocalTakeover() {
        XCTAssertEqual(d(.enabled, .enabled, since: 3), .init(phase: .starting, intent: true, rendererOwns: true))
        XCTAssertEqual(d(.enabled, .enabled, since: 20), .init(phase: .notResponding, intent: true, rendererOwns: false))
        XCTAssertEqual(d(.enabled, .enabled), .init(phase: .notResponding, intent: true, rendererOwns: false))
    }

    /// Local takeover can't double-render: while a (possibly hung) renderer holds the
    /// engine lock, the app's engine can't take it.
    func testEngineLockAdmitsOnlyOneEngine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("st-lock-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let renderer = FileLock(url), app = FileLock(url)
        XCTAssertTrue(renderer.tryLock())
        XCTAssertFalse(app.tryLock())
        renderer.unlock()
        XCTAssertTrue(app.tryLock())
    }
}

/// Back on StudioTools Stereo with a fallback record left by the guardian: the pair's
/// speakers follow the one volume, so the record's older level and mute must not return.
@MainActor
final class FallbackReentryTests: XCTestCase {
    private var dir: URL!
    private var service: RendererService?
    private var left: String { SampleSetup.leftSpeakers.uid }
    private var right: String { SampleSetup.rightSpeakers.uid }

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/stf-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        MainActor.assumeIsolated { service?.terminate() }
        try? FileManager.default.removeItem(at: dir)
    }

    func testRendererScansOncePerTickAndFollowsMuteOnSyncTick() throws {
        for audio in [SampleSetup.audio(), SampleSetup.audioWithNative()] {
            let store = InMemoryPreferencesStore()
            let model = DisplaysModel(brightness: SampleSetup.brightness(), audio: audio, store: store, engine: FakeFanOutEngine())
            model.enableStereoPair()
            let paths = ServicePaths(directory: dir.appendingPathComponent(model.usesNative ? "native" : "aggregate"))
            let renderer = RendererService(paths: paths, audio: audio, store: store, engine: FakeFanOutEngine(), version: "test")
            try renderer.start()
            defer { renderer.terminate() }
            XCTAssertNotNil(renderer.model.engineRoute)
            let reads = audio.outputReads
            renderer.tick()
            renderer.tick()
            if model.usesNative { audio.mutes[NativeOutput.uid] = true }
            renderer.tick() // Fourth tick, including the one in start().
            if model.usesNative {
                XCTAssertEqual(audio.mutes[left], true)
                XCTAssertEqual(audio.mutes[right], true)
            }
            renderer.tick()
            XCTAssertEqual(audio.outputReads - reads, 4)
        }
    }

    /// Playing at `master` (screens following), then the guardian fell back to `target`
    /// and wrote `record`; the user picks StudioTools Stereo again and the renderer runs.
    private func reenter(master: Double, muted: Bool, record: FallbackRecord, setup: (FakeAudioSystem) -> Void = { _ in })
        throws -> (FakeAudioSystem, writes: [String]) {
        let a = SampleSetup.audioWithNative()
        let store = InMemoryPreferencesStore()
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: store, engine: FakeFanOutEngine())
        m.enableStereoPair()
        m.setVolume(master)
        m.setMuted(muted)
        XCTAssertTrue(store.stored.screensFollowVolume)
        setup(a)
        let paths = ServicePaths(directory: dir.appendingPathComponent("svc"))
        try paths.prepare()
        try record.write(paths.fallbackRecord)
        let start = a.log.count
        let s = RendererService(paths: paths, audio: a, store: store, engine: FakeFanOutEngine(), version: "test")
        service = s
        try s.start()
        for _ in 0..<8 { s.tick() }
        XCTAssertNil(FallbackRecord.read(paths.fallbackRecord), "record consumed")
        XCTAssertEqual(s.model.engineRoute?.source, .native)
        return (a, Array(a.log[start...]))
    }

    private func record(_ target: String, original: Double, applied: Double, originalMuted: Bool = false, appliedMuted: Bool? = nil) -> FallbackRecord {
        FallbackRecord(from: NativeOutput.uid, target: target, reason: "renderer stopped", date: Date(),
                       originalVolume: original, originalMuted: originalMuted, appliedVolume: applied, appliedMuted: appliedMuted)
    }

    func testStaleHigherLevelIsNotRestoredOnAPairSpeaker() throws {
        let (a, writes) = try reenter(master: 0.2, muted: false, record: record(left, original: 0.9, applied: 0.2))
        for line in writes where line.hasPrefix("volume ") && (line.contains(left) || line.contains(right)) {
            XCTAssertLessThanOrEqual(Double(line.split(separator: " ")[2])!, 0.2 + 1e-9, line)
        }
        XCTAssertEqual(a.volumes[left]!, 0.2, accuracy: 1e-9)
        XCTAssertEqual(a.volumes[right]!, 0.2, accuracy: 1e-9)
        XCTAssertEqual(a.volumes[NativeOutput.uid]!, 0.2, accuracy: 1e-9)
    }

    func testStaleUnmuteIsNotRestoredWhileTheVolumeIsMuted() throws {
        let (a, writes) = try reenter(master: 0.2, muted: true,
                                      record: record(right, original: 0.9, applied: 0.2, originalMuted: false, appliedMuted: true))
        XCTAssertFalse(writes.contains { $0.hasPrefix("mute ") && $0.hasSuffix("false") && ($0.contains(left) || $0.contains(right)) }, "\(writes)")
        XCTAssertFalse(writes.contains { $0.hasPrefix("volume ") && ($0.contains(left) || $0.contains(right)) && Double($0.split(separator: " ")[2])! > 0.2 + 1e-9 }, "\(writes)")
        XCTAssertEqual(a.mutes[left], true)
        XCTAssertEqual(a.mutes[right], true)
    }

    func testUnrelatedOutputStillGetsItsLevelBack() throws {
        let (a, _) = try reenter(master: 0.2, muted: false, record: record(SampleSetup.headphones.uid, original: 0.9, applied: 0.2)) {
            $0.volumes[SampleSetup.headphones.uid] = 0.2
        }
        XCTAssertEqual(a.volumes[SampleSetup.headphones.uid], 0.9)
        XCTAssertEqual(a.volumes[left]!, 0.2, accuracy: 1e-9)
    }
}
