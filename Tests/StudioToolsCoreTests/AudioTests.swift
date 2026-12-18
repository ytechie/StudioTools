import XCTest
@testable import StudioToolsCore

final class StereoPlannerTests: XCTestCase {
    func testEightPlusEightMapsLeftScreenLeftAndRightScreenRight() throws {
        let plan = try StereoPlanner.plan(left: SampleSetup.leftSpeakers, right: SampleSetup.rightSpeakers)
        XCTAssertEqual(plan.totalOutputChannels, 16)
        XCTAssertEqual(plan.subdevices.map(\.channelOffset), [0, 8])
        XCTAssertEqual(plan.subdevices.map(\.uid), [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid])
        XCTAssertEqual(plan.clockUID, SampleSetup.leftSpeakers.uid)
        XCTAssertEqual(plan.subdevices.map(\.driftCompensation), [false, true])
        XCTAssertEqual(plan.stereoChannels.left, 1)
        XCTAssertEqual(plan.stereoChannels.right, 10, "Right label is channel 2 of the second 8-channel device")
        XCTAssertEqual(plan.leftFront, [1, 2])
        XCTAssertEqual(plan.rightFront, [1, 2])
    }

    func testOffsetsFollowActualChannelCountsAndLabels() throws {
        let left = AudioOutputInfo(uid: "a", name: "A", outputChannels: 6, channelLabels: [3, 4, 1, 2, 5, 6])
        let right = AudioOutputInfo(uid: "b", name: "B", outputChannels: 8, channelLabels: [], preferredStereo: (7, 8))
        let plan = try StereoPlanner.plan(left: left, right: right)
        XCTAssertEqual(plan.subdevices.map(\.channelOffset), [0, 6])
        XCTAssertEqual(plan.stereoChannels.left, 3)
        XCTAssertEqual(plan.stereoChannels.right, 6 + 8)
        XCTAssertEqual(plan.totalOutputChannels, 14)
        XCTAssertEqual(plan.leftFront, [3, 4])
        XCTAssertEqual(FanOutRoute(plan).leftTargets, [2, 3])
        XCTAssertEqual(FanOutRoute(plan).rightTargets, [6 + 6, 6 + 7])
    }

    func testRejectsSameDeviceAndEmptyDevice() {
        XCTAssertThrowsError(try StereoPlanner.plan(left: SampleSetup.leftSpeakers, right: SampleSetup.leftSpeakers))
        let empty = AudioOutputInfo(uid: "z", name: "Z", outputChannels: 0)
        XCTAssertThrowsError(try StereoPlanner.plan(left: empty, right: SampleSetup.rightSpeakers))
    }
}

final class StereoPairControllerTests: XCTestCase {
    private func prefs() -> Preferences {
        var p = Preferences()
        p.left = SideAssignment(display: SampleSetup.leftDisplay.key, speakerUID: SampleSetup.leftSpeakers.uid)
        p.right = SideAssignment(display: SampleSetup.rightDisplay.key, speakerUID: SampleSetup.rightSpeakers.uid)
        return p
    }

    func testEnableCreatesOwnAggregateMapsStereoAndLeavesUserAggregateAlone() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        XCTAssertEqual(c.state(prefs()), .off)
        let updated = try c.enable(prefs())
        XCTAssertEqual(audio.aggregates[AggregatePlan.uid], [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid])
        XCTAssertEqual(audio.stereo[AggregatePlan.uid]?.0, 1)
        XCTAssertEqual(audio.stereo[AggregatePlan.uid]?.1, 10)
        XCTAssertEqual(audio.defaultUID, AggregatePlan.uid)
        XCTAssertEqual(updated.previousOutputUID, SampleSetup.rightSpeakers.uid)
        XCTAssertEqual(c.state(updated), .active)
        XCTAssertEqual(audio.aggregates[SampleSetup.userAggregate.uid], [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertFalse(audio.log.contains { $0.contains("AMS2") }, "User aggregate must never be touched: \(audio.log)")
    }

    func testDisableRestoresPreviousOutputOnlyWhenPairIsSelected() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        var p = try c.enable(prefs())
        audio.defaultUID = SampleSetup.headphones.uid
        XCTAssertEqual(c.state(p), .standby)
        p = try c.disable(p)
        XCTAssertEqual(audio.defaultUID, SampleSetup.headphones.uid, "Headphones stay selected")
        XCTAssertFalse(audio.aggregateExists(uid: AggregatePlan.uid))

        let audio2 = SampleSetup.audio(defaultUID: SampleSetup.headphones.uid)
        let c2 = StereoPairController(audio: audio2)
        let p2 = try c2.enable(prefs())
        _ = try c2.disable(p2)
        XCTAssertEqual(audio2.defaultUID, SampleSetup.headphones.uid, "Restores the output used before enabling")
    }

    func testReconcileRestoresMappingWithoutChangingSelectedOutput() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        let p = try c.enable(prefs())
        audio.defaultUID = SampleSetup.headphones.uid
        audio.stereo[AggregatePlan.uid] = (1, 2)
        XCTAssertTrue(try c.reconcile(p))
        XCTAssertEqual(audio.stereo[AggregatePlan.uid]?.1, 10)
        XCTAssertEqual(audio.defaultUID, SampleSetup.headphones.uid)
        XCTAssertFalse(try c.reconcile(p), "No write when already correct")
    }

    func testReconcileDoesNothingWithoutOwnAggregate() {
        let audio = SampleSetup.audio()
        XCTAssertFalse(try StereoPairController(audio: audio).reconcile(prefs()))
        XCTAssertTrue(audio.log.isEmpty)
    }

    func testEnableRebuildsWhenSidesSwapped() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        _ = try c.enable(prefs())
        var swapped = prefs()
        swap(&swapped.left, &swapped.right)
        _ = try c.enable(swapped)
        XCTAssertEqual(audio.aggregates[AggregatePlan.uid], [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertTrue(audio.log.contains("destroy \(AggregatePlan.uid)"))
    }

    func testMissingSpeakers() {
        let audio = SampleSetup.audio()
        audio.devices.removeAll { $0.uid == SampleSetup.rightSpeakers.uid }
        let c = StereoPairController(audio: audio)
        XCTAssertEqual(c.state(prefs()), .speakersMissing)
        XCTAssertThrowsError(try c.enable(prefs()))
        XCTAssertTrue(audio.log.isEmpty)
        XCTAssertEqual(c.state(Preferences()), .unassigned)
    }

    // MARK: Verification and rollback

    private func assertRolledBack(_ audio: FakeAudioSystem, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(audio.aggregateExists(uid: AggregatePlan.uid), "Partly built pair is removed", file: file, line: line)
        XCTAssertEqual(audio.defaultUID, SampleSetup.rightSpeakers.uid, "Selected output is unchanged", file: file, line: line)
        XCTAssertEqual(audio.aggregates[SampleSetup.userAggregate.uid], [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid], file: file, line: line)
        XCTAssertFalse(audio.log.contains { $0.contains("AMS2") }, file: file, line: line)
    }

    func testEnableRemovesCreatedPairWhenStereoWriteFails() {
        let audio = SampleSetup.audio()
        audio.failing = ["stereo"]
        XCTAssertThrowsError(try StereoPairController(audio: audio).enable(prefs())) { e in
            XCTAssertTrue("\(e)".contains("partly built pair was removed"), "\(e)")
        }
        assertRolledBack(audio)
    }

    func testEnableRemovesCreatedPairWhenOutputSwitchFails() {
        let audio = SampleSetup.audio()
        audio.failing = ["default"]
        XCTAssertThrowsError(try StereoPairController(audio: audio).enable(prefs()))
        assertRolledBack(audio)
    }

    func testStereoReadbackMismatchIsReportedNotSilentlyAccepted() {
        let audio = SampleSetup.audio()
        audio.failing = ["stereo-ignored"]
        XCTAssertThrowsError(try StereoPairController(audio: audio).enable(prefs())) { e in
            XCTAssertTrue("\(e)".contains("read back as 1,2, expected 1,10"), "\(e)")
        }
        assertRolledBack(audio)
    }

    func testChannelCountShortOfSixteenIsRejected() {
        let audio = SampleSetup.audio()
        audio.createdChannelShortfall = 14
        XCTAssertThrowsError(try StereoPairController(audio: audio).enable(prefs())) { e in
            XCTAssertTrue("\(e)".contains("2 channels; expected 16"), "\(e)")
        }
        assertRolledBack(audio)
    }

    func testCleanupFailureIsSurfaced() {
        let audio = SampleSetup.audio()
        audio.failing = ["stereo", "destroy"]
        XCTAssertThrowsError(try StereoPairController(audio: audio).enable(prefs())) { e in
            XCTAssertTrue("\(e)".contains("couldn't be removed"), "\(e)")
        }
    }

    // MARK: Pending changes

    func testSwapIsPendingUntilAppliedAndApplyKeepsHeadphonesSelected() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        var p = try c.enable(prefs())
        audio.defaultUID = SampleSetup.headphones.uid
        swap(&p.left, &p.right)
        XCTAssertEqual(c.pendingChanges(p), ["Left and right speakers are swapped"])
        XCTAssertEqual(audio.aggregates[AggregatePlan.uid], [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid], "Live route untouched")

        p = try c.apply(p)
        XCTAssertEqual(audio.aggregates[AggregatePlan.uid], [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertEqual(audio.stereo[AggregatePlan.uid]?.0, 1)
        XCTAssertEqual(audio.stereo[AggregatePlan.uid]?.1, 10)
        XCTAssertEqual(audio.defaultUID, SampleSetup.headphones.uid, "Apply doesn't select the pair")
        XCTAssertEqual(p.appliedRoute?.subdevices, [SampleSetup.rightSpeakers.uid, SampleSetup.leftSpeakers.uid])
        XCTAssertEqual(c.pendingChanges(p), [])
    }

    func testFailedApplyOnSelectedPairSaysWhereSoundWent() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        var p = try c.enable(prefs())
        swap(&p.left, &p.right)
        audio.failing = ["stereo"]
        XCTAssertThrowsError(try c.apply(p)) { e in
            XCTAssertTrue("\(e)".contains("Sound now plays through"), "\(e)")
        }
        XCTAssertFalse(audio.aggregateExists(uid: AggregatePlan.uid))
    }

    func testReconcileRestoresAppliedMappingNotPendingEdits() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        var p = try c.enable(prefs())
        swap(&p.left, &p.right)
        audio.stereo[AggregatePlan.uid] = (1, 2)
        XCTAssertTrue(try c.reconcile(p))
        XCTAssertEqual(audio.stereo[AggregatePlan.uid]?.0, 1)
        XCTAssertEqual(audio.stereo[AggregatePlan.uid]?.1, 10)
    }

    func testReconcileFailureIsThrown() throws {
        let audio = SampleSetup.audio()
        let c = StereoPairController(audio: audio)
        let p = try c.enable(prefs())
        audio.stereo[AggregatePlan.uid] = (1, 2)
        audio.failing = ["stereo-ignored"]
        XCTAssertThrowsError(try c.reconcile(p))
        audio.failing = ["stereo"]
        XCTAssertThrowsError(try c.reconcile(p))
    }

    func testOlderSavedPreferencesStillLoad() throws {
        let old = #"{"left":{"speakerUID":"a"},"right":{},"brightnessLinked":true,"brightnessTrim":{},"driverPosition":"inner"}"#
        let p = try JSONDecoder().decode(Preferences.self, from: Data(old.utf8))
        XCTAssertEqual(p.left.speakerUID, "a")
        XCTAssertTrue(p.brightnessLinked)
        XCTAssertEqual(encodedJSON(p).contains("driverPosition"), false, "Retired setting is dropped")
        XCTAssertFalse(p.volumeKeysEnabled)
        XCTAssertNil(p.appliedRoute)
        var q = p
        q.appliedRoute = AppliedRoute(subdevices: ["a", "b"], stereo: [1, 10])
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(q)), q)
    }
}

private func encodedJSON(_ p: Preferences) -> String { String(decoding: try! JSONEncoder().encode(p), as: UTF8.self) }

final class SharedVolumeTests: XCTestCase {
    let uids = [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid]

    func testSetsBothSpeakers() throws {
        let audio = SampleSetup.audio()
        audio.volumes[uids[0]] = 0.2
        let v = SharedVolume(audio: audio)
        XCTAssertEqual(v.read(uids)?.differs, true)
        try v.set(0.7, uids: uids)
        XCTAssertEqual(audio.volumes[uids[0]], 0.7)
        XCTAssertEqual(audio.volumes[uids[1]], 0.7)
        XCTAssertEqual(v.read(uids)?.differs, false)
        try v.setMuted(true, uids: uids)
        XCTAssertEqual(v.read(uids)?.muted, true)
    }

    func testVolumeKeysPassThroughUnlessPairSelected() throws {
        let audio = SampleSetup.audio(defaultUID: SampleSetup.headphones.uid)
        let v = SharedVolume(audio: audio)
        guard case .passThrough = v.handle(.up, uids: uids) else { return XCTFail() }
        XCTAssertTrue(audio.log.isEmpty, "Must not touch speakers when headphones are selected")

        selectPair(audio)
        guard case .handled = v.handle(.up, uids: uids) else { return XCTFail() }
        XCTAssertEqual(audio.volumes[uids[0]]!, 0.5 + 1.0 / 16, accuracy: 1e-9)
        XCTAssertEqual(audio.volumes[uids[1]]!, 0.5 + 1.0 / 16, accuracy: 1e-9)
        guard case .handled = v.handle(.mute, uids: uids) else { return XCTFail() }
        XCTAssertEqual(audio.mutes[uids[1]], true)
        guard case .handled = v.handle(.down, uids: uids) else { return XCTFail() }
        XCTAssertEqual(audio.mutes[uids[1]], false, "Volume key unmutes")
        XCTAssertEqual(audio.volumes[uids[0]]!, 0.5, accuracy: 1e-9)
    }

    private func selectPair(_ audio: FakeAudioSystem) {
        audio.aggregates[AggregatePlan.uid] = uids
        audio.devices.append(AudioOutputInfo(uid: AggregatePlan.uid, name: "pair", outputChannels: 16, isAggregate: true))
        audio.defaultUID = AggregatePlan.uid
    }

    func testPartialVolumeWriteStillWritesOtherSpeakerAndNamesFailure() {
        let audio = SampleSetup.audio()
        audio.failing = ["volume:\(uids[0])"]
        XCTAssertThrowsError(try SharedVolume(audio: audio).set(0.8, uids: uids)) { e in
            let p = e as? PartialWriteError
            XCTAssertEqual(p?.failed.keys.sorted(), [uids[0]])
            XCTAssertEqual(p?.succeeded, [uids[1]])
        }
        XCTAssertEqual(audio.volumes[uids[1]], 0.8, "Second speaker still written after the first failed")
    }

    func testPartialMuteWriteIsReported() {
        let audio = SampleSetup.audio()
        audio.failing = ["mute:\(uids[1])"]
        XCTAssertThrowsError(try SharedVolume(audio: audio).setMuted(true, uids: uids)) { e in
            XCTAssertEqual((e as? PartialWriteError)?.failed.keys.sorted(), [uids[1]])
        }
        XCTAssertEqual(audio.mutes[uids[0]], true)
    }

    func testKeyFailuresAreConsumedAndReportedWhilePairSelected() {
        let audio = SampleSetup.audio()
        selectPair(audio)
        let v = SharedVolume(audio: audio)
        audio.failing = ["mute:\(uids[1])"]
        guard case .failed(let e) = v.handle(.mute, uids: uids) else { return XCTFail("Must not pass through") }
        XCTAssertTrue("\(e)".contains(uids[1]))
        XCTAssertEqual(audio.mutes[uids[0]], true)

        audio.failing = ["mute:\(uids[1])", "volume:\(uids[0])"]
        guard case .failed(let e2) = v.handle(.up, uids: uids) else { return XCTFail() }
        XCTAssertTrue("\(e2)".contains("Unmuting"), "Unmute failure kept: \(e2)")
        XCTAssertTrue("\(e2)".contains("Changing volume"), "Volume failure kept: \(e2)")

        audio.failing = []
        audio.volumes[uids[1]] = nil
        guard case .failed = v.handle(.up, uids: uids) else { return XCTFail("Missing speaker: consume, never pass on") }
        XCTAssertNil(audio.volumes[uids[1]])
    }
}

final class PairingAdvisorTests: XCTestCase {
    func testSuggestsByArrangementAndSpeakerName() {
        let s = PairingAdvisor.suggest(displays: SampleSetup.brightness().list, outputs: SampleSetup.audio().devices)
        XCTAssertEqual(s?.left.display, SampleSetup.leftDisplay.key)
        XCTAssertEqual(s?.left.speakerUID, SampleSetup.leftSpeakers.uid)
        XCTAssertEqual(s?.right.display, SampleSetup.rightDisplay.key)
        XCTAssertEqual(s?.right.speakerUID, SampleSetup.rightSpeakers.uid, "Exact name beats the 'Studio Display' prefix")
    }

    func testStoredChoiceWinsOverSuggestion() {
        var p = Preferences()
        p.left = SideAssignment(display: SampleSetup.rightDisplay.key, speakerUID: nil)
        let r = PairingAdvisor.resolve(p, displays: SampleSetup.brightness().list, outputs: SampleSetup.audio().devices)
        XCTAssertEqual(r.left.display, SampleSetup.rightDisplay.key)
        XCTAssertEqual(r.left.speakerUID, SampleSetup.rightSpeakers.uid)
    }

    func testAmbiguousSpeakerNotGuessed() {
        let d = DisplayInfo(key: DisplayKey(vendor: 1, model: 1, serial: 1), runtimeID: 9, name: "Monitor", originX: 0, isBuiltin: false, canChangeBrightness: true)
        let outs = [AudioOutputInfo(uid: "1", name: "Monitor A", outputChannels: 2), AudioOutputInfo(uid: "2", name: "Monitor B", outputChannels: 2)]
        XCTAssertNil(PairingAdvisor.speaker(for: d, in: outs))
    }
}
