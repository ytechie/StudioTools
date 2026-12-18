import Foundation

public struct AggregatePlan: Equatable, Sendable {
    public struct SubDevice: Equatable, Sendable {
        public var uid: String
        public var outputChannels: Int
        /// Aggregate channel index (0-based) where this device's channel 1 lands.
        public var channelOffset: Int
        public var driftCompensation: Bool
    }

    public static let uid = "local.StudioTools.Displays.StereoPair"
    public static let name = "StudioTools Stereo"

    public var subdevices: [SubDevice]
    public var clockUID: String
    /// 1-based aggregate channels where macOS writes the system's stereo Left and
    /// Right. The fan-out engine reads these two lanes; nothing plays them directly.
    public var stereoChannels: (left: Int, right: Int)
    /// 1-based device channels of each screen's front pair (Left and Right labels).
    /// Each source channel is copied to every channel in its side's list.
    public var leftFront: [Int]
    public var rightFront: [Int]

    public var totalOutputChannels: Int { subdevices.reduce(0) { $0 + $1.outputChannels } }

    public static func == (a: Self, b: Self) -> Bool {
        a.subdevices == b.subdevices && a.clockUID == b.clockUID
            && a.stereoChannels.left == b.stereoChannels.left && a.stereoChannels.right == b.stereoChannels.right
            && a.leftFront == b.leftFront && a.rightFront == b.rightFront
    }
}

public enum StereoPlanError: Error, Equatable, CustomStringConvertible {
    case sameDevice
    case noOutputChannels(String)

    public var description: String {
        switch self {
        case .sameDevice: return "Left and right must use different speakers."
        case .noOutputChannels(let name): return "\(name) has no output channels."
        }
    }
}

/// Builds the app-owned aggregate layout: left speakers first (clock source),
/// right speakers second (drift-corrected). Channel counts come from the devices,
/// so an 8 + 8 pair yields a 16-channel aggregate with offsets 0 and 8.
public enum StereoPlanner {
    public static func plan(left: AudioOutputInfo, right: AudioOutputInfo) throws -> AggregatePlan {
        guard left.uid != right.uid else { throw StereoPlanError.sameDevice }
        for d in [left, right] where d.outputChannels < 1 { throw StereoPlanError.noOutputChannels(d.name) }

        let lc = channel(in: left, label: ChannelLabel.left)
        let rc = channel(in: right, label: ChannelLabel.right)

        return AggregatePlan(
            subdevices: [
                .init(uid: left.uid, outputChannels: left.outputChannels, channelOffset: 0, driftCompensation: false),
                .init(uid: right.uid, outputChannels: right.outputChannels, channelOffset: left.outputChannels, driftCompensation: true),
            ],
            clockUID: left.uid,
            stereoChannels: (lc, left.outputChannels + rc),
            leftFront: front(of: left),
            rightFront: front(of: right)
        )
    }

    /// The device's front Left and Right channels (one channel for mono devices).
    public static func front(of device: AudioOutputInfo) -> [Int] {
        let l = channel(in: device, label: ChannelLabel.left)
        let r = channel(in: device, label: ChannelLabel.right)
        return l == r ? [l] : [l, r]
    }

    /// 1-based channel carrying `label`; falls back to the device's preferred
    /// stereo pair, then to channels 1/2 (or 1 for mono devices).
    public static func channel(in device: AudioOutputInfo, label: UInt32) -> Int {
        if let i = device.channelLabels.prefix(device.outputChannels).firstIndex(of: label) { return i + 1 }
        let isLeft = label == ChannelLabel.left
        if let p = device.preferredStereo, (1...device.outputChannels).contains(p.0), (1...device.outputChannels).contains(p.1) {
            return isLeft ? p.0 : p.1
        }
        return isLeft || device.outputChannels < 2 ? 1 : 2
    }
}
