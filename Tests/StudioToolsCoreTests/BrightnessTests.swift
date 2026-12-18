import XCTest
@testable import StudioToolsCore

final class BrightnessLinkerTests: XCTestCase {
    let a = SampleSetup.leftDisplay.key
    let b = SampleSetup.rightDisplay.key
    let t0 = Date(timeIntervalSince1970: 1_000)

    func testFirstObservationIsBaselineOnly() {
        var l = BrightnessLinker(displays: [a, b])
        XCTAssertEqual(l.observe([a: 0.3, b: 0.9], now: t0), [], "No magic change on launch even when mismatched")
        XCTAssertEqual(l.observe([a: 0.3, b: 0.9], now: t0 + 1), [])
    }

    func testChangeOnEitherDisplayIsMirroredOnce() {
        var l = BrightnessLinker(displays: [a, b])
        _ = l.observe([a: 0.5, b: 0.5], now: t0)
        XCTAssertEqual(l.observe([a: 0.6, b: 0.5], now: t0 + 1), [BrightnessWrite(display: b, value: 0.6)])
        XCTAssertEqual(l.observe([a: 0.6, b: 0.6], now: t0 + 1.2), [], "Echo of our own write is ignored")
        XCTAssertEqual(l.observe([a: 0.6, b: 0.3], now: t0 + 5), [BrightnessWrite(display: a, value: 0.3)], "Other direction works too")
        XCTAssertEqual(l.observe([a: 0.3, b: 0.3], now: t0 + 5.1), [])
    }

    func testRampOnTargetDuringSettleDoesNotBounceBack() {
        var l = BrightnessLinker(displays: [a, b], settleInterval: 1)
        _ = l.observe([a: 0.5, b: 0.5], now: t0)
        XCTAssertEqual(l.observe([a: 0.8, b: 0.5], now: t0 + 1).count, 1)
        // Hardware animates b toward 0.8; readings mid-ramp must not drive a.
        XCTAssertEqual(l.observe([a: 0.8, b: 0.62], now: t0 + 1.2), [])
        XCTAssertEqual(l.observe([a: 0.8, b: 0.75], now: t0 + 1.5), [])
        XCTAssertEqual(l.observe([a: 0.8, b: 0.8], now: t0 + 1.9), [])
        XCTAssertEqual(l.observe([a: 0.8, b: 0.8], now: t0 + 3), [])
    }

    func testTrimOffsetsTargetAndClamps() {
        var l = BrightnessLinker(displays: [a, b], trims: [b: -0.1])
        _ = l.observe([a: 0.5, b: 0.4], now: t0)
        XCTAssertEqual(l.observe([a: 0.7, b: 0.4], now: t0 + 1), [BrightnessWrite(display: b, value: 0.6)])
        XCTAssertEqual(l.observe([a: 0.7, b: 0.6], now: t0 + 5), [])
        let w = l.observe([a: 0.7, b: 0.95], now: t0 + 6)
        XCTAssertEqual(w, [BrightnessWrite(display: a, value: 1.0)], "0.95 + 0.1 clamps to 1")
        XCTAssertEqual(l.observe([a: 0.05, b: 0.95], now: t0 + 9).first?.value, 0, "0.05 - 0.1 clamps to 0")
    }

    func testSimultaneousChangeRebaselinesWithoutWriting() {
        var l = BrightnessLinker(displays: [a, b])
        _ = l.observe([a: 0.5, b: 0.6], now: t0)
        XCTAssertEqual(l.observe([a: 0.2, b: 0.25], now: t0 + 1), [], "System dimming both displays is not fought")
        XCTAssertEqual(l.observe([a: 0.2, b: 0.25], now: t0 + 2), [])
    }

    func testMissingDisplayResetsAndNextReadingIsBaseline() {
        var l = BrightnessLinker(displays: [a, b])
        _ = l.observe([a: 0.5, b: 0.5], now: t0)
        XCTAssertEqual(l.observe([a: 0.5], now: t0 + 1), [])
        XCTAssertFalse(l.hasBaseline)
        XCTAssertEqual(l.observe([a: 0.9, b: 0.1], now: t0 + 2), [], "Reconnect does not force a value")
    }

    func testSmallJitterIgnored() {
        var l = BrightnessLinker(displays: [a, b])
        _ = l.observe([a: 0.5, b: 0.5], now: t0)
        XCTAssertEqual(l.observe([a: 0.503, b: 0.5], now: t0 + 1), [])
    }

    func testCalibrationRoundTripsIncludingXDRHeadroom() throws {
        let c = try XCTUnwrap(BrightnessCalibration(studio: a, xdr: b, matches: [0.8, 0.61, 0.43, 0.18]))
        XCTAssertEqual(c.xdrSetting(for: 0.125), 0.09, accuracy: 1e-9)
        XCTAssertEqual(c.xdrSetting(for: 0.625), 0.52, accuracy: 1e-9)
        XCTAssertEqual(c.xdrSetting(for: 2), 1)
        XCTAssertEqual(c.xdrSetting(for: -0.1), 0)
        for i in 0...120 {
            let level = Double(i) / 100
            XCTAssertEqual(c.sharedLevel(forXDR: c.xdrSetting(for: level)), level, accuracy: 1e-9)
        }
        for invalid in [[0.8, 0.6], [0.8, 0.6, 0.6, 0.1], [1.1, 0.7, 0.5, 0.2], [1, 0.5, 0.6, 0.1]] {
            XCTAssertNil(BrightnessCalibration(studio: a, xdr: b, matches: invalid))
        }
    }
}

@MainActor
final class DisplaysModelBrightnessTests: XCTestCase {
    var clock = Date(timeIntervalSince1970: 5_000)

    private func make(linked: Bool = true) -> (DisplaysModel, FakeBrightnessSystem, FakeAudioSystem, InMemoryPreferencesStore) {
        let b = SampleSetup.brightness()
        let a = SampleSetup.audio()
        var p = Preferences()
        p.brightnessLinked = linked
        let store = InMemoryPreferencesStore(p)
        let m = DisplaysModel(brightness: b, audio: a, store: store, now: { [unowned self] in clock })
        return (m, b, a, store)
    }

    func testLaunchIsReadOnly() {
        let (m, b, a, store) = make()
        m.tick()
        clock += 1
        m.tick()
        XCTAssertTrue(b.writes.isEmpty, "Mismatched displays (0.76 vs 0.84) are left alone at launch")
        XCTAssertTrue(a.log.isEmpty)
        XCTAssertEqual(store.saveCount, 0)
        XCTAssertEqual(m.left.display, SampleSetup.leftDisplay.key)
        XCTAssertEqual(m.autoBrightnessDisplays, ["Studio Display XDR"])
    }

    func testSeparateBrightnessUpdatesMirrorFromEitherDisplay() {
        let (m, b, _, _) = make()
        m.tick()
        b.values[3] = 0.4 // user changes left screen
        clock += 0.25; m.tick()
        XCTAssertEqual(b.writes.count, 1)
        XCTAssertEqual(b.writes.last?.0, 2)
        XCTAssertEqual(b.writes.last!.1, 0.4, accuracy: 1e-9)
        clock += 0.25; m.tick()
        XCTAssertEqual(b.writes.count, 1, "No write loop")

        clock += 3
        b.values[2] = 0.9 // later, user changes right screen
        m.tick()
        XCTAssertEqual(b.writes.count, 2)
        XCTAssertEqual(b.writes.last?.0, 3)
        XCTAssertEqual(b.writes.last!.1, 0.9, accuracy: 1e-9)
        XCTAssertFalse(b.writes.contains { $0.0 == 1 }, "Built-in display is never touched")
    }

    func testUnlinkedNeverMirrors() {
        let (m, b, _, _) = make(linked: false)
        m.tick()
        b.values[3] = 0.1
        clock += 1; m.tick()
        XCTAssertTrue(b.writes.isEmpty)
    }

    func testSharedSliderAndTrim() {
        let (m, b, _, _) = make()
        m.tick()
        m.setTrim(0.1, for: SampleSetup.rightDisplay.key)
        XCTAssertEqual(b.values[2]!, 0.86, accuracy: 1e-9, "Right follows left + trim")
        m.setSharedBrightness(0.5)
        XCTAssertEqual(b.values[3]!, 0.5, accuracy: 1e-9)
        XCTAssertEqual(b.values[2]!, 0.6, accuracy: 1e-9)
        let count = b.writes.count
        clock += 0.3; m.tick()
        XCTAssertEqual(b.writes.count, count)
    }

    func testVisualMatchesPersistAndLinkInBothDirections() throws {
        let (m, b, a, store) = make(linked: false)
        b.auto[2] = false
        m.setTrim(0.1, for: SampleSetup.rightDisplay.key)
        m.beginBrightnessTrial()
        for (reference, value) in zip([1.0, 0.75, 0.5, 0.25], [0.8, 0.6, 0.42, 0.18]) {
            XCTAssertEqual(b.values[3], reference)
            m.adjustTrialXDR(value)
            m.tick()
            XCTAssertEqual(b.values[3], reference)
            XCTAssertNil(store.stored.brightnessCalibration)
            m.acceptBrightnessStep()
        }
        XCTAssertNil(m.brightnessTrial)
        XCTAssertTrue(store.stored.brightnessLinked)
        XCTAssertEqual(b.values[3], 0.76)
        XCTAssertEqual(b.values[2]!, 0.608, accuracy: 1e-9)
        let prefs = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(store.stored))
        let next = DisplaysModel(brightness: b, audio: a, store: InMemoryPreferencesStore(prefs), now: { self.clock })
        next.swapSides()
        next.setSharedBrightness(1)
        XCTAssertEqual(b.values[3], 1)
        XCTAssertEqual(b.values[2], 0.8)
        next.setSharedBrightness(1.12)
        XCTAssertEqual(next.sharedBrightness!, 1.12, accuracy: 1e-9)
        XCTAssertEqual(b.values[2]!, 0.92, accuracy: 1e-9)
        XCTAssertEqual(next.brightnessMismatch!, 0, accuracy: 1e-9)
        next.setSharedBrightness(2)
        XCTAssertEqual(b.values[2], 1)
        XCTAssertEqual(b.values[3], 1)
        next.tick()
        clock += 2
        b.values[2] = 0.51
        next.tick()
        XCTAssertEqual(b.values[3]!, 0.625, accuracy: 1e-9)
        clock += 2
        b.values[3] = 0.375
        next.tick()
        XCTAssertEqual(b.values[2]!, 0.3, accuracy: 1e-9)
        next.removeBrightnessCalibration()
        next.setSharedBrightness(0.5)
        XCTAssertEqual(b.values[2]!, 0.6, accuracy: 1e-9)
        XCTAssertFalse(b.writes.contains { $0.0 == 1 || !(0...1).contains($0.1) })
    }

    func testTrialRejectsDriftAndNonDescendingMatchesAndRestoresOnCancel() {
        let (m, b, _, store) = make()
        let before = b.values
        m.beginBrightnessTrial()
        XCTAssertTrue(b.writes.isEmpty, "Automatic brightness is on")
        b.auto[2] = false
        m.beginBrightnessTrial()
        m.adjustTrialXDR(0.78)
        m.tick()
        XCTAssertEqual(b.values[3], 1)
        b.values[3] = 0.95
        m.acceptBrightnessStep()
        XCTAssertEqual(m.brightnessTrial?.step, 0)
        XCTAssertTrue(m.trialProblem != nil)
        m.retryBrightnessStep()
        m.acceptBrightnessStep()
        m.adjustTrialXDR(0.79)
        m.acceptBrightnessStep()
        XCTAssertEqual(m.brightnessTrial?.step, 1)
        XCTAssertTrue(m.trialProblem != nil)
        m.previousBrightnessStep()
        XCTAssertEqual(b.values[2], 0.78)
        m.cancelBrightnessTrial()
        m.tick()
        XCTAssertEqual(b.values, before)
        XCTAssertEqual(store.saveCount, 0)
        XCTAssertTrue(m.prefs.brightnessLinked)
    }

    func testInterruptedTrialNeverRestoresOntoReplacementDisplay() {
        let (m, b, _, store) = make()
        b.auto[2] = false
        m.beginBrightnessTrial()
        m.adjustTrialXDR(0.72)
        b.list[0].key.serial = 99
        b.values[2] = 0.3
        m.devicesChanged()
        XCTAssertNil(m.brightnessTrial)
        XCTAssertEqual(b.values[3], 0.76)
        XCTAssertEqual(b.values[2], 0.3)
        XCTAssertNil(store.stored.brightnessCalibration)
        XCTAssertTrue(m.message != nil)
    }

    func testRecalibrationPreservesProfileOnSleepAndConflictingSave() throws {
        let (m, b, _, store) = make()
        b.auto[2] = false
        let first = try XCTUnwrap(BrightnessCalibration(studio: SampleSetup.leftDisplay.key,
            xdr: SampleSetup.rightDisplay.key, matches: [1, 0.7, 0.4, 0.2]))
        store.stored.brightnessCalibration = first
        m.reloadPreferences()
        let original = b.values
        m.beginBrightnessTrial()
        m.systemWillSleep(stopAudio: false)
        XCTAssertNil(m.brightnessTrial)
        XCTAssertEqual(b.values, original)
        XCTAssertEqual(store.stored.brightnessCalibration, first)
        m.systemDidWake(settle: 0)
        m.tick()
        m.beginBrightnessTrial()
        store.stored.brightnessCalibration = nil
        for value in [0.82, 0.62, 0.45, 0.22] {
            m.adjustTrialXDR(value)
            m.acceptBrightnessStep()
        }
        XCTAssertTrue(m.trialProblem != nil)
        XCTAssertNil(store.stored.brightnessCalibration)
        m.cancelBrightnessTrial()
        XCTAssertEqual(b.values, original)
    }

    func testSleepAndWakeTakeFreshBaseline() {
        let (m, b, _, _) = make()
        m.tick()
        m.systemWillSleep()
        b.values[3] = 0.2
        b.values[2] = 0.95
        m.systemDidWake(settle: 2)
        clock += 1; m.tick()
        clock += 1.5; m.tick()
        clock += 0.3; m.tick()
        XCTAssertTrue(b.writes.isEmpty, "Wake values are adopted, not reconciled")
        b.values[3] = 0.3
        clock += 0.3; m.tick()
        XCTAssertEqual(b.writes.count, 1)
    }

    func testDisplayUnplugPausesLink() {
        let (m, b, _, _) = make()
        m.tick()
        b.list.removeAll { $0.runtimeID == 2 }
        b.values[2] = nil
        m.devicesChanged()
        b.values[3] = 0.2
        clock += 1; m.tick()
        XCTAssertTrue(b.writes.isEmpty)
        XCTAssertFalse(m.canLinkBrightness)
    }

    func testStereoPairFlowThroughModel() {
        let (m, _, a, store) = make()
        XCTAssertEqual(m.pairState, .off)
        m.enableStereoPair()
        XCTAssertEqual(m.pairState, .active)
        XCTAssertEqual(store.stored.left.speakerUID, SampleSetup.leftSpeakers.uid)
        m.setVolume(0.3)
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.3)
        XCTAssertEqual(a.volumes[SampleSetup.rightSpeakers.uid], 0.3)
        XCTAssertFalse(m.handleVolumeKey(.up), "Volume keys are opt-in")
        m.setVolumeKeysEnabled(true)
        XCTAssertTrue(m.handleVolumeKey(.up))
        m.disableStereoPair()
        XCTAssertEqual(a.defaultUID, SampleSetup.rightSpeakers.uid)
        XCTAssertFalse(m.handleVolumeKey(.up))
    }

    func testEditsWhilePairRunsArePendingUntilApplied() {
        let a = SampleSetup.audio()
        let store = InMemoryPreferencesStore()
        let m = DisplaysModel(brightness: SampleSetup.brightness(), audio: a, store: store, engine: FakeFanOutEngine())
        m.enableStereoPair()
        let before = a.log.count
        m.swapSides()
        XCTAssertEqual(a.log.count, before, "Edits alone never change the live route")
        XCTAssertEqual(m.pendingChanges, ["Left and right speakers are swapped"])
        XCTAssertEqual(m.volumeUIDs, [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid], "Volume follows the live pair")

        m.applyPendingChanges()
        XCTAssertEqual(m.pendingChanges, [])
        XCTAssertEqual(m.pairState, .active)
        XCTAssertEqual(a.aggregates[AggregatePlan.uid], [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertEqual(a.stereo[AggregatePlan.uid]?.0, 1)
        XCTAssertEqual(a.stereo[AggregatePlan.uid]?.1, 10)
        XCTAssertEqual(store.stored.appliedRoute?.subdevices, [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertNil(m.message)
    }

    func testVolumeFailuresNameTheSpeaker() {
        let (m, _, a, _) = make()
        m.enableStereoPair()
        m.setVolumeKeysEnabled(true)
        a.failing = ["volume:\(SampleSetup.rightSpeakers.uid)"]
        m.setVolume(0.2)
        XCTAssertEqual(a.volumes[SampleSetup.leftSpeakers.uid], 0.2)
        XCTAssertTrue(m.message?.contains("failed on Studio Display XDR Speakers") == true, m.message ?? "nil")
        m.message = nil
        XCTAssertTrue(m.handleVolumeKey(.up), "Consumed while the pair is selected")
        XCTAssertTrue(m.message?.hasPrefix("Volume key:") == true, m.message ?? "nil")

        a.defaultUID = SampleSetup.headphones.uid
        let count = a.log.count
        XCTAssertFalse(m.handleVolumeKey(.up), "Other output: pass the key to macOS")
        XCTAssertEqual(a.log.count, count)
    }
}
