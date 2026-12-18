import XCTest
@testable import StudioToolsCore

final class SpeakerMatchTests: XCTestCase {
    private func position(_ difference: (Int) -> Double) -> FrequencyResponse.Result {
        FrequencyResponse.Result(bands: FrequencyResponse.frequencies.map {
            .init(id: $0, left: 0, right: difference($0))
        }, sampleRate: 48_000)
    }

    private func fit(_ positions: [FrequencyResponse.Result]) throws -> SpeakerMatch {
        try SpeakerMatch.fit(positions, speakers: ["left", "right"], microphone: "mic", volume: 0.2, rate: 48_000)
    }

    private func sharedPeak(_ amount: Double, at frequency: Int = 125) -> FrequencyResponse.Result {
        FrequencyResponse.Result(bands: FrequencyResponse.frequencies.map { hz in
            let level = hz == frequency ? amount : (hz == 400 ? -8.0 : 0)
            return .init(id: hz, left: level, right: level)
        }, sampleRate: 48_000)
    }

    func testTargetCurvesTrimCommonPeaksWithoutBoostingDips() throws {
        let profile = try fit([sharedPeak(6), sharedPeak(6.1), sharedPeak(6.2)])
        XCTAssertTrue(profile.filters(for: .original).isEmpty)
        XCTAssertTrue(profile.filters(for: .matched).isEmpty)
        func bass(_ curve: TargetCurve) -> Double {
            profile.filters(for: curve).first { $0.frequency == 125 }?.decibels ?? 0
        }
        XCTAssertTrue(bass(.reference) > bass(.balanced))
        XCTAssertTrue(bass(.balanced) > bass(.warm))
        for curve in TargetCurve.allCases where curve.shapesTone {
            let cuts = profile.filters(for: curve)
            XCTAssertTrue(cuts.allSatisfy { $0.frequency != 400 && (0...4).contains($0.decibels) })
            XCTAssertEqual(cuts.filter(\.right).map(\.decibels), cuts.filter { !$0.right }.map(\.decibels))
        }
        let transient = try fit([sharedPeak(8), sharedPeak(0), sharedPeak(0)])
        for curve in TargetCurve.allCases {
            XCTAssertFalse(transient.filters(for: curve).contains { $0.frequency == 125 })
        }
    }

    func testTargetGainsFollowVolumeAndOldProfilesRemainUsable() throws {
        let row = [sharedPeak(7), sharedPeak(2), sharedPeak(7, at: 200)]
        let fit = try AdaptiveMatch.fit([row, row, row], levels: [0.1, 0.3, 0.5],
                                        speakers: ["L", "R"], mic: "mic", rate: 48_000)
        let restored = try JSONDecoder().decode(AdaptiveMatch.self, from: JSONEncoder().encode(fit))
        let middle = try XCTUnwrap(restored.profile(at: 0.2))
        let first = try XCTUnwrap(fit.anchors[0].filters(for: .balanced).first { $0.frequency == 125 })
        let interpolated = try XCTUnwrap(middle.filters(for: .balanced).first { $0.frequency == 125 })
        XCTAssertEqual(interpolated.decibels, first.decibels / 2, accuracy: 0.001)
        let old = try SpeakerMatch.fit(Array(repeating: position { _ in 3 }, count: 3),
                                       speakers: ["L", "R"], microphone: "mic", volume: 0.2, rate: 48_000)
        var legacy = old
        legacy.tone = nil
        let decoded = try JSONDecoder().decode(SpeakerMatch.self, from: JSONEncoder().encode(legacy))
        XCTAssertFalse(decoded.supportsTargets)
        XCTAssertTrue(decoded.valid)
        XCTAssertEqual(decoded.filters(for: .matched), old.cuts)
    }

    func testFlatEqualSpeakersCanStillUseWarm() throws {
        let flat = position { _ in 0 }
        let profile = try fit([flat, flat, flat])
        XCTAssertTrue(profile.filters(for: .reference).isEmpty)
        XCTAssertFalse(profile.filters(for: .warm).isEmpty)
    }

    func testOppositeBroadImbalancesAndPositionSpecificNotch() throws {
        let positions = [-0.3, 0, 0.3].map { shift in
            position { hz in
                switch hz {
                case 100...800: return -4 + shift
                case 1000...1600: return 4 + shift
                case 4000: return shift * 25
                case 12500: return -10
                default: return 0
                }
            }
        }
        let profile = try fit(positions)
        XCTAssertTrue(profile.cuts.contains { $0.right })
        XCTAssertTrue(profile.cuts.contains { !$0.right })
        XCTAssertFalse(profile.cuts.contains { $0.frequency == 4000 || $0.frequency == 12500 })
        let restored = try JSONDecoder().decode(SpeakerMatch.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(restored, profile)
        let adjusted = position { hz in
            profile.cuts.reduce(profile.center[hz] ?? 0) { delta, cut in
                delta + (cut.right ? -1 : 1) * cut.attenuation(at: hz, rate: 48_000)
            }
        }
        let check = try restored.verify(adjusted)
        XCTAssertLessThan(check.after, check.before / 2)
        XCTAssertEqual(check.total, 20)
    }

    func testRejectsInsufficientOrConflictingMeasurements() {
        let a = position { _ in 4 }
        let b = position { _ in -4 }
        XCTAssertThrowsError(try fit([a, b]))
        XCTAssertThrowsError(try fit([a, a, b]))
        XCTAssertThrowsError(try fit([a, a, position { _ in 0 }]))
    }

    func testAdaptiveCurveClampsAndChangesSidesThroughZero() throws {
        let row = [position { _ in -3 }, position { _ in 0 }, position { _ in 2 }]
        let fit = try AdaptiveMatch.fit([row, row, row], levels: [0.1, 0.3, 0.6],
                                        speakers: ["L","R"], mic: "mic", rate: 48_000)
        let saved = try JSONDecoder().decode(AdaptiveMatch.self, from: JSONEncoder().encode(fit))
        XCTAssertEqual(saved.profile(at: 0), fit.anchors[0])
        XCTAssertEqual(saved.profile(at: 1), fit.anchors[2])
        let low = try XCTUnwrap(saved.profile(at: 0.2)?.cuts.first)
        let high = try XCTUnwrap(saved.profile(at: 0.45)?.cuts.first)
        XCTAssertFalse(low.right)
        XCTAssertTrue(high.right)
        XCTAssertEqual(low.decibels, 1.5, accuracy: 0.001)
        XCTAssertEqual(high.decibels, 1, accuracy: 0.001)
        XCTAssertEqual(saved.profile(at: 0.3)?.cuts.first?.decibels, 0)
        XCTAssertThrowsError(try AdaptiveMatch.fit([row, row, row], levels: [0.1, 0.1, 0.6],
                                                   speakers: ["L","R"], mic: "mic", rate: 48_000))
    }

    func testSweepRestorationAndManualOverride() throws {
        let audio = SampleSetup.audio()
        let pair = [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid]
        let original = audio.volumes
        let verify = try SweepVolume(audio: audio, speakers: pair, levels: [0.43])
        try verify.select(0)
        XCTAssertEqual(audio.volumes[pair[1]], 0.43)
        try verify.restore()
        XCTAssertEqual(audio.volumes, original)
        XCTAssertThrowsError(try SweepVolume(audio: audio, speakers: pair, levels: [0.1, 0.3, 0.8]))
        let session = try SweepVolume(audio: audio, speakers: pair, levels: [0.1, 0.2, 0.3])
        try session.select(0)
        try session.select(1)
        try session.restore()
        XCTAssertEqual(audio.volumes, original)
        try session.select(0)
        audio.volumes[pair[1]] = 0.06
        XCTAssertThrowsError(try session.select(1))
        XCTAssertThrowsError(try session.restore())
        XCTAssertEqual(audio.volumes[pair[1]], 0.06)
    }

    func testSweepRestoresAfterPartialWriteAndRespectsRouteSwitch() throws {
        let audio = SampleSetup.audio()
        let pair = [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid]
        let session = try SweepVolume(audio: audio, speakers: pair, levels: [0.1, 0.2, 0.3])
        audio.failing.insert("volume:\(pair[0])")
        XCTAssertThrowsError(try session.select(0))
        try session.restore()
        XCTAssertEqual(audio.volumes[pair[1]], 0.5)
        audio.failing.removeAll()
        try session.select(0)
        audio.defaultUID = SampleSetup.headphones.uid
        XCTAssertThrowsError(try session.restore())
        XCTAssertEqual(audio.volumes[SampleSetup.headphones.uid], 0.5)
        XCTAssertEqual(audio.defaultUID, SampleSetup.headphones.uid)
    }

    func testRoundedFollowerDoesNotExceedItsStartingLevel() throws {
        let audio = SampleSetup.audio()
        let pair = [SampleSetup.leftSpeakers.uid, SampleSetup.rightSpeakers.uid]
        audio.volumes[pair[0]] = 0.498
        let session = try SweepVolume(audio: audio, speakers: pair, levels: [0.1, 0.3, 0.5])
        try session.select(0)
        try session.select(2)
        XCTAssertEqual(audio.volumes[pair[0]], 0.498)
        XCTAssertEqual(audio.volumes[pair[1]], 0.5)
    }
}
