import Foundation

public enum TargetCurve: String, Codable, CaseIterable, Sendable {
    case original = "Original"
    case matched = "Matched"
    case balanced = "Balanced"
    case reference = "Reference"
    case warm = "Warm"

    public var shapesTone: Bool { self != .original && self != .matched }

    // Relative to 1 kHz. These targets are ceilings: never boost a measured dip.
    func ceiling(at hz: Int) -> Double {
        let octaves = log2(Double(hz) / 1000)
        switch self {
        case .balanced: return -0.8 * octaves
        case .warm: return -1.5 * octaves
        default: return 0
        }
    }
}

/// Identical cuts on both displays preserve the measured left/right match.
/// Save only fitted gains, never the microphone recording.
struct ToneProfiles: Codable, Equatable, Sendable {
    let gains: [String: [Int: Double]]

    var valid: Bool {
        let keys = TargetCurve.allCases.filter(\.shapesTone).map(\.rawValue)
        return Set(gains.keys) == Set(keys) && gains.values.allSatisfy { filters in
            filters.count <= 6 && filters.allSatisfy {
                SpeakerMatch.bands.contains($0.key) && (0...4).contains($0.value)
            }
        }
    }

    var hasCuts: Bool { gains.values.contains { !$0.isEmpty } }

    static func fit(_ positions: [FrequencyResponse.Result], cuts: [SpeakerMatch.Cut], rate: Double) -> Self? {
        let frequencies = SpeakerMatch.bands
        // Recenter after accounting for the cuts already applied by Matched.
        let levels = positions.map { result -> [Int: Double] in
            var pairs: [Int: (Double, Double)] = [:]
            for band in result.bands where SpeakerMatch.range.contains(band.id) {
                var left = band.left, right = band.right
                for cut in cuts {
                    let amount = cut.attenuation(at: band.id, rate: rate)
                    if cut.right { right -= amount } else { left -= amount }
                }
                pairs[band.id] = (left, right)
            }
            let mid = pairs.filter { (500...2000).contains($0.key) }
            guard mid.count >= 3 else { return [:] }
            let zero = mid.values.reduce(0) { $0 + $1.0 + $1.1 } / Double(2 * mid.count)
            // A large residual mismatch is poor evidence for a shared peak.
            // Leave it to the independent matching filters.
            return pairs.compactMapValues {
                abs($0.0 - $0.1) <= 3 ? min($0.0, $0.1) - zero : nil
            }
        }
        var shared: [Int: Double] = [:]
        for hz in frequencies {
            let samples = levels.compactMap { $0[hz] }.sorted()
            guard samples.count == 3, samples[2] - samples[0] <= 4 else { continue }
            shared[hz] = samples[0]
        }
        guard shared.count >= 10 else { return nil }
        var gains: [String: [Int: Double]] = [:]
        for curve in TargetCurve.allCases where curve.shapesTone {
            let desired = frequencies.map { hz -> Double in
                guard let level = shared[hz] else { return 0 }
                let excess = level - curve.ceiling(at: hz)
                return excess >= 1 ? min(6, excess) : 0
            }
            var applied = Array(repeating: 0.0, count: frequencies.count)
            var filters: [Int: Double] = [:]
            for _ in 0..<3 {
                var best: (hz: Int, gain: Double, response: [Double], score: Double)?
                for (i, hz) in frequencies.enumerated() where desired[i] > applied[i] && filters[hz] == nil {
                    for step in 1...8 {
                        let gain = Double(step) / 2
                        let cut = SpeakerMatch.Cut(right: false, frequency: hz, decibels: gain)
                        let response = frequencies.map { cut.attenuation(at: $0, rate: rate) }
                        var score = 0.0
                        for j in frequencies.indices {
                            if applied[j] + response[j] > 4.01 { score = -.infinity; break }
                            let remaining = desired[j] - applied[j]
                            score += response[j] * (2 * remaining - response[j])
                        }
                        if score > (best?.score ?? 0.5) { best = (hz, gain, response, score) }
                    }
                }
                guard let best else { break }
                filters[best.hz] = best.gain
                for i in applied.indices { applied[i] += best.response[i] }
            }
            gains[curve.rawValue] = filters
        }
        return Self(gains: gains)
    }

    func interpolated(to other: Self, fraction: Double) -> Self {
        var result: [String: [Int: Double]] = [:]
        for (name, low) in gains {
            let high = other.gains[name] ?? [:]
            for hz in Set(low.keys).union(high.keys) {
                let amount = (low[hz] ?? 0) * (1 - fraction) + (high[hz] ?? 0) * fraction
                if amount > 0 { result[name, default: [:]][hz] = amount }
            }
            if result[name] == nil { result[name] = [:] }
        }
        return Self(gains: result)
    }
}
