import Foundation

/// Platform boundary for display brightness.
public protocol BrightnessSystem: AnyObject {
    func displays() -> [DisplayInfo]
    /// 0...1, or nil if unreadable (asleep, disconnected, unsupported).
    func brightness(runtimeID: UInt32) -> Double?
    func setBrightness(_ value: Double, runtimeID: UInt32) throws
    /// nil when unknown.
    func autoBrightnessEnabled(runtimeID: UInt32) -> Bool?
}

/// In-memory brightness hardware for tests and UI previews. Records every write.
public final class FakeBrightnessSystem: BrightnessSystem {
    public var list: [DisplayInfo]
    public var values: [UInt32: Double]
    public var auto: [UInt32: Bool] = [:]
    public private(set) var writes: [(UInt32, Double)] = []

    public init(list: [DisplayInfo], values: [UInt32: Double]) {
        self.list = list
        self.values = values
    }

    public func displays() -> [DisplayInfo] { list }
    public func brightness(runtimeID: UInt32) -> Double? { values[runtimeID] }
    public func setBrightness(_ value: Double, runtimeID: UInt32) throws {
        writes.append((runtimeID, value))
        values[runtimeID] = value
    }
    public func autoBrightnessEnabled(runtimeID: UInt32) -> Bool? { auto[runtimeID] }
}

/// In-memory Core Audio for tests and UI previews. Records every mutation.
public final class FakeAudioSystem: AudioSystem {
    public var devices: [AudioOutputInfo]
    public var defaultUID: String?
    public var volumes: [String: Double] = [:]
    public var mutes: [String: Bool] = [:]
    public var aggregates: [String: [String]] = [:]
    public var stereo: [String: (Int, Int)] = [:]
    public private(set) var log: [String] = []
    /// Operations to fail, e.g. "create", "stereo", "default", "destroy",
    /// "volume:<uid>", "mute:<uid>". "stereo-ignored" accepts the write but keeps the old value.
    public var failing: Set<String> = []
    /// Simulates Core Audio publishing fewer channels than planned.
    public var createdChannelShortfall = 0
    /// Devices with a dB curve, linear in dB from -range (scalar 0) to 0 dB (scalar 1).
    public var decibelRange: [String: Double] = [:]
    /// Called after every write, to check intermediate states.
    public var didWrite: (() -> Void)?

    private func check(_ op: String) throws {
        if failing.contains(op) { throw AudioSystemError.status("Fake \(op)", -1) }
    }

    public init(devices: [AudioOutputInfo], defaultUID: String?) {
        self.devices = devices
        self.defaultUID = defaultUID
        for d in devices { volumes[d.uid] = 0.5; mutes[d.uid] = false }
    }

    public private(set) var outputReads = 0
    public func outputs() -> [AudioOutputInfo] {
        outputReads += 1
        return devices
    }
    public func defaultOutputUID() -> String? { defaultUID }
    public func setDefaultOutput(uid: String) throws {
        guard devices.contains(where: { $0.uid == uid }) else { throw AudioSystemError.deviceMissing(uid) }
        try check("default")
        log.append("default \(uid)")
        defaultUID = uid
    }
    public func volume(uid: String) -> Double? { volumes[uid] }
    public func setVolume(_ value: Double, uid: String) throws { try check("volume:\(uid)"); log.append("volume \(uid) \(value)"); volumes[uid] = value; didWrite?() }
    public func volumeDecibels(scalar: Double, uid: String) -> Double? { decibelRange[uid].map { -$0 * (1 - min(max(scalar, 0), 1)) } }
    public func volumeScalar(decibels: Double, uid: String) -> Double? { decibelRange[uid].map { min(max(1 + decibels / $0, 0), 1) } }
    public func isMuted(uid: String) -> Bool? { mutes[uid] }
    public func setMuted(_ muted: Bool, uid: String) throws {
        try check("mute:\(uid)")
        log.append("mute \(uid) \(muted)")
        // "ignore-mute:<uid>" accepts the write but the device stays as it was.
        if !failing.contains("ignore-mute:\(uid)") { mutes[uid] = muted }
        didWrite?()
    }

    public func aggregateExists(uid: String) -> Bool { aggregates[uid] != nil }
    public func aggregateSubdevices(uid: String) -> [String]? { aggregates[uid] }
    public func createAggregate(_ plan: AggregatePlan) throws {
        try check("create")
        log.append("create \(AggregatePlan.uid) \(plan.subdevices.map(\.uid))")
        aggregates[AggregatePlan.uid] = plan.subdevices.map(\.uid)
        stereo[AggregatePlan.uid] = (1, 2)
        devices.append(AudioOutputInfo(uid: AggregatePlan.uid, name: AggregatePlan.name, outputChannels: plan.totalOutputChannels - createdChannelShortfall, isAggregate: true, hasVolume: false, hasMute: false))
    }
    public func destroyAggregate(uid: String) throws {
        try check("destroy")
        log.append("destroy \(uid)")
        aggregates[uid] = nil
        stereo[uid] = nil
        devices.removeAll { $0.uid == uid }
        if defaultUID == uid { defaultUID = devices.first?.uid }
    }
    public func stereoChannels(uid: String) -> (Int, Int)? { stereo[uid] }
    public func setStereoChannels(_ channels: (Int, Int), uid: String) throws {
        try check("stereo")
        log.append("stereo \(uid) \(channels.0),\(channels.1)")
        if !failing.contains("stereo-ignored") { stereo[uid] = channels }
    }
}

/// Synthetic fixture mirroring the target desk: Studio Display on the left,
/// Studio Display XDR on the right, both 8-channel speakers, plus a user-made aggregate.
public enum SampleSetup {
    public static let studioLabels: [UInt32] = [1, 2, 3, 4, 5, 6, 49, 51]
    public static let leftDisplay = DisplayInfo(key: DisplayKey(vendor: 1552, model: 44602, serial: 1), runtimeID: 3, name: "Studio Display", originX: -2560, isBuiltin: false, canChangeBrightness: true)
    public static let rightDisplay = DisplayInfo(key: DisplayKey(vendor: 1552, model: 44610, serial: 2), runtimeID: 2, name: "Studio Display XDR", originX: 0, isBuiltin: false, canChangeBrightness: true)
    public static let builtin = DisplayInfo(key: DisplayKey(vendor: 1552, model: 41058, serial: 3), runtimeID: 1, name: "Built-in Retina Display", originX: -1710, isBuiltin: true, canChangeBrightness: true)
    public static let leftSpeakers = AudioOutputInfo(uid: "fake:studio-display", name: "Studio Display Speakers", outputChannels: 8, channelLabels: studioLabels)
    public static let rightSpeakers = AudioOutputInfo(uid: "fake:studio-display-xdr", name: "Studio Display XDR Speakers", outputChannels: 8, channelLabels: studioLabels)
    public static let headphones = AudioOutputInfo(uid: "fake:headphones", name: "Headphones", outputChannels: 2, channelLabels: [1, 2])
    public static let userAggregate = AudioOutputInfo(uid: "~:AMS2_Aggregate:0", name: "Aggregate Device", outputChannels: 16, isAggregate: true, hasVolume: false, hasMute: false)

    public static func audio(defaultUID: String? = rightSpeakers.uid) -> FakeAudioSystem {
        let a = FakeAudioSystem(devices: [leftSpeakers, rightSpeakers, headphones, userAggregate], defaultUID: defaultUID)
        a.aggregates[userAggregate.uid] = [rightSpeakers.uid, leftSpeakers.uid]
        a.stereo[userAggregate.uid] = (1, 2)
        return a
    }

    /// The StudioTools Stereo driver's device, as macOS lists it once installed.
    public static let nativeOutput = AudioOutputInfo(uid: NativeOutput.uid, name: NativeOutput.name, outputChannels: 2, channelLabels: [1, 2])

    /// `audio()` with the native output installed at half volume, unmuted.
    public static func audioWithNative(defaultUID: String? = rightSpeakers.uid) -> FakeAudioSystem {
        let a = audio(defaultUID: defaultUID)
        a.devices.append(nativeOutput)
        a.volumes[NativeOutput.uid] = 0.5
        a.mutes[NativeOutput.uid] = false
        return a
    }

    public static func brightness() -> FakeBrightnessSystem {
        let b = FakeBrightnessSystem(list: [rightDisplay, builtin, leftDisplay], values: [3: 0.76, 2: 0.84, 1: 0.76])
        b.auto[2] = true
        return b
    }
}
