import XCTest
@testable import StudioToolsCore

final class TimingMeasurementTests: XCTestCase {
    private func recording(rate: Double, offsets: [Double], missing: Set<Int> = []) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(rate * 5))
        var seed: UInt32 = 7
        for i in samples.indices {
            seed = 1664525 &* seed &+ 1013904223
            samples[i] = 0.002 * (Float(seed) / Float(UInt32.max) - 0.5)
        }
        for slot in 0..<11 where !missing.contains(slot) {
            let right = slot % 2 == 1
            let delay = right ? offsets[slot / 2] / 1000 : 0
            let start = Int(((0.34 + 0.40004 * Double(slot) + delay) * rate).rounded())
            for i in 0..<Int(rate * 0.05) {
                let v = TimingMeasurement.chirp(i, rate: rate, descending: right) * (right ? -0.25 : 0.5)
                samples[start + i] += v
                samples[start + i + Int(rate * 0.007)] += v * 0.65
            }
        }
        return samples
    }

    func testMeasuresBothDirectionsWithNoiseEchoAndClockDrift() throws {
        for (rate, offset) in [(44_100.0, -3.7), (48_000.0, 5.2), (96_000.0, 0.0)] {
            let signal = recording(rate: rate, offsets: Array(repeating: offset, count: 5))
            let result = try TimingMeasurement.analyze(signal, rate: rate)
            XCTAssertEqual(result.rightMinusLeftMS, offset, accuracy: 0.05)
            XCTAssertEqual(result.suggestedDelay(currentLeft: 0, currentRight: 2), offset - 2, accuracy: 0.05)
            XCTAssertEqual(result.pairs, 5)
        }
    }

    func testOneBadReadingDoesNotDriveCorrection() throws {
        let samples = recording(rate: 48_000, offsets: [2, 2, -12, 2, 2])
        let result = try TimingMeasurement.analyze(samples, rate: 48_000)
        XCTAssertEqual(result.rightMinusLeftMS, 2, accuracy: 0.05)
        XCTAssertEqual(result.pairs, 4)
    }

    func testRejectsMissingSpeakerNoiseAndUnstableTiming() {
        let offsets = [1.0, 2, 3, 4, 5]
        for samples in [recording(rate: 48_000, offsets: offsets),
                        recording(rate: 48_000, offsets: offsets, missing: [1, 3, 5, 7, 9]),
                        recording(rate: 48_000, offsets: offsets, missing: Set(0...10)),
                        [Float](repeating: 0, count: 240_000)] {
            XCTAssertThrowsError(try TimingMeasurement.analyze(samples, rate: 48_000))
        }

    }

    func testLateInputCannotSwapLeftAndRight() {
        let samples = recording(rate: 48_000, offsets: Array(repeating: 3, count: 5))
        let late = Array(samples.dropFirst(13_440)) + [Float](repeating: 0, count: 13_440)
        XCTAssertThrowsError(try TimingMeasurement.analyze(late, rate: 48_000))
    }
}
