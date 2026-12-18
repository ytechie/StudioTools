import Foundation

public enum Side: String, Codable, CaseIterable, Sendable {
    case left, right

    public var other: Side { self == .left ? .right : .left }
    public var title: String { self == .left ? "Left" : "Right" }
}

/// Stable identity for a physical display: survives reboots and port changes,
/// unlike `CGDirectDisplayID`.
public struct DisplayKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public var vendor: UInt32
    public var model: UInt32
    public var serial: UInt32

    public init(vendor: UInt32, model: UInt32, serial: UInt32) {
        self.vendor = vendor
        self.model = model
        self.serial = serial
    }

    public var description: String { "\(vendor)-\(model)-\(serial)" }
}

public struct DisplayInfo: Identifiable, Hashable, Sendable {
    public var key: DisplayKey
    /// Session-scoped CoreGraphics display ID; only valid while connected.
    public var runtimeID: UInt32
    public var name: String
    /// Left edge in global screen coordinates; used to suggest left/right.
    public var originX: Double
    public var isBuiltin: Bool
    public var canChangeBrightness: Bool

    public var id: DisplayKey { key }

    public init(key: DisplayKey, runtimeID: UInt32, name: String, originX: Double, isBuiltin: Bool, canChangeBrightness: Bool) {
        self.key = key
        self.runtimeID = runtimeID
        self.name = name
        self.originX = originX
        self.isBuiltin = isBuiltin
        self.canChangeBrightness = canChangeBrightness
    }
}

/// Core Audio channel labels used by the planner (subset of `AudioChannelLabel`).
public enum ChannelLabel {
    public static let left: UInt32 = 1
    public static let right: UInt32 = 2
}

public struct AudioOutputInfo: Identifiable, Hashable, Sendable {
    /// Persistent Core Audio device UID.
    public var uid: String
    public var name: String
    public var outputChannels: Int
    /// One label per output channel (Core Audio `AudioChannelLabel`), empty if unknown.
    public var channelLabels: [UInt32]
    /// 1-based preferred stereo channels reported by the device, if any.
    public var preferredStereo: (Int, Int)?
    public var isAggregate: Bool
    public var hasVolume: Bool
    public var hasMute: Bool

    public var id: String { uid }

    public init(uid: String, name: String, outputChannels: Int, channelLabels: [UInt32] = [], preferredStereo: (Int, Int)? = (1, 2), isAggregate: Bool = false, hasVolume: Bool = true, hasMute: Bool = true) {
        self.uid = uid
        self.name = name
        self.outputChannels = outputChannels
        self.channelLabels = channelLabels
        self.preferredStereo = preferredStereo
        self.isAggregate = isAggregate
        self.hasVolume = hasVolume
        self.hasMute = hasMute
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.uid == b.uid && a.name == b.name && a.outputChannels == b.outputChannels
            && a.channelLabels == b.channelLabels && a.preferredStereo?.0 == b.preferredStereo?.0
            && a.preferredStereo?.1 == b.preferredStereo?.1 && a.isAggregate == b.isAggregate
            && a.hasVolume == b.hasVolume && a.hasMute == b.hasMute
    }

    public func hash(into h: inout Hasher) { h.combine(uid) }
}

/// One side of the setup: a physical screen and the speakers built into it.
public struct SideAssignment: Codable, Hashable, Sendable {
    public var display: DisplayKey?
    public var speakerUID: String?

    public init(display: DisplayKey? = nil, speakerUID: String? = nil) {
        self.display = display
        self.speakerUID = speakerUID
    }
}

/// The route the StudioTools aggregate was last built and verified with.
/// Kept separate from the side assignments so edits stay pending until applied.
public struct AppliedRoute: Codable, Equatable, Sendable {
    /// Subdevice UIDs in channel order (left first).
    public var subdevices: [String]
    /// 1-based stereo channels on the aggregate.
    public var stereo: [Int]

    public init(subdevices: [String], stereo: [Int]) {
        self.subdevices = subdevices
        self.stereo = stereo
    }
}

public struct Preferences: Codable, Equatable, Sendable {
    public var left = SideAssignment()
    public var right = SideAssignment()
    public var brightnessLinked = false
    /// Per-display offset added to the shared level, range -0.25...0.25.
    public var brightnessTrim: [String: Double] = [:]
    public var brightnessCalibration: BrightnessCalibration?
    public var volumeKeysEnabled = false
    /// Output that was selected before the stereo pair was turned on.
    public var previousOutputUID: String?
    public var appliedRoute: AppliedRoute?
    /// The user turned on stereo playback (which reads system audio) in this
    /// version. Older saved preferences lack it, so a pair left selected by 0.1
    /// never starts capture until the user turns it on again.
    public var stereoPlaybackOptIn = false
    /// Manual delay of one screen's speakers, to line the two up by ear.
    public var speakerTiming = SpeakerTiming()
    /// Hardware level both screens' speakers are held at while the pair plays through
    /// StudioTools Stereo (whose volume is the only volume control). Nil until first
    /// set, from the levels the screens had (see `PairSpeakerLevels.initialLevel`).
    /// Set once StudioTools Stereo's volume drives the screens' own speakers directly
    /// (0.5 and later). Before that, the screens kept their own level and the renderer
    /// scaled by volume²; the switch keeps the loudness that was heard.
    public var screensFollowVolume = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case left, right, brightnessLinked, brightnessTrim, brightnessCalibration, volumeKeysEnabled, previousOutputUID, appliedRoute, stereoPlaybackOptIn, speakerTiming, screensFollowVolume
    }

    /// Missing keys fall back to defaults and unknown ones (such as the retired
    /// `driverPosition`) are ignored, so older saved preferences still load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        left = try c.decodeIfPresent(SideAssignment.self, forKey: .left) ?? SideAssignment()
        right = try c.decodeIfPresent(SideAssignment.self, forKey: .right) ?? SideAssignment()
        brightnessLinked = try c.decodeIfPresent(Bool.self, forKey: .brightnessLinked) ?? false
        brightnessTrim = try c.decodeIfPresent([String: Double].self, forKey: .brightnessTrim) ?? [:]
        do {
            brightnessCalibration = try c.decodeIfPresent(BrightnessCalibration.self, forKey: .brightnessCalibration)
        } catch {
            NSLog("StudioTools: ignoring invalid brightness calibration: %@", String(describing: error))
        }
        volumeKeysEnabled = try c.decodeIfPresent(Bool.self, forKey: .volumeKeysEnabled) ?? false
        previousOutputUID = try c.decodeIfPresent(String.self, forKey: .previousOutputUID)
        appliedRoute = try c.decodeIfPresent(AppliedRoute.self, forKey: .appliedRoute)
        stereoPlaybackOptIn = try c.decodeIfPresent(Bool.self, forKey: .stereoPlaybackOptIn) ?? false
        speakerTiming = (try? c.decodeIfPresent(SpeakerTiming.self, forKey: .speakerTiming)) ?? SpeakerTiming()
        screensFollowVolume = (try? c.decodeIfPresent(Bool.self, forKey: .screensFollowVolume)).flatMap { $0 } ?? false
    }

    /// Three-way merge by setting: each top-level setting `mine` changed from `base`
    /// wins, everything else comes from `theirs` (the store as it is now).
    public static func merge(base: Preferences, mine: Preferences, theirs: Preferences) -> Preferences {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        func dict(_ p: Preferences) -> [String: Any]? {
            (try? enc.encode(p)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        func same(_ a: Any?, _ b: Any?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case let (a?, b?):
                let da = try? JSONSerialization.data(withJSONObject: ["v": a], options: .sortedKeys)
                let db = try? JSONSerialization.data(withJSONObject: ["v": b], options: .sortedKeys)
                return da != nil && da == db
            default: return false
            }
        }
        guard base != mine, base != theirs, var out = dict(theirs), let b = dict(base), let m = dict(mine) else {
            return base == theirs ? mine : theirs == mine ? mine : base == mine ? theirs : mine
        }
        for key in Set(b.keys).union(m.keys) where !same(b[key], m[key]) { out[key] = m[key] }
        guard let data = try? JSONSerialization.data(withJSONObject: out),
              let merged = try? JSONDecoder().decode(Preferences.self, from: data) else { return mine }
        return merged
    }

    public subscript(side: Side) -> SideAssignment {
        get { side == .left ? left : right }
        set { if side == .left { left = newValue } else { right = newValue } }
    }

    public func trim(for key: DisplayKey) -> Double { brightnessTrim[key.description] ?? 0 }
}

public protocol PreferencesStore: AnyObject {
    func load() -> Preferences
    func save(_ preferences: Preferences)
}

public final class InMemoryPreferencesStore: PreferencesStore {
    public var stored: Preferences
    public private(set) var saveCount = 0
    public init(_ preferences: Preferences = Preferences()) { stored = preferences }
    public func load() -> Preferences { stored }
    public func save(_ preferences: Preferences) { stored = preferences; saveCount += 1 }
}

public final class UserDefaultsPreferencesStore: PreferencesStore {
    private let defaults: UserDefaults
    private let key = "displays.preferences.v1"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func load() -> Preferences {
        // The menu app and background renderer share these; pick up the other's writes.
        defaults.synchronize()
        guard let data = defaults.data(forKey: key),
              let prefs = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        return prefs
    }

    public func save(_ preferences: Preferences) {
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: key) }
    }
}
