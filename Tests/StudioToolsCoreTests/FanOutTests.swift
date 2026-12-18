import CoreAudio
import XCTest
@testable import StudioToolsCore

/// Synthetic Core Audio buffer list: `layout` gives channels per buffer
/// ([8, 8] = two interleaved 8-channel streams, sixteen 1s = deinterleaved).
private final class Buffers {
    let list: UnsafeMutableAudioBufferListPointer
    let layout: [Int]
    let frames: Int
    private var storage: [UnsafeMutablePointer<Float>] = []

    init(_ layout: [Int], frames: Int, fill: Float = 0) {
        self.layout = layout
        self.frames = frames
        list = AudioBufferList.allocate(maximumBuffers: layout.count)
        for (i, n) in layout.enumerated() {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n * frames)
            p.initialize(repeating: fill, count: n * frames)
            storage.append(p)
            list[i] = AudioBuffer(mNumberChannels: UInt32(n), mDataByteSize: UInt32(n * frames * 4), mData: p)
        }
    }

    deinit {
        storage.forEach { $0.deallocate() }
        free(list.unsafeMutablePointer)
    }

    private func locate(_ lane: Int) -> (UnsafeMutablePointer<Float>, Int, Int) {
        var first = 0
        for (i, n) in layout.enumerated() {
            if lane < first + n { return (storage[i], lane - first, n) }
            first += n
        }
        fatalError("lane \(lane)")
    }

    subscript(lane: Int, frame: Int) -> Float {
        get { let (p, c, n) = locate(lane); return p[frame * n + c] }
        set { let (p, c, n) = locate(lane); p[frame * n + c] = newValue }
    }

    func samples(_ lane: Int) -> [Float] { (0..<frames).map { self[lane, $0] } }
    var lanes: Int { layout.reduce(0, +) }
}

final class XDRPlaybackTests: XCTestCase {
    let xdr = AudioOutputInfo(uid: "x", name: "Studio Display XDR Speakers", outputChannels: 8)
    let studio = AudioOutputInfo(uid: "s", name: "Studio Display Speakers", outputChannels: 8)
    let laptop = AudioOutputInfo(uid: "m", name: "MacBook Pro Speakers", outputChannels: 2)
    let phones = AudioOutputInfo(uid: "p", name: "AirPods", outputChannels: 2)
    let engine = FakeFanOutEngine()

    func testLevelUpdatesSkipInventoryAndStillRespectOutputChanges() throws {
        let audio = FakeAudioSystem(devices: [studio, xdr, phones], defaultUID: "x")
        let session = try XDRPlayback(audio: audio, engine: engine)
        _ = try session.update()
        let reads = audio.outputReads
        audio.volumes["x"] = 0.2
        for _ in 0..<10 { _ = try session.update(refreshDevices: false) }
        XCTAssertEqual(audio.volumes["s"], 0.2)
        audio.mutes["x"] = true
        _ = try session.update(refreshDevices: false)
        XCTAssertEqual(audio.mutes["s"], true)
        XCTAssertEqual(audio.outputReads, reads)
        audio.defaultUID = "p"
        _ = try session.update(refreshDevices: false)
        XCTAssertNil(engine.runningRoute)
        XCTAssertEqual(audio.defaultUID, "p")
    }

    @MainActor
    func testMenuTimingUsesSnapshotUntilDevicesChange() {
        let audio = SampleSetup.audio()
        let model = DisplaysModel(brightness: SampleSetup.brightness(), audio: audio, store: InMemoryPreferencesStore())
        model.setSpeakerDelay(1, side: .right)
        let reads = audio.outputReads
        for _ in 0..<10 { _ = model.timingSummary; _ = model.plan }
        XCTAssertEqual(audio.outputReads, reads)
        audio.devices.removeAll { $0.uid == SampleSetup.rightSpeakers.uid }
        model.devicesChanged()
        XCTAssertNil(model.plan)
    }

    func testLoginUndockedWaitsForSavedSpeakers() throws {
        let audio = FakeAudioSystem(devices: [studio, xdr, laptop], defaultUID: "x")
        let saved = try JSONEncoder().encode(XDRPlayback(audio: audio, engine: engine).speakers)
        audio.devices = [laptop]
        audio.defaultUID = "m"
        let session = try XDRPlayback(audio: audio, engine: engine,
                                      saved: JSONDecoder().decode(XDRPlayback.Speakers.self, from: saved))
        _ = try session.update()
        var other = xdr
        other.uid = "other"
        audio.devices += [studio, other]
        _ = try session.update()
        XCTAssertNil(engine.runningRoute)
        XCTAssertEqual(audio.defaultUID, "m")
        audio.devices = [studio, xdr, laptop]
        _ = try session.update()
        XCTAssertEqual(audio.defaultUID, "x")
        XCTAssertEqual(engine.runningRoute?.speakers, ["s", "x"])
    }

    func testAppChangesRebuildTapButTimingDoesNot() throws {
        let audio = FakeAudioSystem(devices: [studio, xdr], defaultUID: "x")
        let session = try XDRPlayback(audio: audio, engine: engine)
        _ = try session.update()
        session.timing = SpeakerTiming(delayedSpeakerUID: "s", milliseconds: 1.5)
        XCTAssertEqual(engine.delay.left, 1.5)
        XCTAssertEqual(engine.delay.right, 0)
        XCTAssertEqual(engine.log.filter { $0.hasPrefix("start ") }.count, 1)
        session.excludedApps = ["org.example.player"]
        XCTAssertNil(engine.runningRoute)
        _ = try session.update()
        XCTAssertEqual(engine.source?.excludedApps, XDRPlayback.teamsExclusions + ["org.example.player"])
        session.teamsOnXDROnly = false
        XCTAssertNil(engine.runningRoute)
        _ = try session.update()
        XCTAssertEqual(engine.source?.excludedApps, ["org.example.player"])
        session.excludedApps = []
        _ = try session.update()
        XCTAssertEqual(engine.source?.excludedApps, [])
        session.teamsOnXDROnly = true
        _ = try session.update()
        XCTAssertEqual(engine.source?.excludedApps, XDRPlayback.teamsExclusions)
        session.stop()
        XCTAssertNil(engine.runningRoute)
        XCTAssertEqual(audio.defaultUID, "x")
    }

    func testKeysFollowMasterAndFailedMuteReleasesTap() throws {
        let audio = FakeAudioSystem(devices: [xdr, studio], defaultUID: "x")
        let trial = try XDRPlayback(audio: audio, engine: engine)
        audio.volumes["x"] = 0.25
        _ = try trial.update()
        XCTAssertEqual(engine.source, FanOutSource(.xdr, uid: "x", excludedApps: XDRPlayback.teamsExclusions))
        XCTAssertEqual(audio.volumes["s"], 0.25)
        XCTAssertEqual(engine.gain, 1)
        audio.mutes["x"] = true
        _ = try trial.update()
        XCTAssertEqual(engine.gain, 0)
        XCTAssertEqual(audio.mutes["s"], true)
        audio.failing.insert("ignore-mute:s")
        audio.mutes["x"] = false
        XCTAssertThrowsError(try trial.update())
        XCTAssertNil(engine.runningRoute)
        XCTAssertFalse(audio.log.contains { $0.hasPrefix("default") || $0.contains(" x ") })
    }

    func testRedockRestoresOnlyObservedLaptopFallback() throws {
        for choice in [laptop, phones] {
            let audio = FakeAudioSystem(devices: [studio, xdr, laptop, phones], defaultUID: "x")
            let trial = try XDRPlayback(audio: audio, engine: engine)
            _ = try trial.update()
            audio.devices = [laptop, phones]
            audio.defaultUID = "m"
            _ = try trial.update()
            XCTAssertNil(engine.runningRoute)
            audio.defaultUID = choice.uid
            audio.devices.append(studio)
            _ = try trial.update()
            XCTAssertNil(engine.runningRoute)
            audio.devices.append(xdr)
            _ = try trial.update()
            XCTAssertEqual(audio.defaultUID, choice.uid == "m" ? "x" : "p")
            XCTAssertEqual(engine.runningRoute != nil, choice.uid == "m")
            trial.stop()
        }
    }

    func testNoLouderRedockOrStaleRoute() throws {
        let audio = FakeAudioSystem(devices: [xdr, studio, laptop], defaultUID: "x")
        let trial = try XDRPlayback(audio: audio, engine: engine)
        _ = try trial.update()
        audio.devices = [laptop]
        audio.defaultUID = "m"
        audio.mutes["m"] = true
        _ = try trial.update()
        audio.devices += [xdr, studio]
        _ = try trial.update()
        XCTAssertEqual(audio.defaultUID, "m")
        XCTAssertNil(engine.runningRoute)
        audio.defaultUID = "x"
        _ = try trial.update()
        audio.devices[1].preferredStereo = (3, 4)
        XCTAssertThrowsError(try trial.update())
        XCTAssertNil(engine.runningRoute)
    }
}

final class FanOutMixerTests: XCTestCase {
    let frames = 64
    let route = FanOutRoute(try! StereoPlanner.plan(left: SampleSetup.leftSpeakers, right: SampleSetup.rightSpeakers))

    private func signal(_ i: Int, _ scale: Float = 0.5) -> Float { scale * sin(Float(i) * 0.3) }

    /// Source with `left`/`right` on the system stereo lanes and loud junk on every
    /// other lane (surround, LFE), which must never reach the speakers.
    private func source(_ layout: [Int], left: Bool, right: Bool) -> Buffers {
        let b = Buffers(layout, frames: frames)
        for lane in 0..<b.lanes {
            for i in 0..<frames {
                switch lane {
                case route.sourceLeft: b[lane, i] = left ? signal(i) : 0
                case route.sourceRight: b[lane, i] = right ? signal(i, -0.4) : 0
                default: b[lane, i] = 0.9
                }
            }
        }
        return b
    }

    private func render(_ input: Buffers?, outLayout: [Int] = [8, 8]) -> Buffers {
        let out = Buffers(outLayout, frames: frames, fill: 0.7) // stale data must be cleared
        let mixer = warmed(FanOutMixer(route: route, sampleRate: 48_000), layout: outLayout)
        mixer.render(input: input.map { UnsafePointer($0.list.unsafeMutablePointer) }, output: out.list.unsafeMutablePointer, frames: frames)
        return out
    }

    /// Runs past the 20 ms start-up gain fade so later blocks are at full gain.
    @discardableResult
    private func warmed(_ mixer: FanOutMixer, layout: [Int] = [8, 8]) -> FanOutMixer {
        let input = Buffers(layout, frames: 2048)
        let out = Buffers(layout, frames: 2048)
        mixer.render(input: UnsafePointer(input.list.unsafeMutablePointer), output: out.list.unsafeMutablePointer, frames: 2048)
        return mixer
    }

    private func assertSilent(_ out: Buffers, except lanes: Set<Int>, file: StaticString = #filePath, line: UInt = #line) {
        for lane in 0..<out.lanes where !lanes.contains(lane) {
            XCTAssertEqual(out.samples(lane), Array(repeating: 0, count: frames), "lane \(lane + 1) must be silent", file: file, line: line)
        }
    }

    func testXDRReadsOnlyFirstTwoOfEightLanes() throws {
        let plan = try StereoPlanner.plan(left: SampleSetup.leftSpeakers, right: SampleSetup.rightSpeakers)
        let mixer = warmed(FanOutMixer(route: FanOutRoute(plan, source: .xdr), sampleRate: 48_000))
        let input = Buffers([8], frames: frames, fill: 0.9)
        let output = Buffers([8, 8], frames: frames)
        for i in 0..<frames {
            input[0, i] = 0.3
            input[1, i] = -0.4
        }
        mixer.render(input: UnsafePointer(input.list.unsafeMutablePointer), output: output.list.unsafeMutablePointer, frames: frames)
        for lane in [0, 1] { XCTAssertEqual(output.samples(lane), input.samples(0)) }
        for lane in [8, 9] { XCTAssertEqual(output.samples(lane), input.samples(1)) }
        assertSilent(output, except: [0, 1, 8, 9])
    }

    func testRouteForEightPlusEight() {
        XCTAssertEqual(route.sourceLeft, 0)
        XCTAssertEqual(route.sourceRight, 9)
        XCTAssertEqual(route.leftTargets, [0, 1], "Left screen FL + FR")
        XCTAssertEqual(route.rightTargets, [8, 9], "Right screen FL + FR")
        XCTAssertEqual(route.lanes, 16)
        XCTAssertEqual(route.summary, "Left → 1+2, Right → 9+10")
    }

    func testHardLeftReachesOnlyBothFrontsOfLeftScreen() {
        for layout in [[8, 8], Array(repeating: 1, count: 16)] {
            let out = render(source(layout, left: true, right: false), outLayout: layout)
            let expected = (0..<frames).map { signal($0) }
            XCTAssertEqual(out.samples(0), expected)
            XCTAssertEqual(out.samples(1), expected, "Same sample on FR: mono for the whole screen")
            assertSilent(out, except: [0, 1])
        }
    }

    func testHardRightReachesOnlyBothFrontsOfRightScreen() {
        let out = render(source([8, 8], left: false, right: true))
        let expected = (0..<frames).map { signal($0, -0.4) }
        XCTAssertEqual(out.samples(8), expected)
        XCTAssertEqual(out.samples(9), expected)
        assertSilent(out, except: [8, 9])
    }

    func testCenteredPlaysOnAllFourFrontsWithoutCrossfeedOrGain() {
        let input = source([8, 8], left: true, right: true)
        let out = render(input)
        XCTAssertEqual(out.samples(0), input.samples(0))
        XCTAssertEqual(out.samples(1), input.samples(0))
        XCTAssertEqual(out.samples(8), input.samples(9))
        XCTAssertEqual(out.samples(9), input.samples(9))
        assertSilent(out, except: [0, 1, 8, 9])
        let peakIn = (input.samples(0) + input.samples(9)).map(abs).max()!
        let peakOut = (0..<16).flatMap { out.samples($0) }.map(abs).max()!
        XCTAssertLessThanOrEqual(peakOut, peakIn, "Unity gain, nothing summed")
    }

    func testNoInputMeansSilence() {
        assertSilent(render(nil), except: [])
    }

    func testTestToneUsesSameRouteAndReplacesSource() {
        let mixer = warmed(FanOutMixer(route: route, sampleRate: 48_000))
        let input = source([8, 8], left: true, right: true)
        let total = Int(48_000 * FanOutMixer.toneSeconds)
        mixer.startTest(.right)
        var rendered = 0
        var peak: Float = 0
        while rendered < total + 2 * frames {
            let out = Buffers([8, 8], frames: frames, fill: 0.7)
            mixer.render(input: UnsafePointer(input.list.unsafeMutablePointer), output: out.list.unsafeMutablePointer, frames: frames)
            if rendered + frames <= total {
                XCTAssertEqual(out.samples(8), out.samples(9))
                assertSilent(out, except: [8, 9])
                peak = max(peak, out.samples(8).map(abs).max()!)
            } else if rendered >= total {
                XCTAssertEqual(out.samples(0), input.samples(0), "Source resumes after the tone")
            }
            rendered += frames
        }
        XCTAssertGreaterThan(peak, 0.05)
        XCTAssertLessThanOrEqual(peak, FanOutMixer.testAmplitude)
        XCTAssertFalse(mixer.testPlaying)

        let toneOnly = FanOutMixer(route: route, sampleRate: 48_000)
        toneOnly.startTest(.left)
        let out = Buffers([8, 8], frames: frames)
        toneOnly.render(input: nil, output: out.list.unsafeMutablePointer, frames: frames)
        XCTAssertFalse(toneOnly.receivedSound(), "Test tone isn't counted as apps' sound")
    }

    func testReceivedSoundTracksSourceNotJunkLanes() {
        let mixer = FanOutMixer(route: route, sampleRate: 48_000)
        let out = Buffers([8, 8], frames: frames)
        let quiet = source([8, 8], left: false, right: false)
        let playing = source([8, 8], left: false, right: true)
        mixer.render(input: UnsafePointer(quiet.list.unsafeMutablePointer), output: out.list.unsafeMutablePointer, frames: frames)
        XCTAssertFalse(mixer.receivedSound(), "Junk on other lanes isn't apps' stereo")
        mixer.render(input: UnsafePointer(playing.list.unsafeMutablePointer), output: out.list.unsafeMutablePointer, frames: frames)
        XCTAssertTrue(mixer.receivedSound())
        withExtendedLifetime((quiet, playing)) {}
    }

    func testShortBuffersAreSkippedNotOverrun() {
        let input = source([8, 8], left: true, right: true)
        input.list[1].mDataByteSize = 4 // too small for `frames`
        let out = render(input)
        XCTAssertEqual(out.samples(0), input.samples(0))
        assertSilent(out, except: [0, 1])
    }
}

@MainActor
final class FanOutEngineLifecycleTests: XCTestCase {
    private func make() -> (DisplaysModel, FakeAudioSystem, FakeFanOutEngine) {
        let a = SampleSetup.audio()
        let e = FakeFanOutEngine()
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: InMemoryPreferencesStore(), engine: e)
        return (m, a, e)
    }

    func testEachRefreshSharesOneInventoryAndNoticesDisconnects() {
        for audio in [SampleSetup.audio(), SampleSetup.audioWithNative()] {
            let model = DisplaysModel(brightness: SampleSetup.brightness(), audio: audio,
                                      store: InMemoryPreferencesStore(), engine: FakeFanOutEngine())
            model.enableStereoPair()
            XCTAssertNotNil(model.engineRoute)
            let reads = audio.outputReads
            model.refresh()
            XCTAssertEqual(audio.outputReads - reads, 1)
            model.audioLevelsChanged()
            XCTAssertEqual(audio.outputReads - reads, 2)
            XCTAssertNil(model.syncEngine())
            XCTAssertEqual(audio.outputReads - reads, 3)

            audio.devices.removeAll { $0.uid == SampleSetup.rightSpeakers.uid }
            XCTAssertNil(model.syncEngine())
            XCTAssertNil(model.engineRoute)
        }
    }

    func testEngineRunsOnlyWhilePairIsSelected() {
        let (m, a, e) = make()
        XCTAssertNil(e.runningRoute, "Nothing starts on launch while the pair is off")
        m.enableStereoPair()
        XCTAssertEqual(e.runningRoute?.leftTargets, [0, 1])
        XCTAssertEqual(e.runningRoute?.rightTargets, [8, 9])
        XCTAssertEqual(e.log, ["start \(AggregatePlan.uid) [\"\(SampleSetup.leftSpeakers.uid)\", \"\(SampleSetup.rightSpeakers.uid)\"]"])

        a.defaultUID = SampleSetup.headphones.uid
        m.devicesChanged()
        XCTAssertNil(e.runningRoute, "Headphones: stop, leave headphones selected")
        XCTAssertEqual(a.defaultUID, SampleSetup.headphones.uid)

        a.defaultUID = AggregatePlan.uid
        m.devicesChanged()
        XCTAssertNotNil(e.runningRoute)
        m.devicesChanged()
        XCTAssertEqual(e.log.filter { $0.hasPrefix("start") }.count, 2, "No restart when nothing changed")

        m.systemWillSleep(stopAudio: false)
        XCTAssertNotNil(e.runningRoute, "Screens asleep: keep playing")
        m.systemWillSleep()
        XCTAssertNil(e.runningRoute)
        m.devicesChanged()
        XCTAssertNil(e.runningRoute, "Stays stopped until wake")
        m.systemDidWake()
        XCTAssertNotNil(e.runningRoute)

        a.devices.removeAll { $0.uid == SampleSetup.rightSpeakers.uid }
        m.devicesChanged()
        XCTAssertNil(e.runningRoute, "Speaker unplugged: stop")

        m.disableStereoPair()
        XCTAssertNil(e.runningRoute)
    }

    func testEngineFailureTurnsPairOffInsteadOfPlayingOneSpeakerPerScreen() {
        let (m, a, e) = make()
        e.failStart = true
        m.enableStereoPair()
        XCTAssertNil(e.runningRoute)
        XCTAssertFalse(a.aggregateExists(uid: AggregatePlan.uid))
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid, "Previous output restored")
        XCTAssertTrue(m.message?.contains("pair was turned off") == true, m.message ?? "nil")
        XCTAssertEqual(m.pairState, .off)
    }

    func testApplyRestartsEngineWithNewRouteAndTestsFollowLiveRoute() {
        let (m, a, e) = make()
        m.enableStereoPair()
        m.swapSides()
        m.testChannel(.left)
        XCTAssertEqual(e.tests.last?.1.leftTargets, [0, 1])
        XCTAssertEqual(e.runningRoute, e.tests.last?.1, "Pending edits: tests play the live route")

        m.applyPendingChanges()
        XCTAssertEqual(a.aggregates[AggregatePlan.uid], [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertEqual(e.log.filter { $0.hasPrefix("start") }.count, 2, "Swapped identical screens is a new route")
        XCTAssertEqual(e.runningRoute?.speakers, [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertTrue(e.log.last?.contains("[\"\(SampleSetup.rightSpeakers.uid)\", \"\(SampleSetup.leftSpeakers.uid)\"]") == true, e.log.last ?? "")
    }

    func testTestToneWithPairOffUsesEditedSetup() {
        let (m, _, e) = make()
        m.testChannel(.right)
        XCTAssertNil(e.runningRoute)
        XCTAssertEqual(e.tests.map(\.0), [.right])
        XCTAssertEqual(e.tests.first?.1.rightTargets, [8, 9])
    }

    // MARK: Relaunch, wake and Apply

    private func relaunch(_ a: FakeAudioSystem, _ store: InMemoryPreferencesStore, failStart: Bool = false) -> (DisplaysModel, FakeFanOutEngine) {
        let e = FakeFanOutEngine()
        e.failStart = failStart
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: store, engine: e)
        m.syncEngineOrFallBack()
        return (m, e)
    }

    private func enabledSetup() -> (FakeAudioSystem, InMemoryPreferencesStore) {
        let a = SampleSetup.audio()
        let store = InMemoryPreferencesStore()
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: store, engine: FakeFanOutEngine())
        m.setLinked(true)
        m.enableStereoPair()
        XCTAssertTrue(store.stored.stereoPlaybackOptIn)
        return (a, store)
    }

    func testPairLeftSelectedByOlderVersionNeverStartsCaptureOnLaunch() throws {
        let (a, store) = enabledSetup()
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.stored)) as! [String: Any]
        old.removeValue(forKey: "stereoPlaybackOptIn")
        store.stored = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: old))
        let writes = a.log.count

        let (m, e) = relaunch(a, store)
        XCTAssertEqual(e.log, [], "No tap or engine without opt-in in this version")
        XCTAssertEqual(a.log.count, writes, "Launch writes nothing")
        XCTAssertEqual(a.defaultUID, AggregatePlan.uid, "Output left as the user had it")
        XCTAssertTrue(m.playbackNeedsStart)
        XCTAssertTrue(m.prefs.brightnessLinked, "Brightness prefs carried over")

        m.enableStereoPair()
        XCTAssertNotNil(e.runningRoute, "Explicit Start opts in")
        XCTAssertFalse(m.playbackNeedsStart)
    }

    func testLaunchWithOptInStartsAndFailureFallsBackLikeEnable() {
        let (a, store) = enabledSetup()
        let (ok, e) = relaunch(a, store)
        XCTAssertNotNil(e.runningRoute)
        XCTAssertFalse(ok.playbackNeedsStart)

        let (m, failed) = relaunch(a, store, failStart: true)
        XCTAssertNil(failed.runningRoute)
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid, "Previous output restored")
        XCTAssertFalse(a.aggregateExists(uid: AggregatePlan.uid))
        XCTAssertEqual(m.pairState, .off)
        XCTAssertFalse(store.stored.stereoPlaybackOptIn)
        XCTAssertTrue(m.message?.contains("Now playing through") == true, m.message ?? "nil")
    }

    func testAggregateEngineKeepsUnityGainUntilItStops() {
        let (a, store) = enabledSetup()
        let (m, e) = relaunch(a, store)
        XCTAssertEqual(e.runningRoute?.source, .pairAggregate)
        XCTAssertEqual(e.gain, 1, "The older aggregate has no volume of its own")
        a.defaultUID = SampleSetup.headphones.uid
        m.audioLevelsChanged()
        XCTAssertEqual(e.gain, 1)
        m.devicesChanged()
        XCTAssertNil(e.runningRoute)
    }

    func testLaunchFailureLeavesHeadphonesAlone() {
        let (a, store) = enabledSetup()
        a.defaultUID = SampleSetup.headphones.uid
        let (m, e) = relaunch(a, store, failStart: true)
        XCTAssertEqual(e.log, [])
        XCTAssertEqual(a.defaultUID, SampleSetup.headphones.uid)
        XCTAssertTrue(a.aggregateExists(uid: AggregatePlan.uid), "Standby pair kept")
        XCTAssertNil(m.message)
    }

    func testWakeAndApplyFailuresTurnPairOff() {
        for step in ["wake", "apply"] {
            let (m, a, e) = make()
            m.enableStereoPair()
            if step == "wake" {
                m.systemWillSleep()
                e.failStart = true
                m.systemDidWake()
            } else {
                m.swapSides()
                e.failStart = true
                m.applyPendingChanges()
            }
            XCTAssertNil(e.runningRoute, step)
            XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid, "\(step): previous output restored, not raw pair")
            XCTAssertFalse(a.aggregateExists(uid: AggregatePlan.uid), step)
            XCTAssertFalse(m.playbackNeedsStart, step)
            XCTAssertTrue(m.message?.contains("pair was turned off") == true, "\(step): \(m.message ?? "nil")")
        }
    }

    private final class Clock { var t = Date(timeIntervalSince1970: 1_000) }

    func testUnsafeRecoveryKeepsOptInAndRetriesWithBackoff() {
        let a = SampleSetup.audio()
        let store = InMemoryPreferencesStore()
        let e = FakeFanOutEngine()
        let clock = Clock()
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: store, engine: e, now: { clock.t })
        m.enableStereoPair()
        m.systemWillSleep()
        e.failStart = true
        a.failing = ["default"]
        m.systemDidWake()
        XCTAssertEqual(a.defaultUID, AggregatePlan.uid, "Not switched; nothing was safe")
        XCTAssertTrue(store.stored.stereoPlaybackOptIn, "Recovery intent kept")
        XCTAssertTrue(m.recoveryPending)
        XCTAssertTrue(a.aggregateExists(uid: AggregatePlan.uid))
        XCTAssertTrue(m.message?.contains("still selected, so nothing plays") == true, m.message ?? "nil")

        a.failing = []
        m.retryRecoveryIfDue()
        XCTAssertEqual(a.defaultUID, AggregatePlan.uid, "Waits out the backoff")
        clock.t += 2.1
        m.retryRecoveryIfDue()
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid, "Recovered on the next attempt")
        XCTAssertFalse(m.recoveryPending)
        XCTAssertFalse(store.stored.stereoPlaybackOptIn)
        XCTAssertFalse(a.aggregateExists(uid: AggregatePlan.uid))
        XCTAssertTrue(m.message?.contains("pair was turned off") == true, m.message ?? "nil")
    }

    func testRecoveryAttemptsAreBounded() {
        let a = SampleSetup.audio()
        let e = FakeFanOutEngine()
        let clock = Clock()
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: InMemoryPreferencesStore(), engine: e, now: { clock.t })
        m.enableStereoPair()
        e.stop()
        e.failStart = true
        a.failing = ["default"]
        for _ in 0..<20 {
            m.syncEngineOrFallBack()
            clock.t += 100
        }
        XCTAssertFalse(m.recoveryPending)
        XCTAssertTrue(m.message?.contains("Choose an output") == true, m.message ?? "nil")
        a.failing = []
        m.syncEngineOrFallBack()
        m.retryRecoveryIfDue()
        XCTAssertEqual(a.defaultUID, AggregatePlan.uid, "No more automatic switches after the last attempt")
        e.failStart = false
        m.applyPendingChanges()
        XCTAssertNotNil(e.runningRoute, "An explicit action starts fresh")
    }
}

/// Speaker timing and native volume in the real mixer, driven by synthetic signals
/// through the native 2-channel source into the 8 + 8 speaker layout.
final class FanOutTimingTests: XCTestCase {
    let plan = try! StereoPlanner.plan(left: SampleSetup.leftSpeakers, right: SampleSetup.rightSpeakers)
    var route: FanOutRoute { FanOutRoute(plan, source: .native) }

    /// Streams `total` frames through `mixer` in `block`-sized callbacks. `input`
    /// gives (left, right) for each absolute frame. Returns each output lane.
    private func run(_ mixer: FanOutMixer, total: Int, block: Int, from start: Int = 0, input: (Int) -> (Float, Float)) -> [[Float]] {
        var lanes = Array(repeating: [Float](), count: 16)
        var done = 0
        while done < total {
            let n = min(block, total - done)
            let inp = Buffers([2], frames: n)
            for i in 0..<n { let (l, r) = input(start + done + i); inp[0, i] = l; inp[1, i] = r }
            let out = Buffers([8, 8], frames: n, fill: 0.7)
            mixer.render(input: UnsafePointer(inp.list.unsafeMutablePointer), output: out.list.unsafeMutablePointer, frames: n)
            for lane in 0..<16 { lanes[lane] += out.samples(lane) }
            done += n
        }
        return lanes
    }

    /// Silence long enough to finish the start-up gain fade.
    private func warm(_ mixer: FanOutMixer) { _ = run(mixer, total: Int(mixer.sampleRate * 0.03), block: 512) { _ in (0, 0) } }

    private func nonzero(_ samples: [Float]) -> [Int: Float] {
        Dictionary(uniqueKeysWithValues: samples.enumerated().filter { $0.element != 0 }.map { ($0.offset, $0.element) })
    }

    func testNativeSourceReadsItsTwoChannelsIntoBothFrontsOfEachScreen() {
        XCTAssertEqual(route.sourceLeft, 0)
        XCTAssertEqual(route.sourceRight, 1)
        XCTAssertEqual(route.leftTargets, [0, 1])
        XCTAssertEqual(route.rightTargets, [8, 9])
        XCTAssertNotEqual(route, FanOutRoute(plan), "Changing source restarts the engine")
    }

    func testImpulseLandsExactlyDelayedOnOnlyTheChosenScreenAtEachRate() {
        let scalar = 0.5
        let gain = NativeVolume.gain(scalar: scalar, muted: false)
        XCTAssertEqual(gain, 0.25)
        for rate in [44_100.0, 48_000, 96_000] {
            for (block, ms) in [(512, 0.0), (333, 0.1), (512, 7.3), (333, 21.7), (1024, 50.0)] {
                for delayed in [Side.left, .right] {
                    let delays = delayed == .left ? (ms, 0.0) : (0.0, ms)
                    let mixer = FanOutMixer(route: route, sampleRate: rate, gain: gain, delay: (delays.0, delays.1))
                    warm(mixer)
                    let start = Int(rate * 0.03)
                    let expected = Int((ms * rate / 1000).rounded())
                    XCTAssertEqual(mixer.appliedDelayFrames.left + mixer.appliedDelayFrames.right, expected)
                    let at = 3 * block - 2 // near a callback edge
                    let lanes = run(mixer, total: at + expected + 2 * block, block: block, from: start) { n in
                        n == start + at ? (0.8, -0.4) : (0, 0)
                    }
                    let lOffset = at + (delayed == .left ? expected : 0)
                    let rOffset = at + (delayed == .right ? expected : 0)
                    let what = "\(rate) Hz, block \(block), \(ms) ms on \(delayed)"
                    for lane in [0, 1] { XCTAssertEqual(nonzero(lanes[lane]), [lOffset: 0.8 * gain], "left lane \(lane + 1), \(what)") }
                    for lane in [8, 9] { XCTAssertEqual(nonzero(lanes[lane]), [rOffset: -0.4 * gain], "right lane \(lane + 1), \(what)") }
                    for lane in 0..<16 where ![0, 1, 8, 9].contains(lane) {
                        XCTAssertTrue(nonzero(lanes[lane]).isEmpty, "lane \(lane + 1) silent, \(what)")
                    }
                }
            }
        }
    }

    func testStepsOfOneTenthMillisecondAreDistinctAt48k() {
        let mixer = FanOutMixer(route: route, sampleRate: 48_000)
        XCTAssertEqual(mixer.frames(0.1), 5)
        XCTAssertEqual(mixer.frames(0.2), 10)
        XCTAssertEqual(mixer.frames(50), 2400)
        XCTAssertEqual(mixer.frames(80), 2400, "Clamped to 50 ms")
        XCTAssertEqual(FanOutMixer(route: route, sampleRate: 192_000).frames(50), 9600, "Fits the delay line")
    }

    func testChangingDelayWhilePlayingIsSmoothAndThenExact() {
        let rate = 48_000.0
        let mixer = FanOutMixer(route: route, sampleRate: rate)
        // Constant level: a click-free change keeps it constant throughout.
        _ = run(mixer, total: 4096, block: 256) { _ in (0.5, 0.5) }
        mixer.setDelay(leftMilliseconds: 0, rightMilliseconds: 12.5)
        let steady = run(mixer, total: 2048, block: 333) { _ in (0.5, 0.5) }
        for lane in [0, 1, 8, 9] { XCTAssertTrue(steady[lane].allSatisfy { abs($0 - 0.5) < 1e-6 }, "lane \(lane + 1) dipped") }
        XCTAssertEqual(mixer.appliedDelayFrames.right, 600)

        // Tone: during the crossfade the output never jumps more than the tone itself does.
        let tone: (Int) -> Float = { Float(0.5 * sin(Double($0) * 2 * .pi * 440 / rate)) }
        var n = 0
        _ = run(mixer, total: 4096, block: 256, from: n) { (tone($0), tone($0)) }
        n += 4096
        mixer.setDelay(leftMilliseconds: 0, rightMilliseconds: 3.1)
        let fading = run(mixer, total: 2048, block: 333, from: n) { (tone($0), tone($0)) }
        let maxToneStep = Float(0.5 * 2 * .pi * 440 / rate)
        for i in 1..<fading[8].count {
            XCTAssertLessThanOrEqual(abs(fading[8][i] - fading[8][i - 1]), maxToneStep * 2 + 1e-4, "jump at \(i)")
        }
        XCTAssertEqual(fading[0], fading[1])
        XCTAssertEqual(fading[8], fading[9])
        XCTAssertEqual(mixer.appliedDelayFrames.right, 149)
        n += 2048
        let after = run(mixer, total: 512, block: 512, from: n) { (tone($0), tone($0)) }
        for i in 0..<512 {
            XCTAssertEqual(after[8][i], tone(n + i - 149), accuracy: 1e-6)
            XCTAssertEqual(after[0][i], tone(n + i), accuracy: 1e-6)
        }
    }

    func testVolumeAndMuteApplyOnceAndRampWithoutJumps() {
        let rate = 48_000.0
        let mixer = FanOutMixer(route: route, sampleRate: rate, gain: NativeVolume.gain(scalar: 1, muted: false))
        let first = run(mixer, total: 2048, block: 512) { _ in (0.8, 0.8) }
        XCTAssertEqual(first[0][0], 0.8 / Float(rate * 0.02), accuracy: 1e-6, "Starts from silence, not full level")
        XCTAssertEqual(first[0][2047], 0.8, accuracy: 1e-6)

        mixer.setGain(NativeVolume.gain(scalar: 0.5, muted: false))
        _ = run(mixer, total: 2048, block: 512) { _ in (0.8, 0.8) }
        let half = run(mixer, total: 64, block: 64) { _ in (0.8, 0.8) }
        XCTAssertEqual(half[0][0], 0.8 * 0.25, accuracy: 1e-6, "scalar 0.5 = -12 dB = x0.25, applied once")
        XCTAssertEqual(20 * log10(Double(half[8][0] / 0.8)), NativeVolume.decibels(scalar: 0.5), accuracy: 0.001)

        mixer.setGain(NativeVolume.gain(scalar: 0.5, muted: true))
        let muting = run(mixer, total: 2048, block: 333) { _ in (0.8, 0.8) }
        let maxStep = 0.8 / Float(rate * 0.02) + 1e-6
        var previous: Float = 0.2
        for s in muting[0] { XCTAssertLessThanOrEqual(abs(s - previous), maxStep); previous = s }
        XCTAssertEqual(muting[0].last, 0)
        XCTAssertEqual(muting[9].last, 0)

        mixer.setGain(1.7)
        XCTAssertEqual(mixer.targetGain, 1, "Never above unity")
    }

    func testSyncClickIsIdenticalOnBothScreensShiftedOnlyByTheDelay() {
        let rate = 48_000.0
        let mixer = FanOutMixer(route: route, sampleRate: rate, gain: 1, delay: (0, 2.0))
        warm(mixer)
        mixer.start(.click)
        XCTAssertTrue(mixer.testPlaying)
        let total = Int(rate * 5) + 512
        let lanes = run(mixer, total: total, block: 333) { _ in (0.9, 0.9) }
        XCTAssertTrue(mixer.clicksPlaying)
        XCTAssertEqual(lanes[0], lanes[1])
        XCTAssertEqual(lanes[8], lanes[9])
        let shift = 96
        XCTAssertEqual(Array(lanes[8][shift...]), Array(lanes[0][..<(lanes[0].count - shift)]))
        XCTAssertTrue(lanes[8][..<shift].allSatisfy { $0 == 0 })
        let peak = lanes[0].map(abs).max()!
        XCTAssertGreaterThan(peak, 0.30)
        XCTAssertLessThanOrEqual(peak, 0.4)
        let onsets = lanes[0].indices.filter { lanes[0][$0] != 0 && ($0 == 0 || lanes[0][$0 - 1] == 0) && ($0 < 2 || lanes[0][$0 - 2] == 0) }
        XCTAssertEqual(onsets.count, 11)
        XCTAssertEqual(onsets.first, 1, "Raised-cosine starts at 0, so the first nonzero sample is 1")
        XCTAssertEqual(onsets.dropFirst().first.map { $0 - 1 }, Int(rate * FanOutMixer.clickInterval))
        for lane in 0..<16 where ![0, 1, 8, 9].contains(lane) { XCTAssertTrue(lanes[lane].allSatisfy { $0 == 0 }) }
    }

    func testFrequencySweepsAlternateThroughDelayAndRestoreMusic() throws {
        let mixer = FanOutMixer(route: FanOutRoute(plan, source: .xdr), sampleRate: 48_000, delay: (40, 0))
        mixer.startMeasurement(response: true)
        let lanes = run(mixer, total: 520_000, block: 511) { _ in (0.2, -0.3) }
        let mic = zip(lanes[0], lanes[8]).map { $0 + 2 * $1 }
        let result = try FrequencyResponse.analyze(mic, rate: 48_000)
        XCTAssertEqual(result.meanDifference, 6.02, accuracy: 0.05)
        XCTAssertFalse(mixer.testPlaying)
        XCTAssertEqual(lanes[0].last, 0.2)
        XCTAssertEqual(lanes[8].last, -0.3)
    }

    @MainActor
    func testMatchedSweepAndOriginalBypass() throws {
        let mixer = FanOutMixer(route: FanOutRoute(plan, source: .xdr), sampleRate: 48_000)
        func measure() throws -> FrequencyResponse.Result {
            mixer.startMeasurement(response: true)
            let lanes = run(mixer, total: 520_000, block: 511) { _ in (0, 0) }
            let mic = zip(lanes[0], lanes[8]).map { $0 + 1.4 * $1 }
            return try FrequencyResponse.analyze(mic, rate: 48_000)
        }
        let original = try measure()
        let match = try SpeakerMatch.fit([original, original, original], speakers: mixer.route.speakers,
                                         microphone: "mic", volume: 0.2, rate: 48_000)
        try mixer.setMatch(match)
        let check = try match.verify(measure())
        XCTAssertLessThan(check.after, 0.2)
        XCTAssertEqual(check.withinTarget, check.total)
        try mixer.setMatch(nil)
        let restored = try measure()
        XCTAssertEqual(restored.meanDifference, original.meanDifference, accuracy: 0.01)
        let other = FanOutMixer(route: FanOutRoute(plan, source: .native), sampleRate: 48_000)
        XCTAssertThrowsError(try other.setMatch(match))
    }

    @MainActor
    func testMatchCutsOppositeSpeakersInDifferentBands() throws {
        let mixer = FanOutMixer(route: FanOutRoute(plan, source: .xdr), sampleRate: 48_000)
        func measure() throws -> FrequencyResponse.Result {
            mixer.startMeasurement(response: true)
            let lanes = run(mixer, total: 520_000, block: 512) { _ in (0, 0) }
            var mic = lanes[0]
            for i in mic.indices {
                // Opposite comb responses from a ten-sample reflection.
                let previous = max(0, i - 10)
                let low = (lanes[0][i] + lanes[0][previous]) / 2
                let high = (lanes[8][i] - lanes[8][previous]) / 2
                mic[i] += 0.5 * low + lanes[8][i] + 0.5 * high
            }
            return try FrequencyResponse.analyze(mic, rate: 48_000)
        }
        let original = try measure()
        let profile = try SpeakerMatch.fit([original, original, original], speakers: mixer.route.speakers,
                                           microphone: "mic", volume: 0.2, rate: 48_000)
        XCTAssertTrue(profile.cuts.contains { $0.frequency != 0 && $0.right })
        XCTAssertTrue(profile.cuts.contains { $0.frequency != 0 && !$0.right })
        try mixer.setMatch(profile)
        let check = try profile.verify(measure())
        XCTAssertLessThan(check.after, check.before * 0.75)
    }

    @MainActor
    func testAdaptiveTransitionsDoNotJumpToDryAudio() throws {
        let mixer = FanOutMixer(route: FanOutRoute(plan, source: .xdr), sampleRate: 48_000)
        let row = [1.0, 2.0, 3.0].map { difference in
            FrequencyResponse.Result(bands: FrequencyResponse.frequencies.map {
                .init(id: $0, left: 0, right: difference)
            }, sampleRate: 48_000)
        }
        let fit = try AdaptiveMatch.fit([row, row, row], levels: [0.1, 0.3, 0.5],
                                        speakers: mixer.route.speakers, mic: "mic", rate: 48_000)
        try mixer.setMatch(fit.profile(at: 0.2))
        _ = run(mixer, total: 2048, block: 128) { _ in (0.5, 0.5) }
        try mixer.setMatch(fit.profile(at: 0.45))
        let changed = run(mixer, total: 2048, block: 128) { _ in (0.5, 0.5) }
        XCTAssertTrue(changed[8].allSatisfy { $0 > 0.31 && $0 < 0.38 })
        mixer.holdMusic(true)
        let held = run(mixer, total: 2048, block: 256) { _ in (0.5, 0.5) }
        XCTAssertEqual(held[8].last, 0)
        mixer.holdMusic(false)
        try mixer.setMatch(nil)
        let original = run(mixer, total: 2048, block: 128) { _ in (0.5, 0.5) }
        XCTAssertEqual(original[8].last, 0.5)
    }

    @MainActor
    func testBalancedReducesSharedPeakOnBothSpeakersAndBypassesCleanly() throws {
        let mixer = FanOutMixer(route: FanOutRoute(plan, source: .xdr), sampleRate: 48_000)
        let shape = FrequencyResponse.Result(bands: FrequencyResponse.frequencies.map { hz in
            let level = hz == 125 ? 8.0 : 0
            return .init(id: hz, left: level, right: level)
        }, sampleRate: 48_000)
        let profile = try SpeakerMatch.fit([shape, shape, shape], speakers: mixer.route.speakers,
                                           microphone: "mic", volume: 0.2, rate: 48_000)
        func measure(_ curve: TargetCurve) throws -> Float {
            try mixer.setMatch(profile, curve: curve)
            let lanes = run(mixer, total: 24_000, block: 333) { i in
                let s = Float(0.4 * sin(2 * Double.pi * 125 * Double(i) / 48_000))
                return (s, s)
            }
            XCTAssertEqual(lanes[0], lanes[8])
            return lanes[0].suffix(12_000).map(abs).max()!
        }
        let original = try measure(.original)
        let balanced = try measure(.balanced)
        XCTAssertTrue(balanced < 0.8 * original)
        let bypass = try measure(.original)
        XCTAssertEqual(bypass, original)
    }

    func testMeasurementIncludesSavedDelayAndResumesMusic() throws {
        let mixer = FanOutMixer(route: FanOutRoute(plan, source: .xdr), sampleRate: 48_000, delay: (2, 0))
        mixer.startMeasurement()
        let lanes = run(mixer, total: 240_000, block: 333) { _ in (0.2, -0.3) }
        // Simulate a mic hearing the XDR five milliseconds after the left display.
        var mic = lanes[0]
        for i in 240..<mic.count { mic[i] += lanes[8][i - 240] }
        let result = try TimingMeasurement.analyze(mic, rate: 48_000)
        XCTAssertEqual(result.rightMinusLeftMS, 3, accuracy: 0.05)
        XCTAssertEqual(result.suggestedDelay(currentLeft: 2, currentRight: 0), 5, accuracy: 0.05)
        XCTAssertFalse(mixer.testPlaying)
        XCTAssertEqual(lanes[0].last, 0.2)
        XCTAssertEqual(lanes[8].last, -0.3)
    }

    func testLiveDelayAndStopKeepMusicRoute() {
        let mixer = FanOutMixer(route: route, sampleRate: 48_000)
        warm(mixer)
        mixer.start(.click)
        _ = run(mixer, total: 12_000, block: 511) { _ in (0, 0) }
        mixer.setDelay(leftMilliseconds: 1, rightMilliseconds: 0)
        let next = run(mixer, total: 13_000, block: 511) { _ in (0, 0) }
        XCTAssertEqual(next[8].firstIndex { $0 != 0 }, 12_001)
        XCTAssertEqual(next[0].firstIndex { $0 != 0 }, 12_049)
        mixer.stopClicks()
        let resumed = run(mixer, total: 25_000, block: 333) { _ in (0.2, -0.3) }
        XCTAssertFalse(mixer.testPlaying)
        XCTAssertTrue(resumed[0].dropFirst(48).allSatisfy { $0 == 0.2 })
        XCTAssertTrue(resumed[8].allSatisfy { $0 == -0.3 })
    }

    func testSafetyMuteSuppressesClicksOnRunningRoute() {
        let mixer = FanOutMixer(route: route, sampleRate: 48_000, gain: 0)
        mixer.start(.click)
        let output = run(mixer, total: 512, block: 128) { _ in (0, 0) }
        XCTAssertTrue(output.allSatisfy { $0.allSatisfy { $0 == 0 } })
    }

    func testTimingClampsAndDecodesTolerantly() throws {
        XCTAssertEqual(SpeakerTiming(milliseconds: 3.14159).milliseconds, 3.1, accuracy: 1e-9)
        XCTAssertEqual(SpeakerTiming(milliseconds: 99).milliseconds, 50)
        XCTAssertEqual(SpeakerTiming(milliseconds: -1).milliseconds, 0)
        XCTAssertEqual(SpeakerTiming(milliseconds: .nan).milliseconds, 0)
        let t = SpeakerTiming(delayedSpeakerUID: "b", milliseconds: 2.5)
        XCTAssertEqual(t.delays(for: ["a", "b"]).left, 0)
        XCTAssertEqual(t.delays(for: ["a", "b"]).right, 2.5)
        XCTAssertEqual(t.delays(for: ["b", "a"]).left, 2.5, "Follows the speakers through a swap")
        XCTAssertEqual(t.delays(for: ["x", "y"]).left + t.delays(for: ["x", "y"]).right, 0)
        let decoded = try JSONDecoder().decode(SpeakerTiming.self, from: Data(#"{"delayedSpeakerUID":"b","milliseconds":500}"#.utf8))
        XCTAssertEqual(decoded.milliseconds, 50)
        let junk = try JSONDecoder().decode(SpeakerTiming.self, from: Data(#"{"milliseconds":"x"}"#.utf8))
        XCTAssertEqual(junk, SpeakerTiming())
    }
}

/// Native StudioTools Stereo mode and speaker timing in the model, with fakes.
@MainActor
final class NativeModeTests: XCTestCase {
    private func make(_ a: FakeAudioSystem = SampleSetup.audioWithNative(), store: InMemoryPreferencesStore = InMemoryPreferencesStore()) -> (DisplaysModel, FakeAudioSystem, FakeFanOutEngine) {
        let e = FakeFanOutEngine()
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: store, engine: e)
        return (m, a, e)
    }

    private func legacyPair(in a: FakeAudioSystem) {
        a.aggregates[AggregatePlan.uid] = [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid]
        a.devices.append(AudioOutputInfo(uid: AggregatePlan.uid, name: "StudioTools Stereo", outputChannels: 16, isAggregate: true, hasVolume: false, hasMute: false))
    }

    func testEnableSelectsNativeOutputAndReadsItsTwoChannels() {
        let (m, a, e) = make()
        XCTAssertTrue(m.nativeInstalled)
        XCTAssertNil(e.runningRoute, "Nothing on launch")
        m.enableStereoPair()
        XCTAssertEqual(a.defaultUID, NativeOutput.uid)
        XCTAssertEqual(e.source, FanOutSource(.native, uid: NativeOutput.uid))
        XCTAssertEqual(e.runningRoute?.sourceLeft, 0)
        XCTAssertEqual(e.runningRoute?.sourceRight, 1)
        XCTAssertEqual(e.runningRoute?.leftTargets, [0, 1])
        XCTAssertEqual(e.runningRoute?.rightTargets, [8, 9])
        XCTAssertEqual(m.prefs.previousOutputUID, SampleSetup.rightSpeakers.uid)
        XCTAssertTrue(m.usesNative)
        XCTAssertEqual(m.pairState, .active)
        XCTAssertFalse(a.aggregateExists(uid: AggregatePlan.uid), "No aggregate in native mode")
        // Upgrade from volume² in the engine: the screens take over at the same loudness (no dB curve: 0.5 × 0.5²).
        XCTAssertEqual(a.volumes[NativeOutput.uid]!, 0.125, accuracy: 1e-9)
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid]!, 0.125, accuracy: 1e-9)
        XCTAssertEqual(a.volumes[SampleSetup.rightSpeakers.uid]!, 0.125, accuracy: 1e-9)
        XCTAssertEqual(e.gain, 1, "Attenuation applied once, by the screens")
        XCTAssertTrue(m.prefs.screensFollowVolume)
        XCTAssertFalse(a.log.contains { $0.contains("AMS2") }, "\(a.log)")
    }

    func testSwitchingFromOlderAggregateRemovesOnlyThatAggregate() {
        let a = SampleSetup.audioWithNative(defaultUID: AggregatePlan.uid)
        legacyPair(in: a)
        let (m, _, e) = make(a)
        XCTAssertFalse(m.usesNative, "The older pair is selected")
        m.enableStereoPair()
        XCTAssertEqual(a.defaultUID, NativeOutput.uid)
        XCTAssertFalse(a.aggregateExists(uid: AggregatePlan.uid))
        XCTAssertEqual(a.aggregates[SampleSetup.userAggregate.uid], [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertNil(m.prefs.previousOutputUID, "The old pair isn't something to go back to")
        XCTAssertEqual(e.runningRoute?.source, .native)
    }

    private func failOnWake(_ m: DisplaysModel, _ e: FakeFanOutEngine) {
        m.systemWillSleep()
        e.failStart = true
        m.systemDidWake()
    }

    func testAutomaticFailureFromMutedNativeKeepsSpeakersMuted() {
        let (m, a, e) = make()
        m.enableStereoPair()
        a.mutes[NativeOutput.uid] = true
        failOnWake(m, e)
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid)
        XCTAssertEqual(a.mutes[SampleSetup.rightSpeakers.uid], true, "Never louder than the muted output")
        XCTAssertEqual(a.volumes[SampleSetup.rightSpeakers.uid]!, 0.125, accuracy: 1e-9)
        XCTAssertFalse(m.prefs.stereoPlaybackOptIn)
        XCTAssertTrue(m.message?.contains("muted") == true, m.message ?? "nil")
    }

    func testAutomaticFailureMatchesNativeVolume() {
        let (m, a, e) = make()
        m.enableStereoPair()
        failOnWake(m, e)
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid)
        XCTAssertEqual(a.volumes[SampleSetup.rightSpeakers.uid] ?? -1, 0.125, accuracy: 1e-9, "The screens already play at the volume")
        XCTAssertEqual(a.mutes[SampleSetup.rightSpeakers.uid], false)
        // Drifted louder before a failure: lowered before the switch.
        let (n, b, f) = make()
        n.enableStereoPair()
        b.volumes[SampleSetup.rightSpeakers.uid] = 0.9
        failOnWake(n, f)
        XCTAssertEqual(b.volumes[SampleSetup.rightSpeakers.uid] ?? -1, 0.125, accuracy: 1e-9)
        XCTAssertTrue(b.log.lastIndex(of: "volume \(SampleSetup.rightSpeakers.uid) 0.125")! < b.log.lastIndex(of: "default \(SampleSetup.rightSpeakers.uid)")!, "Level before switch")
    }

    func testAutomaticFailureWithUnknownNativeVolumeMutes() {
        let (m, a, e) = make()
        m.enableStereoPair()
        a.volumes[NativeOutput.uid] = nil
        failOnWake(m, e)
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid)
        XCTAssertEqual(a.mutes[SampleSetup.rightSpeakers.uid], true)
    }

    func testAutomaticFailureLeavesHeadphonesAlone() {
        let (m, a, e) = make()
        m.enableStereoPair()
        a.defaultUID = SampleSetup.headphones.uid
        failOnWake(m, e)
        XCTAssertEqual(a.defaultUID, SampleSetup.headphones.uid)
        XCTAssertFalse(a.log.contains { $0.contains("headphones") })
    }

    func testDisableRestoresPreviousOutputAndKeepsDriver() {
        let (m, a, e) = make()
        m.enableStereoPair()
        m.disableStereoPair()
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid)
        XCTAssertNil(e.runningRoute)
        XCTAssertTrue(m.nativeInstalled)
        XCTAssertEqual(m.pairState, .off)
    }

    func testHeadphonesStopPlaybackAndAreNotOverridden() {
        let (m, a, e) = make()
        m.enableStereoPair()
        a.defaultUID = SampleSetup.headphones.uid
        m.devicesChanged()
        XCTAssertNil(e.runningRoute)
        XCTAssertEqual(a.defaultUID, SampleSetup.headphones.uid)
        XCTAssertEqual(m.pairState, .standby)
        a.defaultUID = NativeOutput.uid // picked again in Control Center
        m.devicesChanged()
        XCTAssertEqual(e.runningRoute?.source, .native)
    }

    func testPickingNativeWithoutOptInNeverStartsCapture() {
        let (m, a, e) = make()
        a.defaultUID = NativeOutput.uid
        m.devicesChanged()
        XCTAssertNil(e.runningRoute)
        XCTAssertTrue(m.playbackNeedsStart)
        XCTAssertEqual(a.defaultUID, NativeOutput.uid, "User's choice is left alone")
    }

    func testControlCenterVolumeAndMuteReachTheEngine() {
        let (m, a, e) = make()
        m.enableStereoPair()
        a.volumes[NativeOutput.uid] = 0.8
        m.audioLevelsChanged()
        XCTAssertEqual(e.gain, 1)
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.8)
        XCTAssertEqual(a.volumes[SampleSetup.rightSpeakers.uid], 0.8)
        XCTAssertEqual(m.volumeReading?.level, 0.8)
        a.mutes[NativeOutput.uid] = true
        m.audioLevelsChanged()
        XCTAssertEqual(e.gain, 0)
        a.volumes[NativeOutput.uid] = nil // unreadable: silent, not loud
        a.mutes[NativeOutput.uid] = false
        m.audioLevelsChanged()
        XCTAssertEqual(e.gain, 0)
    }

    func testOneVolumeDrivesBothScreensOverTheFullRange() {
        let (m, a, e) = make()
        m.enableStereoPair()
        for v in [1.0, 0.6, 0.05, 0.0] {
            m.setVolume(v)
            XCTAssertEqual(a.volumes[NativeOutput.uid], v)
            XCTAssertEqual(a.volumes[left], v, "left at \(v)")
            XCTAssertEqual(a.volumes[right], v, "right at \(v)")
            XCTAssertEqual(e.gain, v > 0 ? 1 : 0, "attenuation is applied once, by the screens")
        }
        m.setVolume(0.3)
        m.setMuted(true)
        XCTAssertEqual(a.mutes[NativeOutput.uid], true)
        XCTAssertEqual(e.gain, 0)
        XCTAssertEqual(a.volumes[NativeOutput.uid], 0.3)
        // Control Center / volume keys write StudioTools Stereo; the screens follow.
        a.mutes[NativeOutput.uid] = false
        a.volumes[NativeOutput.uid] = 0.9
        m.audioLevelsChanged()
        XCTAssertEqual(a.volumes[left], 0.9)
        XCTAssertEqual(a.volumes[right], 0.9)
        let json = String(data: try! JSONEncoder().encode(m.prefs), encoding: .utf8)!
        XCTAssertFalse(json.lowercased().contains("level"), "no stored ceiling: \(json)")
    }

    private var left: String { SampleSetup.leftSpeakers.uid }
    private var right: String { SampleSetup.rightSpeakers.uid }

    /// Loudness of one screen in dB (device curve plus renderer gain); nil when silent.
    private func heard(_ a: FakeAudioSystem, _ e: FakeFanOutEngine, _ uid: String) -> Double? {
        guard a.mutes[uid] != true, a.mutes[NativeOutput.uid] != true, e.gain > 0, let v = a.volumes[uid], v > 0,
              let db = a.volumeDecibels(scalar: v, uid: uid) else { return nil }
        return db + 20 * log10(Double(e.gain))
    }

    /// Records the loudest each screen got at any point during `body`.
    private func peaks(_ a: FakeAudioSystem, _ e: FakeFanOutEngine, _ body: () -> Void) -> [String: Double] {
        var peak: [String: Double] = [:]
        let sample = { [self] in
            guard e.runningRoute != nil else { return }
            for uid in [left, right] { if let h = heard(a, e, uid) { peak[uid] = max(peak[uid] ?? -.infinity, h) } }
        }
        a.didWrite = sample
        e.didSetGain = sample
        body()
        a.didWrite = nil
        e.didSetGain = nil
        return peak
    }

    /// Starts 0.4-style playback (screens at their own level, renderer at volume²).
    private func legacyPlaying(left l: Double, right r: Double, rightMuted: Bool = false, master: Double) -> (DisplaysModel, FakeAudioSystem, FakeFanOutEngine, InMemoryPreferencesStore) {
        // Settings as 0.4 saved them: applied route and opt-in, screens not yet following.
        let store = InMemoryPreferencesStore()
        let (setup, _, _) = make(store: store)
        setup.enableStereoPair()
        store.stored.screensFollowVolume = false
        let a = SampleSetup.audioWithNative(defaultUID: NativeOutput.uid)
        a.decibelRange = [left: 60, right: 60]
        a.volumes[left] = l
        a.volumes[right] = r
        a.mutes[right] = rightMuted
        a.volumes[NativeOutput.uid] = master
        let (m, _, e) = make(a, store: store)
        return (m, a, e, store)
    }

    func testScreensAt39Point7KeepTheirLoudnessAndGainFullRange() {
        let (m, a, e, store) = legacyPlaying(left: 0.397, right: 0.397, master: 0.5)
        let before = 60 * (0.397 - 1) + 40 * log10(0.5)
        var peak: [String: Double] = [:]
        peak = peaks(a, e) { m.syncEngine() }
        XCTAssertNotNil(e.runningRoute)
        XCTAssertTrue(store.stored.screensFollowVolume)
        let master = a.volumes[NativeOutput.uid]!
        XCTAssertEqual(a.volumes[left]!, master, accuracy: 1e-9)
        XCTAssertEqual(a.volumes[right]!, master, accuracy: 1e-9)
        XCTAssertEqual(heard(a, e, left)!, before, accuracy: 0.1, "same loudness after the switch")
        XCTAssertEqual(heard(a, e, right)!, before, accuracy: 0.1)
        XCTAssertLessThanOrEqual(peak[left] ?? -.infinity, before + 0.1, "never louder during the switch")
        XCTAssertLessThanOrEqual(peak[right] ?? -.infinity, before + 0.1)
        m.setVolume(1)
        XCTAssertEqual(a.volumes[left], 1)
        XCTAssertEqual(heard(a, e, right)!, 0, accuracy: 1e-9, "full range is reachable")
        m.setVolume(0)
        XCTAssertNil(heard(a, e, left))
    }

    /// Live 0.4 readback: master 0.125 unmuted, left screen 1.0, XDR 0.0 and muted.
    func testObservedSplitComesUpMatchedWithoutBoostingTheLeft() {
        let (m, a, e, _) = legacyPlaying(left: 1.0, right: 0.0, rightMuted: true, master: 0.125)
        let before = 40 * log10(0.125) // left screen at 0 dB, renderer at 0.125²
        let peak = peaks(a, e) { m.syncEngine() }
        XCTAssertEqual(a.mutes[right], false)
        XCTAssertEqual(a.volumes[left]!, a.volumes[right]!, accuracy: 1e-9)
        XCTAssertEqual(heard(a, e, left)!, before, accuracy: 0.1)
        XCTAssertEqual(heard(a, e, right)!, before, accuracy: 0.1, "the XDR plays at the left's level")
        XCTAssertLessThanOrEqual(peak[left] ?? -.infinity, before + 0.1)
        XCTAssertLessThanOrEqual(peak[right] ?? -.infinity, before + 0.1)
        // The XDR's level is set before it's unmuted.
        XCTAssertEqual(a.log.filter { $0.contains(right) }.map { String($0.prefix(6)) }, ["volume", "mute f"])
    }

    func testWithoutADecibelCurveTheSwitchErrsQuieter() {
        let (m, a, _, _) = legacyPlaying(left: 0.7, right: 0.4, master: 0.5)
        a.decibelRange = [:]
        m.syncEngine()
        XCTAssertEqual(a.volumes[NativeOutput.uid]!, 0.1, accuracy: 1e-9, "quietest screen × volume²")
        XCTAssertEqual(a.volumes[left]!, 0.1, accuracy: 1e-9)
        // Nothing audible: every screen counts, still no louder.
        let (n, b, _, _) = legacyPlaying(left: 0.6, right: 0.6, master: 0.5)
        b.mutes[left] = true
        b.mutes[right] = true
        n.syncEngine()
        XCTAssertLessThanOrEqual(b.volumes[left]!, 0.6)
        XCTAssertEqual(b.mutes[left], false)
    }

    func testFailedSwitchKeepsTheOlderSchemeAndRetries() {
        let (m, a, e, store) = legacyPlaying(left: 0.5, right: 0.5, master: 0.5)
        a.failing.insert("volume:\(right)")
        m.syncEngine()
        XCTAssertFalse(store.stored.screensFollowVolume)
        XCTAssertEqual(e.gain, 0.25, "still volume² until the screens follow")
        XCTAssertEqual(a.volumes[NativeOutput.uid], 0.5)
        XCTAssertTrue(m.message?.contains("Couldn't set the screens' speakers") == true, m.message ?? "nil")
    }

    func testDriftStaleMuteAndFallbackLevelsAreReMatchedWhileRouting() {
        let (m, a, _) = make()
        m.enableStereoPair()
        let level = a.volumes[NativeOutput.uid]!
        a.volumes[right] = 0.1 // external drift
        m.audioLevelsChanged()
        XCTAssertEqual(a.volumes[right], level)
        a.mutes[left] = true // stale mute
        m.audioLevelsChanged()
        XCTAssertEqual(a.mutes[left], false)

        // A protected fallback lowered the left screen; the user picks StudioTools Stereo again.
        a.defaultUID = left
        m.devicesChanged()
        a.volumes[left] = 0.03
        a.defaultUID = NativeOutput.uid
        m.devicesChanged()
        XCTAssertEqual(a.volumes[left], level)
        // Wake resets.
        m.systemWillSleep()
        a.volumes[right] = 0.2
        m.systemDidWake()
        XCTAssertEqual(a.volumes[right], level)
        // Steady state writes nothing.
        let writes = a.log.count
        m.audioLevelsChanged()
        m.syncEngine()
        XCTAssertEqual(a.log.count, writes)
    }

    func testNativeMuteIsMirroredToBothScreensAndUnmuteRestoresThem() {
        let (m, a, e) = make()
        m.enableStereoPair()
        m.setMuted(true) // menu; Control Center and keys write the same device
        XCTAssertEqual(a.mutes[left], true)
        XCTAssertEqual(a.mutes[right], true)
        XCTAssertEqual(e.gain, 0)
        a.mutes[NativeOutput.uid] = false // unmuted in Control Center
        m.audioLevelsChanged()
        XCTAssertEqual(a.mutes[left], false)
        XCTAssertEqual(a.mutes[right], false)
        XCTAssertEqual(e.gain, 1)
        a.volumes[NativeOutput.uid] = nil // unreadable: silent
        m.audioLevelsChanged()
        XCTAssertEqual(a.mutes[left], true)
        XCTAssertEqual(a.mutes[right], true)
        XCTAssertEqual(e.gain, 0)
    }

    func testAScreenStuckLouderThanTheVolumeSilencesTheRenderer() {
        let (m, a, e) = make()
        m.enableStereoPair()
        m.setVolume(0.3)
        XCTAssertEqual(e.gain, 1)
        a.failing.insert("volume:\(right)")
        a.volumes[right] = 0.9
        m.audioLevelsChanged()
        XCTAssertEqual(e.gain, 0, "never above the chosen volume")
        XCTAssertTrue(m.message?.contains("Studio Display XDR Speakers") == true, m.message ?? "nil")
        // Stuck quieter (or muted) is only quieter: keep playing, still reported.
        a.volumes[right] = 0.1
        m.audioLevelsChanged()
        XCTAssertEqual(e.gain, 1)
    }

    func testInactiveRoutesNeverTouchTheScreens() {
        // Headphones selected.
        let (m, a, _) = make()
        m.enableStereoPair()
        a.defaultUID = SampleSetup.headphones.uid
        m.devicesChanged()
        a.volumes[right] = 0.1
        a.mutes[left] = true
        let writes = a.log.count
        m.audioLevelsChanged()
        m.setVolume(0.8) // only reaches the selected output's volume
        XCTAssertEqual(a.volumes[right], 0.1)
        XCTAssertEqual(a.mutes[left], true)
        XCTAssertFalse(a.log[writes...].contains { $0.contains(left) || $0.contains(right) })
        // Opted in but not started (no capture), and the menu app while the background renderer plays.
        let (n, b, e) = make(SampleSetup.audioWithNative(defaultUID: NativeOutput.uid))
        b.mutes[right] = true
        n.audioLevelsChanged()
        e.isRemote = true
        n.enableStereoPair()
        n.audioLevelsChanged()
        XCTAssertEqual(b.mutes[right], true)
        XCTAssertFalse(b.log.contains { $0.contains(right) && !$0.hasPrefix("default") }, "\(b.log)")
    }

    func testQuitSwitchIsLevelProtected() {
        let (m, a, _) = make()
        m.enableStereoPair()
        m.setVolume(0.25)
        a.volumes[right] = 0.8 // drifted since the last match
        XCTAssertNil(m.prepareToQuit())
        XCTAssertEqual(a.defaultUID, right)
        XCTAssertEqual(a.volumes[right]!, 0.25, accuracy: 1e-9, "No louder than what was heard")
    }

    func testStopWhileQuietLowersTheNextOutputFirst() {
        let (m, a, e) = make()
        m.enableStereoPair() // previous output: the XDR speakers
        m.setVolume(0.2)
        a.volumes[right] = 0.9 // drifted
        let peak = peaks(a, e) { m.disableStereoPair() }
        XCTAssertEqual(a.defaultUID, right)
        XCTAssertEqual(a.volumes[right]!, 0.2, accuracy: 1e-9)
        XCTAssertNil(e.runningRoute)
        XCTAssertFalse(m.prefs.stereoPlaybackOptIn)
        XCTAssertLessThanOrEqual(peak[right] ?? -.infinity, peak[left] ?? 0)
        // The level was lowered before the output was switched.
        let i = a.log.lastIndex { $0.hasPrefix("volume \(right)") }!
        let j = a.log.lastIndex { $0 == "default \(right)" }!
        XCTAssertLessThan(i, j)
    }

    func testStopWhileMutedStaysMuted() {
        let (m, a, e) = make()
        m.enableStereoPair()
        m.setMuted(true)
        a.mutes[right] = false // e.g. unmuted on the screen
        m.disableStereoPair()
        XCTAssertEqual(a.defaultUID, right)
        XCTAssertEqual(a.mutes[right], true, "mute carries over")
        XCTAssertNil(e.runningRoute)
    }

    func testStopThatCantBePreparedKeepsPlaying() {
        let (m, a, e) = make()
        m.enableStereoPair()
        a.failing.insert("mute:\(right)")
        a.failing.insert("mute:\(left)")
        a.failing.insert("default")
        m.setMuted(true)
        m.disableStereoPair()
        XCTAssertEqual(a.defaultUID, NativeOutput.uid)
        XCTAssertNotNil(e.runningRoute, "doesn't stop into silence")
        XCTAssertTrue(m.prefs.stereoPlaybackOptIn)
        XCTAssertTrue(m.message?.contains("Didn't stop") == true, m.message ?? "nil")
    }

    func testStopLeavesAnotherSelectedOutputAlone() {
        let (m, a, _) = make()
        m.enableStereoPair()
        a.defaultUID = SampleSetup.headphones.uid
        m.devicesChanged()
        let writes = a.log.count
        m.disableStereoPair()
        XCTAssertEqual(a.defaultUID, SampleSetup.headphones.uid)
        XCTAssertFalse(a.log[writes...].contains { $0.contains(SampleSetup.headphones.uid) })
    }

    func testVolumeKeysAreNeverTakenInNativeMode() {
        let (m, a, _) = make()
        m.setVolumeKeysEnabled(true)
        m.enableStereoPair()
        let writes = a.log.count
        XCTAssertFalse(m.handleVolumeKey(.up), "macOS handles keys for StudioTools Stereo")
        XCTAssertEqual(a.log.count, writes)
    }

    func testEngineFailureInNativeModeFallsBackToPreviousOutput() {
        let (m, a, e) = make()
        e.failStart = true
        m.enableStereoPair()
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid)
        XCTAssertFalse(m.prefs.stereoPlaybackOptIn)
        XCTAssertTrue(m.message?.contains("pair was turned off") == true, m.message ?? "nil")
    }

    func testTimingDelaysOnlyTheChosenScreenPersistsAndResets() {
        let store = InMemoryPreferencesStore()
        let (m, _, e) = make(store: store)
        XCTAssertEqual(m.timingSummary, "No delay; both screens play together")
        XCTAssertNil(m.delayedSide)
        m.enableStereoPair()
        m.setSpeakerDelay(2.34, side: .right)
        XCTAssertEqual(e.delay.left, 0)
        XCTAssertEqual(e.delay.right, 2.3, accuracy: 1e-9)
        XCTAssertEqual(m.delayedSide, .right)
        XCTAssertEqual(m.timingSummary, "Studio Display XDR Speakers delayed by 2.3 ms")
        XCTAssertEqual(store.stored.speakerTiming.delayedSpeakerUID, SampleSetup.rightSpeakers.uid)

        m.setSpeakerDelay(0.7, side: .left)
        XCTAssertEqual(e.delay.left, 0.7, accuracy: 1e-9)
        XCTAssertEqual(e.delay.right, 0)
        XCTAssertEqual(m.timingSummary, "Studio Display Speakers delayed by 0.7 ms")

        // Survives relaunch and is pushed before the engine starts.
        let (m2, _, e2) = make(SampleSetup.audioWithNative(defaultUID: NativeOutput.uid), store: store)
        m2.syncEngine()
        XCTAssertEqual(m2.speakerTiming.milliseconds, 0.7, accuracy: 1e-9)
        XCTAssertEqual(e2.delay.left, 0.7, accuracy: 1e-9)
        XCTAssertLessThan(e2.log.firstIndex { $0.hasPrefix("delay") } ?? .max, e2.log.firstIndex { $0.hasPrefix("start") } ?? -1, "Delay set before start: \(e2.log)")

        m2.resetSpeakerTiming()
        XCTAssertEqual(e2.delay.left, 0)
        XCTAssertEqual(store.stored.speakerTiming, SpeakerTiming())
        XCTAssertEqual(m2.timingSummary, "No delay; both screens play together")
    }

    func testDelayFollowsThePhysicalScreenThroughASwap() {
        let (m, _, e) = make()
        m.enableStereoPair()
        m.setSpeakerDelay(5, side: .right) // the XDR
        m.swapSides()
        m.applyPendingChanges()
        XCTAssertEqual(e.runningRoute?.speakers.first, SampleSetup.rightSpeakers.uid)
        XCTAssertEqual(e.delay.left, 5, "XDR is now on the left and still delayed")
        XCTAssertEqual(e.delay.right, 0)
    }

    func testSyncClickPlaysThroughTheRunningRouteWithItsDelay() {
        let (m, _, e) = make()
        m.enableStereoPair()
        m.setSpeakerDelay(1.5, side: .left)
        m.playSyncClick()
        XCTAssertEqual(e.signals.count, 1)
        XCTAssertEqual(e.signals.first?.0, .click)
        XCTAssertEqual(e.signals.first?.1.source, .native)
        XCTAssertEqual(e.delay.left, 1.5)
        XCTAssertTrue(m.clicksPlaying)
        m.stopSyncClicks()
        XCTAssertFalse(e.clicksPlaying)
        XCTAssertEqual(e.runningRoute?.source, .native)

        let (idle, _, ie) = make()
        idle.playSyncClick() // pair off: same speakers through a temporary test route
        XCTAssertEqual(ie.signals.first?.0, .click)
        XCTAssertNil(ie.runningRoute)
        idle.stopSyncClicks()
        XCTAssertFalse(ie.clicksPlaying)
    }

    func testIdleRendererAppliesTimingChangesWithoutRestartingClicks() {
        let store = InMemoryPreferencesStore()
        let (m, _, e) = make(store: store)
        m.playSyncClick()
        store.stored.speakerTiming = SpeakerTiming(delayedSpeakerUID: SampleSetup.leftSpeakers.uid, milliseconds: 3)
        m.reloadPreferences()
        XCTAssertNil(m.syncEngine())
        XCTAssertTrue(e.clicksPlaying)
        XCTAssertEqual(e.delay.left, 3)
        XCTAssertEqual(e.signals.count, 1)
    }

    // MARK: Review fixes: gain on output change, quit cleanup

    func testOutputChangeNeverRaisesGainOnRunningNativeEngine() {
        for muted in [false, true] {
            let (m, a, e) = make()
            a.mutes[NativeOutput.uid] = muted
            m.enableStereoPair()
            let expected: Float = muted ? 0 : 1 // the screens apply the volume
            XCTAssertEqual(e.gain, expected)
            let before = e.log.count
            // Headphones picked: the 1 s level poll can run before the device
            // notification stops the engine, which is still reading the native output.
            a.defaultUID = SampleSetup.headphones.uid
            m.audioLevelsChanged()
            XCTAssertEqual(e.runningRoute?.source, .native)
            XCTAssertEqual(e.gain, expected, "muted=\(muted)")
            m.devicesChanged()
            XCTAssertNil(e.runningRoute)
            XCTAssertEqual(e.gain, expected, "Mute/attenuation kept through stop")
            XCTAssertFalse(e.log[before...].contains { $0.hasPrefix("gain") && $0 != "gain \(expected)" }, "\(e.log)")
        }
    }

    func testQuitRestoresPreviousOutputOnlyWhenStudioToolsOwnsIt() {
        let (m, a, e) = make()
        m.enableStereoPair()
        XCTAssertNil(m.prepareToQuit())
        XCTAssertNil(e.runningRoute)
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid)
        XCTAssertTrue(m.prefs.stereoPlaybackOptIn, "Kept for next launch")
        XCTAssertNotNil(m.prefs.appliedRoute)

        let (h, ha, he) = make()
        h.enableStereoPair()
        ha.defaultUID = SampleSetup.headphones.uid
        XCTAssertNil(h.prepareToQuit())
        XCTAssertNil(he.runningRoute)
        XCTAssertEqual(ha.defaultUID, SampleSetup.headphones.uid, "Headphones untouched")
        XCTAssertFalse(ha.log.contains { $0.hasPrefix("default \(SampleSetup.rightSpeakers.uid)") })
    }

    func testQuitSurfacesFailedRestoreAndCanResume() {
        let (m, a, e) = make()
        m.enableStereoPair()
        a.failing.insert("default")
        let problem = m.prepareToQuit()
        XCTAssertNotNil(problem)
        XCTAssertTrue(problem?.contains("Couldn't switch") ?? false, problem ?? "")
        XCTAssertNil(e.runningRoute)
        XCTAssertEqual(a.defaultUID, NativeOutput.uid)
        m.resumeAfterCancelledQuit()
        XCTAssertEqual(e.runningRoute?.source, .native, "Keep running resumes playback")
    }

    func testQuitWithNothingToSwitchToIsReported() {
        let (m, a, _) = make()
        m.enableStereoPair()
        a.devices.removeAll { $0.uid == SampleSetup.leftSpeakers.uid || $0.uid == SampleSetup.rightSpeakers.uid }
        XCTAssertTrue(m.prepareToQuit()?.contains("no other output") ?? false)
        XCTAssertEqual(a.defaultUID, NativeOutput.uid)
    }
}

/// Mixer controls are shared with the I/O thread through lock-free words.
final class FanOutConcurrencyTests: XCTestCase {
    let route = FanOutRoute(try! StereoPlanner.plan(left: SampleSetup.leftSpeakers, right: SampleSetup.rightSpeakers), source: .native)

    func testSharedWordsAreLockFree() {
        XCTAssertTrue(FanOutMixer.isLockFree)
    }

    func testConcurrentControlChangesWhileRenderingStayCoherent() {
        let mixer = FanOutMixer(route: route, sampleRate: 48_000, gain: 0)
        let input = Buffers([2], frames: 512, fill: 0.5)
        let out = Buffers([8, 8], frames: 512)
        let done = DispatchSemaphore(value: 0)
        let stop = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        stop.initialize(to: false)
        defer { stop.deallocate() }
        let inPtr = UnsafePointer(input.list.unsafeMutablePointer), outPtr = out.list.unsafeMutablePointer
        let thread = Thread {
            var maxSample: Float = 0
            var badDelay = false
            while !stop.pointee {
                mixer.render(input: inPtr, output: outPtr, frames: 512)
                for lane in 0..<16 { for i in 0..<512 { maxSample = max(maxSample, abs(out[lane, i])) } }
                let d = mixer.appliedDelayFrames
                if !((d.left == 0 && d.right == 240) || (d.left == 96 && d.right == 0) || (d.left == 0 && d.right == 0)) { badDelay = true }
            }
            XCTAssertLessThanOrEqual(maxSample, 0.5 + 1e-6, "Gain never exceeds 1")
            XCTAssertFalse(badDelay, "Delay pair is always one that was set together")
            done.signal()
        }
        thread.start()
        for i in 0..<20_000 {
            mixer.setGain(Float(i % 11) / 10)
            if i.isMultiple(of: 2) { mixer.setDelay(leftMilliseconds: 0, rightMilliseconds: 5) } else { mixer.setDelay(leftMilliseconds: 2, rightMilliseconds: 0) }
            if i.isMultiple(of: 500) { mixer.start(.click) }
        }
        mixer.setGain(0.3)
        mixer.setDelay(leftMilliseconds: 2, rightMilliseconds: 0)
        Thread.sleep(forTimeInterval: 0.2)
        stop.pointee = true
        done.wait()
        XCTAssertEqual(mixer.targetGain, 0.3)
        mixer.render(input: inPtr, output: outPtr, frames: 512) // let a pending crossfade finish
        XCTAssertEqual(mixer.appliedDelayFrames.left, 96)
        XCTAssertEqual(mixer.appliedDelayFrames.right, 0)
    }

    func testOneLargeCallbackMatchesManySmallOnes() {
        func run(_ blocks: [Int]) -> [Float] {
            let mixer = FanOutMixer(route: route, sampleRate: 48_000, gain: 0.5, delay: (1, 0))
            mixer.start(.click)
            var result: [Float] = []
            for n in blocks {
                let input = Buffers([2], frames: n)
                for i in 0..<n { input[0, i] = 0.2; input[1, i] = -0.2 }
                let out = Buffers([8, 8], frames: n)
                mixer.render(input: UnsafePointer(input.list.unsafeMutablePointer), output: out.list.unsafeMutablePointer, frames: n)
                for i in 0..<n { result += [out[0, i], out[1, i], out[8, i], out[9, i], out[2, i]] }
            }
            return result
        }
        XCTAssertEqual(run([3000]), run([1000, 1000, 1000]))
        XCTAssertEqual(run([3000]), run([511, 2048, 441]))
    }
}
