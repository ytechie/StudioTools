import Accelerate
import Foundation

/// Both outputs use the same clock. Bracket each right sweep with two left
/// sweeps so capture start time and linear microphone clock drift cancel.
public enum TimingMeasurement {
    public static let interval = 0.4
    public static let count = 11
    public static let duration = 4.8
    static let lead = 0.3
    static let length = 0.05

    public struct Result: Sendable {
        /// Positive means the right speaker arrived later at the microphone.
        public let rightMinusLeftMS: Double
        public let spreadMS: Double
        public let pairs: Int

        /// Signed total setting: positive delays the left display.
        public func suggestedDelay(currentLeft: Double, currentRight: Double) -> Double {
            currentLeft - currentRight + rightMinusLeftMS
        }
    }

    static func chirp(_ frame: Int, rate: Double, descending: Bool) -> Float {
        let t = Double(frame) / rate
        guard t >= 0, t < length else { return 0 }
        let edge = min(1, min(t, length - t) / 0.004)
        let start = descending ? 6200.0 : 650.0
        let end = descending ? 650.0 : 6200.0
        let phase = 2 * Double.pi * (start * t + (end - start) * t * t / (2 * length))
        return Float(0.15 * (0.5 - 0.5 * cos(.pi * edge)) * sin(phase))
    }

    static func sample(_ index: Int, rate: Double) -> (Float, Float) {
        let frame = index - Int(lead * rate)
        let period = max(1, Int(interval * rate))
        guard frame >= 0, frame < count * period else { return (0, 0) }
        let left = (frame / period).isMultiple(of: 2)
        let value = chirp(frame % period, rate: rate, descending: !left)
        return left ? (value, 0) : (0, value)
    }

    public static func analyze(_ samples: [Float], rate: Double) throws -> Result {
        guard (16_000...192_000).contains(rate), samples.count >= Int(rate * duration),
              samples.allSatisfy(\.isFinite) else {
            throw AudioSystemError.verification("Incomplete microphone audio. Check the input and try again.")
        }
        let references = [false, true].map { descending in
            (0..<Int(rate * length)).map { chirp($0, rate: rate, descending: descending) }
        }
        let radius = Int(0.17 * rate)
        var arrivals: [Double?] = []
        for slot in 0..<count {
            try Task.checkCancellation()
            let reference = references[slot % 2]
            let energy = reference.reduce(Float(0)) { $0 + $1 * $1 }
            let base = Int(lead * rate) + slot * Int(interval * rate) - radius
            let n = 2 * radius + 1
            var correlation = [Float](repeating: 0, count: n)
            samples.withUnsafeBufferPointer { input in
                vDSP_conv(input.baseAddress! + base, 1, reference, 1, &correlation, 1,
                          vDSP_Length(n), vDSP_Length(reference.count))
            }
            let peak = correlation.reduce(Float(0)) { max($0, abs($1)) }
            // Prefer the first strong arrival over a louder reflection.
            guard peak > 0.00001,
                  let first = correlation.firstIndex(where: { abs($0) >= 0.55 * peak }) else {
                arrivals.append(nil)
                continue
            }
            let end = min(n, first + Int(rate * 0.0006))
            let index = (first..<end).max { abs(correlation[$0]) < abs(correlation[$1]) }!
            let start = base + index
            let window = samples[start..<(start + reference.count)]
            let power = window.reduce(Float(0)) { $0 + $1 * $1 }
            guard power > 0, abs(correlation[index]) / sqrt(energy * power) > 0.18,
                  !window.contains(where: { abs($0) >= 0.999 }) else {
                arrivals.append(nil)
                continue
            }
            arrivals.append(Double(start))
        }
        var differences: [Double] = []
        for i in stride(from: 1, to: count - 1, by: 2) {
            guard let before = arrivals[i - 1], let right = arrivals[i], let after = arrivals[i + 1],
                  abs(after - before - 2 * interval * rate) < rate * 0.002 else { continue }
            differences.append((right - (before + after) / 2) * 1000 / rate)
        }
        guard differences.count >= 4 else {
            throw AudioSystemError.verification("Too few clear sweeps. Check the microphone, volume and room noise.")
        }
        differences.sort()
        let median = differences[differences.count / 2]
        let consistent = differences.filter { abs($0 - median) <= 0.2 }
        guard consistent.count >= 4, let low = consistent.first, let high = consistent.last else {
            throw AudioSystemError.verification("Timing varied between sweeps. Keep the mic still and try again.")
        }
        return Result(rightMinusLeftMS: median, spreadMS: high - low, pairs: consistent.count)
    }
}
