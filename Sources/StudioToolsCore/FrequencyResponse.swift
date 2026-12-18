import Accelerate
import Foundation

public enum FrequencyResponse {
    public static let duration = 10.6
    public static let frequencies = [40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500,
                                     630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000,
                                     6300, 8000, 10000, 12500, 16000]
    private static let sweepLength = 2.0
    private static let interval = 2.5
    private static let lead = 0.6
    private static let slope = log(18_000.0 / 40) / sweepLength

    public struct Band: Sendable, Identifiable {
        public let id: Int
        public let left: Double
        public let right: Double
        public var difference: Double { right - left }
    }

    public struct Result: Sendable {
        public let bands: [Band]
        public let sampleRate: Double
        public var largest: Band? { bands.max { abs($0.difference) < abs($1.difference) } }
        public var meanDifference: Double {
            bands.reduce(0) { $0 + $1.difference } / Double(bands.count)
        }
    }

    // Identical log sweeps alternate L/R twice. The quiet gaps allow for the
    // configured speaker delay, input latency and room decay.
    public static func sample(_ index: Int, rate: Double) -> (Float, Float) {
        let frame = index - Int(lead * rate)
        let period = Int(interval * rate)
        guard frame >= 0, frame < 4 * period else { return (0, 0) }
        let t = Double(frame % period) / rate
        guard t < sweepLength else { return (0, 0) }
        let edge = min(1, min(t, sweepLength - t) / 0.025)
        let phase = (2 * Double.pi * 40 / slope) * expm1(slope * t)
        let value = Float(0.1 * (0.5 - 0.5 * cos(.pi * edge)) * sin(phase))
        return (frame / period).isMultiple(of: 2) ? (value, 0) : (0, value)
    }

    public static func analyze(_ samples: [Float], rate: Double) throws -> Result {
        guard (44_100...192_000).contains(rate), samples.count >= Int(duration * rate),
              samples.allSatisfy(\.isFinite) else {
            throw AudioSystemError.verification("Incomplete sweep. Choose a mic running at 44.1–192 kHz and try again.")
        }
        let length = Int(interval * rate)
        let start = Int(0.5 * rate)
        guard !samples.prefix(start + 4 * length).contains(where: { abs($0) >= 0.999 }) else {
            throw AudioSystemError.verification("The microphone clipped. Lower the volume or mic gain and retry.")
        }
        let logSize = vDSP_Length(ceil(log2(Double(length))))
        let size = 1 << Int(logSize)
        guard let setup = vDSP_create_fftsetup(logSize, FFTRadix(kFFTRadix2)) else {
            throw AudioSystemError.verification("Couldn’t prepare the frequency analysis.")
        }
        defer { vDSP_destroy_fftsetup(setup) }
        let ratio = pow(2.0, 1.0 / 6)
        let ranges = frequencies.map { frequency in
            let center = Double(frequency * size) / rate
            return Int(ceil(center / ratio))..<Int(ceil(center * ratio))
        }
        func powers(_ slice: ArraySlice<Float>) -> [Double] {
            var real = [Float](repeating: 0, count: size)
            var imaginary = [Float](repeating: 0, count: size)
            real.replaceSubrange(0..<slice.count, with: slice)
            return real.withUnsafeMutableBufferPointer { r in
                imaginary.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    vDSP_fft_zip(setup, &split, 1, logSize, FFTDirection(FFT_FORWARD))
                    return ranges.map { range in
                        var sum = 0.0
                        for bin in range { sum += Double(r[bin] * r[bin] + i[bin] * i[bin]) }
                        return sum
                    }
                }
            }
        }

        let noise = powers(samples[0..<start]).map { $0 * Double(length) / Double(start) }
        let reference = powers((0..<length).map { sample($0 + Int(lead * rate), rate: rate).0 }[...])
        var runs: [[Double]] = []
        for slot in 0..<4 {
            try Task.checkCancellation()
            let base = start + slot * length
            // Repeated background music or an open noise gate can have stable
            // band power too. Require the low-to-high progression of the sweep.
            let split = base + length / 2
            let early = powers(samples[base..<split])
            let late = powers(samples[split..<(base + length)])
            func sum(_ values: [Double], in range: ClosedRange<Int>) -> Double {
                frequencies.indices.filter { range.contains(frequencies[$0]) }.reduce(0) { $0 + values[$1] }
            }
            guard sum(early, in: 160...315) > 4 * sum(late, in: 160...315),
                  sum(late, in: 3150...6300) > 4 * sum(early, in: 3150...6300) else {
                throw AudioSystemError.verification("Couldn’t isolate all four sweeps. Check the selected mic, pause other audio and retry.")
            }
            runs.append(powers(samples[base..<(base + length)]))
        }
        var valid: [Band] = []
        for (i, hz) in frequencies.enumerated() {
            let floor = max(10 * noise[i], reference[i] * 1e-9)
            guard runs.allSatisfy({ $0[i] > floor }) else { continue }
            let levels = runs.map { 10 * log10(($0[i] - noise[i]) / reference[i]) }
            guard abs(levels[0] - levels[2]) <= 3, abs(levels[1] - levels[3]) <= 3 else { continue }
            valid.append(Band(id: hz, left: (levels[0] + levels[2]) / 2, right: (levels[1] + levels[3]) / 2))
        }
        let middle = valid.filter { (500...2000).contains($0.id) }
        guard valid.count >= 10, middle.count >= 3 else {
            throw AudioSystemError.verification("Too few repeatable bands. Pause other audio, disable mic processing and check the input level.")
        }
        // One shared reference preserves the level difference between displays.
        let zero = middle.reduce(0) { $0 + $1.left + $1.right } / Double(2 * middle.count)
        return Result(bands: valid.map { Band(id: $0.id, left: $0.left - zero, right: $0.right - zero) },
                      sampleRate: rate)
    }
}
