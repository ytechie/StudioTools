import Foundation
import StudioToolsRT

public struct AdaptiveMatch: Codable, Equatable, Sendable {
    public let anchors: [SpeakerMatch]
    public var valid: Bool {
        guard anchors.count == 3, let first = anchors.first else { return false }
        return Self.validLevels(anchors.map(\.volume)) && anchors.allSatisfy {
            $0.valid && $0.microphone == first.microphone && $0.speakers == first.speakers &&
            $0.supportsTargets == first.supportsTargets &&
            ($0.tone?.gains.values.allSatisfy { $0.count <= 3 } ?? true) &&
            $0.cuts.map(\.frequency) == first.cuts.map(\.frequency)
        }
    }

    public static func validLevels(_ levels: [Double]) -> Bool {
        levels.count == 3 && levels.allSatisfy { (0.05...1).contains($0) } &&
        levels[1] - levels[0] >= 0.049 && levels[2] - levels[1] >= 0.049
    }

    /// Position-major: each mic position contains quiet, normal and loud sweeps.
    public static func fit(_ positions: [[FrequencyResponse.Result]], levels: [Double],
                           speakers: [String], mic: String, rate: Double) throws -> AdaptiveMatch {
        guard validLevels(levels), positions.count == 3, positions.allSatisfy({ $0.count == 3 }),
              positions.joined().allSatisfy({ $0.sampleRate == positions[0][0].sampleRate }) else {
            throw AudioSystemError.verification("Use the same three levels and mic sample rate at all three positions.")
        }
        let targets = try levels.indices.map { i in
            try SpeakerMatch.targets(positions.map { $0[i] }, rate: rate)
        }
        // Select a common set of centers, then refit each level on that grid.
        // An absent cut is a zero, so interpolation never introduces a new section.
        var weights: [Int: Double] = [:]
        for (_, stable) in targets {
            for cut in SpeakerMatch.fitCuts(stable, rate: rate) {
                weights[cut.frequency, default: 0] += cut.decibels * cut.decibels
            }
        }
        let centers = weights.keys.sorted {
            weights[$0] == weights[$1] ? $0 < $1 : weights[$0, default: 0] > weights[$1, default: 0]
        }.prefix(Int(STMaxSections)).sorted()
        var anchors = levels.indices.map { i in
            let (center, stable) = targets[i]
            let fit = SpeakerMatch.fitCuts(stable, rate: rate, allowed: Set(centers))
            let cuts = centers.map { hz in
                fit.first { $0.frequency == hz } ?? SpeakerMatch.Cut(right: false, frequency: hz, decibels: 0)
            }
            let tone = ToneProfiles.fit(positions.map { $0[i] }, cuts: cuts, rate: rate)
            return SpeakerMatch(speakers: speakers, microphone: mic, volume: levels[i], cuts: cuts,
                                center: center, stableBands: stable.count, tone: tone)
        }
        if anchors.contains(where: { !$0.supportsTargets }) {
            for i in anchors.indices { anchors[i].tone = nil }
        }
        guard !centers.isEmpty || anchors.contains(where: { $0.tone?.hasCuts == true }) else {
            throw AudioSystemError.verification("No repeatable imbalance to correct. Keep Original.")
        }
        let result = AdaptiveMatch(anchors: anchors)
        guard result.valid else { throw AudioSystemError.verification("Invalid volume profile.") }
        return result
    }

    public func profile(at level: Double) -> SpeakerMatch? {
        guard valid, level.isFinite else { return nil }
        if level <= anchors[0].volume { return anchors[0] }
        if level >= anchors[2].volume { return anchors[2] }
        let index = level <= anchors[1].volume ? 0 : 1
        let a = anchors[index], b = anchors[index + 1]
        let t = (level - a.volume) / (b.volume - a.volume)
        let cuts = zip(a.cuts, b.cuts).map { x, y in
            let from = x.right ? x.decibels : -x.decibels
            let to = y.right ? y.decibels : -y.decibels
            let amount = from * (1 - t) + to * t
            return SpeakerMatch.Cut(right: amount > 0, frequency: x.frequency, decibels: abs(amount))
        }
        let tone = a.tone.flatMap { low in b.tone.map { low.interpolated(to: $0, fraction: t) } }
        return SpeakerMatch(speakers: a.speakers, microphone: a.microphone, volume: level, cuts: cuts,
                            center: a.center, stableBands: min(a.stableBands, b.stableBands), tone: tone)
    }
}

/// Own only the level changes we made. Never unmute, switch devices or exceed
/// the volume the user set before calibration.
public final class SweepVolume {
    private let audio: AudioSystem
    private let speakers: [String]
    private let original: [Double]
    private var expected: [Double]
    public let levels: [Double]

    public init(audio: AudioSystem, speakers: [String], levels: [Double]) throws {
        let values = speakers.compactMap { audio.volume(uid: $0) }
        let verifying = levels.count == 1 && (0.05...1).contains(levels[0])
        guard verifying || AdaptiveMatch.validLevels(levels), let high = levels.last,
              speakers.count == 2, speakers[0] != speakers[1],
              audio.defaultOutputUID() == speakers[1], values.count == 2,
              values[1] >= high - 0.00001, values[0] > high - 0.005,
              values.allSatisfy({ $0 <= 1 }),
              speakers.allSatisfy({ audio.isMuted(uid: $0) == false }) else {
            throw AudioSystemError.verification("Choose levels at or below both displays’ current unmuted volume.")
        }
        self.audio = audio
        self.speakers = speakers
        self.levels = levels
        original = values
        expected = values
    }

    public func select(_ index: Int) throws {
        guard levels.indices.contains(index), audio.defaultOutputUID() == speakers[1],
              speakers.indices.allSatisfy({ owns($0) && audio.isMuted(uid: speakers[$0]) == false }) else {
            throw AudioSystemError.verification("Volume or output changed. Measurement stopped.")
        }
        for i in [1, 0] {
            let requested = min(original[i], levels[index])
            try audio.setVolume(requested, uid: speakers[i])
            expected[i] = requested
            if let actual = audio.volume(uid: speakers[i]), abs(actual - requested) < 0.005 {
                expected[i] = actual
            }
        }
    }

    private func owns(_ i: Int) -> Bool {
        guard let current = audio.volume(uid: speakers[i]) else { return false }
        return abs(current - expected[i]) < 0.005
    }

    public func restore() throws {
        guard expected != original else { return }
        guard audio.defaultOutputUID() == speakers[1], owns(1) else {
            throw AudioSystemError.verification("Output or volume changed. Check the current level before resuming audio.")
        }
        for i in [1, 0] where expected[i] != original[i] {
            guard owns(i) else {
                throw AudioSystemError.verification("A display level changed. Check the current volume before resuming audio.")
            }
            try audio.setVolume(original[i], uid: speakers[i])
            expected[i] = original[i]
            guard owns(i) else { throw AudioSystemError.verification("Couldn’t confirm restored volume. Check Sound settings.") }
        }
    }
}
