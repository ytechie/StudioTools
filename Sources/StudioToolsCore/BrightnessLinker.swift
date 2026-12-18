import Foundation

public struct BrightnessWrite: Equatable, Sendable {
    public var display: DisplayKey
    public var value: Double
}

/// Keeps two displays' manual brightness in step. Pure logic: the caller feeds
/// observed hardware values and performs the returned writes.
///
/// - The first observation only records a baseline (no writes on launch/enable/wake).
/// - A change on one display is mirrored using the saved curve or fixed offsets.
/// - A display we just wrote is "settling" for `settleInterval`; its readings are
///   adopted silently so ramps and rounding echoes cannot bounce back.
/// - Simultaneous changes on both displays (system dimming, wake) re-baseline.
public struct BrightnessLinker: Sendable {
    public static let tolerance = 0.004
    public static let maxTrim = 0.25

    public var displays: [DisplayKey]
    public var trims: [DisplayKey: Double]
    public var calibration: BrightnessCalibration?
    public var settleInterval: TimeInterval

    public private(set) var lastKnown: [DisplayKey: Double] = [:]
    private var settlingUntil: [DisplayKey: Date] = [:]

    public init(displays: [DisplayKey], trims: [DisplayKey: Double] = [:], settleInterval: TimeInterval = 1.0) {
        self.displays = displays
        self.trims = trims
        self.settleInterval = settleInterval
    }

    public var hasBaseline: Bool { displays.allSatisfy { lastKnown[$0] != nil } }

    public func trim(_ key: DisplayKey) -> Double {
        min(max(trims[key] ?? 0, -Self.maxTrim), Self.maxTrim)
    }

    /// Shared level implied by a display's value.
    public func sharedLevel(from key: DisplayKey, value: Double) -> Double {
        if let calibration {
            return key == calibration.xdr ? calibration.sharedLevel(forXDR: value) : clamp(value)
        }
        return clamp(value - trim(key))
    }

    public func target(for key: DisplayKey, shared: Double) -> Double {
        if let calibration {
            return key == calibration.xdr ? calibration.xdrSetting(for: shared) : clamp(shared)
        }
        return clamp(shared + trim(key))
    }

    /// Forget history; the next observation becomes the baseline.
    public mutating func reset(settleFrom now: Date? = nil) {
        lastKnown = [:]
        settlingUntil = [:]
        if let now {
            for key in displays { settlingUntil[key] = now.addingTimeInterval(settleInterval) }
        }
    }

    /// Feed one set of readings. Missing displays (asleep/unplugged) reset the link.
    public mutating func observe(_ observed: [DisplayKey: Double], now: Date) -> [BrightnessWrite] {
        guard displays.count == 2, displays.allSatisfy({ observed[$0] != nil }) else {
            reset()
            return []
        }
        guard hasBaseline else {
            for d in displays { lastKnown[d] = observed[d] }
            return []
        }

        var userChanged: [DisplayKey] = []
        for d in displays {
            let value = observed[d]!
            guard abs(value - lastKnown[d]!) > Self.tolerance else { continue }
            if let until = settlingUntil[d], now < until {
                lastKnown[d] = value
            } else {
                userChanged.append(d)
            }
        }

        guard userChanged.count == 1, let source = userChanged.first else {
            for d in userChanged { lastKnown[d] = observed[d] }
            return []
        }

        let value = observed[source]!
        lastKnown[source] = value
        let shared = sharedLevel(from: source, value: value)
        return displays.filter { $0 != source }.compactMap { other in
            write(other, target(for: other, shared: shared), current: observed[other]!, now: now)
        }
    }

    /// Explicit user action: set both displays from a shared level.
    public mutating func setShared(_ shared: Double, current: [DisplayKey: Double], now: Date) -> [BrightnessWrite] {
        let level = min(max(shared, 0), calibration?.maximum ?? 1)
        return displays.compactMap { d in
            write(d, target(for: d, shared: level), current: current[d], now: now)
        }
    }

    /// Explicit user action: make the other display match `reference`.
    public mutating func match(reference: DisplayKey, current: [DisplayKey: Double], now: Date) -> [BrightnessWrite] {
        guard let value = current[reference] else { return [] }
        lastKnown[reference] = value
        let shared = sharedLevel(from: reference, value: value)
        return displays.filter { $0 != reference }.compactMap { d in
            write(d, target(for: d, shared: shared), current: current[d], now: now)
        }
    }

    private mutating func write(_ key: DisplayKey, _ value: Double, current: Double?, now: Date) -> BrightnessWrite? {
        if let current, abs(current - value) <= Self.tolerance {
            lastKnown[key] = current
            return nil
        }
        lastKnown[key] = value
        settlingUntil[key] = now.addingTimeInterval(settleInterval)
        return BrightnessWrite(display: key, value: value)
    }

    private func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
}
