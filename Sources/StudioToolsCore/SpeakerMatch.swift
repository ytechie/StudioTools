import Foundation
import StudioToolsRT

public struct SpeakerMatch: Codable, Equatable, Sendable {
    public struct Cut: Codable, Equatable, Sendable {
        public let right: Bool
        public let frequency: Int // zero is a broadband balance adjustment
        public let decibels: Double

        // Constant-Q peaking biquad, with the same coefficients for fitting and playback.
        func section(rate: Double) -> STSection {
            let a = pow(10, -decibels / 40)
            let side: Int32 = right ? 1 : 0
            if frequency == 0 { return STSection(b0: a * a, b1: 0, b2: 0, a1: 0, a2: 0, side: side) }
            let w = 2 * Double.pi * Double(frequency) / rate
            let alpha = sin(w) / (2 * 1.5)
            let scale = 1 + alpha / a
            let middle = -2 * cos(w) / scale
            return STSection(b0: (1 + alpha * a) / scale, b1: middle, b2: (1 - alpha * a) / scale,
                             a1: middle, a2: (1 - alpha / a) / scale, side: side)
        }

        func attenuation(at hz: Int, rate: Double) -> Double {
            if frequency == 0 { return decibels }
            let s = section(rate: rate)
            let w = 2 * Double.pi * Double(hz) / rate
            func power(_ a: Double, _ b: Double, _ c: Double) -> Double {
                let real = a + b * cos(w) + c * cos(2 * w)
                let imaginary = b * sin(w) + c * sin(2 * w)
                return real * real + imaginary * imaginary
            }
            return 10 * log10(power(1, s.a1, s.a2) / power(s.b0, s.b1, s.b2))
        }
    }

    public let speakers: [String]
    public let microphone: String
    public let volume: Double
    public let cuts: [Cut]
    public let center: [Int: Double]
    public let stableBands: Int
    var tone: ToneProfiles?
    public var supportsTargets: Bool { tone != nil }

    public func filters(for curve: TargetCurve) -> [Cut] {
        guard curve != .original else { return [] }
        guard let gains = tone?.gains[curve.rawValue] else { return cuts }
        return cuts + gains.keys.sorted().flatMap { hz in
            [false, true].map { Cut(right: $0, frequency: hz, decibels: gains[hz, default: 0]) }
        }
    }
    static let range = 100...8000
    static let bands = FrequencyResponse.frequencies.filter { range.contains($0) }

    public var valid: Bool {
        speakers.count == 2 && speakers[0] != speakers[1] && !microphone.isEmpty &&
        (0...1).contains(volume) && volume > 0 && cuts.count <= Int(STMaxSections) &&
        (!cuts.isEmpty || tone != nil) && (tone?.valid ?? true) &&
        cuts.allSatisfy { ($0.frequency == 0 || Self.bands.contains($0.frequency)) && (0...5).contains($0.decibels) } &&
        center.count >= 10 && center.allSatisfy { Self.bands.contains($0.key) && $0.value.isFinite }
    }

    public static func fit(_ positions: [FrequencyResponse.Result], speakers: [String], microphone: String,
                           volume: Double, rate: Double) throws -> SpeakerMatch {
        let (center, stable) = try targets(positions, rate: rate)
        let cuts = fitCuts(stable, rate: rate)
        let tone = ToneProfiles.fit(positions, cuts: cuts, rate: rate)
        guard !cuts.isEmpty || tone?.hasCuts == true else {
            throw AudioSystemError.verification("No consistent imbalance worth correcting. Keep Original or retry the measurements.")
        }
        let match = SpeakerMatch(speakers: speakers, microphone: microphone, volume: volume,
                                 cuts: cuts, center: center, stableBands: stable.count, tone: tone)
        guard match.valid else { throw AudioSystemError.verification("Couldn’t validate this speaker profile.") }
        return match
    }

    static func targets(_ positions: [FrequencyResponse.Result], rate: Double) throws -> ([Int: Double], [Int: Double]) {
        guard positions.count == 3, (44_100...192_000).contains(rate),
              positions.allSatisfy({ $0.sampleRate == positions[0].sampleRate }) else {
            throw AudioSystemError.verification("Use the same input and sample rate for all three positions.")
        }
        let readings = positions.map { result in
            Dictionary(uniqueKeysWithValues: result.bands.filter { range.contains($0.id) }.map { ($0.id, $0.difference) })
        }
        var stable: [Int: Double] = [:]
        for hz in bands {
            let values = readings.compactMap { $0[hz] }.sorted()
            guard values.count == 3, values[2] - values[0] <= 4 else { continue }
            let sameSign = values[0] > 0 || values[2] < 0
            stable[hz] = sameSign && abs(values[1]) >= 1 ? max(-6, min(6, values[1])) : 0
        }
        guard stable.count >= 10 else {
            throw AudioSystemError.verification("Fewer than 10 bands repeated across positions. Check mic placement and try again.")
        }
        return (readings[0], stable)
    }

    static func fitCuts(_ stable: [Int: Double], rate: Double, allowed: Set<Int>? = nil) -> [Cut] {
        // Fit the signed XDR − Studio difference. Give unsupported regions a
        // zero target so a nearby filter is penalized for spilling into them.
        var residual = bands.map { stable[$0] ?? 0 }
        var cuts: [Cut] = []
        var applied = [Array(repeating: 0.0, count: bands.count), Array(repeating: 0.0, count: bands.count)]
        for _ in 0..<Int(STMaxSections) {
            var best: (cut: Cut, response: [Double], improvement: Double)?
            for hz in [0] + bands {
                if let allowed, !allowed.contains(hz) { continue }
                let target = hz == 0 ? residual.reduce(0, +) : stable[hz] ?? 0
                guard target != 0, !cuts.contains(where: { $0.frequency == hz }) else { continue }
                let side = target > 0 ? 1 : 0
                for step in 1...(hz == 0 ? 6 : 10) {
                    let cut = Cut(right: side == 1, frequency: hz, decibels: Double(step) / 2)
                    let response = bands.map { cut.attenuation(at: $0, rate: rate) }
                    var improvement = 0.0
                    for i in bands.indices {
                        if applied[side][i] + response[i] > 6.01 { improvement = -.infinity; break }
                        let value = residual[i] - (cut.right ? response[i] : -response[i])
                        improvement += residual[i] * residual[i] - value * value
                    }
                    if improvement > (best?.improvement ?? 0.8) { best = (cut, response, improvement) }
                }
            }
            guard let best else { break }
            cuts.append(best.cut)
            for i in bands.indices {
                applied[best.cut.right ? 1 : 0][i] += best.response[i]
                residual[i] -= best.cut.right ? best.response[i] : -best.response[i]
            }
        }
        return cuts
    }

    public struct Verification: Sendable {
        public let before: Double
        public let after: Double
        public let withinTarget: Int
        public let total: Int
    }

    public func verify(_ result: FrequencyResponse.Result) throws -> Verification {
        let shared = result.bands.compactMap { band in center[band.id].map { (abs($0), abs(band.difference)) } }
        guard shared.count >= 10 else {
            throw AudioSystemError.verification("Too few common bands to compare. Check the mic and repeat verification.")
        }
        return Verification(before: shared.reduce(0) { $0 + $1.0 } / Double(shared.count),
                            after: shared.reduce(0) { $0 + $1.1 } / Double(shared.count),
                            withinTarget: shared.filter { $0.1 <= 1.5 }.count, total: shared.count)
    }
}
