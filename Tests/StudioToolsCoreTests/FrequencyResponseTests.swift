import XCTest
@testable import StudioToolsCore

final class FrequencyResponseTests: XCTestCase {
    private func capture(_ rate: Double, right: Float = 1) -> [Float] {
        (0..<Int(rate * FrequencyResponse.duration)).map {
            let (l, r) = FrequencyResponse.sample($0, rate: rate)
            return l + r * right
        }
    }

    func testSharedReferencePreservesLevelDifference() throws {
        for rate in [44_100.0, 48_000, 96_000] {
            let result = try FrequencyResponse.analyze(capture(rate, right: 0.5), rate: rate)
            XCTAssertEqual(result.bands.count, 27)
            for band in result.bands {
                XCTAssertEqual(band.difference, -6.02, accuracy: 0.03)
                XCTAssertEqual(band.left, 3.01, accuracy: 0.03)
            }
        }
    }

    func testFindsHighFrequencyRollOff() throws {
        var signal = capture(48_000)
        // Two-sample moving average on only the XDR sweeps.
        for start in [144_000, 384_000] {
            for i in (start..<(start + 120_000)).reversed() {
                signal[i] = (signal[i] + signal[i - 1]) * 0.5
            }
        }
        let result = try FrequencyResponse.analyze(signal, rate: 48_000)
        XCTAssertEqual(result.bands.first { $0.id == 1000 }!.difference, 0, accuracy: 0.1)
        XCTAssertEqual(result.bands.last!.difference, -6, accuracy: 0.5)
        XCTAssertEqual(result.largest?.id, 16000)
    }

    func testLateSweepsWithNoiseAndReflection() throws {
        let dry = capture(48_000, right: 0.5)
        var mic = [Float](repeating: 0, count: dry.count)
        var seed: UInt32 = 23
        for i in mic.indices {
            seed = seed &* 1664525 &+ 1013904223
            mic[i] = (Float(seed) / Float(UInt32.max) - 0.5) * 0.001
            if i >= 14_400 { mic[i] += dry[i - 14_400] }
            if i >= 14_880 { mic[i] += dry[i - 14_880] * 0.3 }
        }
        let result = try FrequencyResponse.analyze(mic, rate: 48_000)
        XCTAssertEqual(result.bands.count, 27)
        XCTAssertEqual(result.meanDifference, -6.02, accuracy: 0.1)
    }

    func testRejectsMissingClippedOrInconsistentSweeps() {
        var signal = capture(48_000)
        signal[50_000] = 1
        XCTAssertThrowsError(try FrequencyResponse.analyze(signal, rate: 48_000))
        signal[50_000] = 0
        for i in 384_000..<504_000 { signal[i] *= 0.25 }
        XCTAssertThrowsError(try FrequencyResponse.analyze(signal, rate: 48_000))
        XCTAssertThrowsError(try FrequencyResponse.analyze(capture(48_000, right: 0), rate: 48_000))
        XCTAssertThrowsError(try FrequencyResponse.analyze([], rate: 48_000))
    }
}
