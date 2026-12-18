import Foundation

/// The XDR settings that visually match each Studio Display setting, brightest first.
public struct BrightnessCalibration: Codable, Equatable, Sendable {
    public static let levels = [1.0, 0.75, 0.5, 0.25]
    public let studio: DisplayKey
    public let xdr: DisplayKey
    public let matches: [Double]

    public init?(studio: DisplayKey, xdr: DisplayKey, matches: [Double]) {
        guard studio != xdr, matches.count == Self.levels.count,
              matches.allSatisfy({ $0 > 0 && $0 <= 1 }),
              zip(matches, matches.dropFirst()).allSatisfy({ $0 > $1 }) else { return nil }
        self.studio = studio
        self.xdr = xdr
        self.matches = matches
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let curve = try Self(studio: c.decode(DisplayKey.self, forKey: .studio),
                                   xdr: c.decode(DisplayKey.self, forKey: .xdr),
                                   matches: c.decode([Double].self, forKey: .matches)) else {
            throw DecodingError.dataCorruptedError(forKey: .matches, in: c, debugDescription: "Invalid brightness matches")
        }
        self = curve
    }

    // Beyond the last match, each point uses one remaining XDR slider point.
    // These are control positions, not estimates of luminance.
    public var maximum: Double { 1 + (1 - matches[0]) }

    public func xdrSetting(for level: Double) -> Double {
        if level >= 1 { return min(1, matches[0] + (level - 1)) }
        return interpolate(level, from: Self.levels, to: matches)
    }

    public func sharedLevel(forXDR value: Double) -> Double {
        if value >= matches[0] { return min(maximum, 1 + (value - matches[0])) }
        return interpolate(value, from: matches, to: Self.levels)
    }

    private func interpolate(_ value: Double, from x: [Double], to y: [Double]) -> Double {
        var lowerX = 0.0, lowerY = 0.0
        for i in x.indices.reversed() {
            if value <= x[i] {
                return lowerY + (y[i] - lowerY) * (max(0, value) - lowerX) / (x[i] - lowerX)
            }
            lowerX = x[i]
            lowerY = y[i]
        }
        return lowerY
    }
}

public struct BrightnessTrial {
    let studio: DisplayInfo
    let xdr: DisplayInfo
    let original: [DisplayKey: Double]
    let originalCalibration: BrightnessCalibration?
    var matches: [Double] = []
    public internal(set) var setting: Double
    public var step: Int { matches.count }
    public var reference: Double { BrightnessCalibration.levels[step] }
    public var isLast: Bool { step == BrightnessCalibration.levels.count - 1 }
    public var previous: Double? { matches.last }
}
