import CoreAudio
import Foundation
import StudioToolsRT

/// Where each system stereo channel is read and which speaker channels it is copied to.
/// Lanes are 0-based and count channels across all buffers in order, so an 8 + 8 pair
/// has input lanes 0...15 (the tapped stereo pair) and output lanes 0...15 (the speakers).
public struct FanOutRoute: Codable, Equatable, Sendable {
    /// Speaker UIDs in lane order (left screen first). Part of equality, so a swap
    /// between two identical screens still counts as a different route.
    public var speakers: [String]
    public var sourceLeft: Int
    public var sourceRight: Int
    public var leftTargets: [Int]
    public var rightTargets: [Int]
    public var lanes: Int
    public var source: FanOutSource.Kind

    /// `source` decides where apps' stereo comes from: the pair aggregate's tapped
    /// streams (lanes follow its stereo channels) or the native StudioTools Stereo
    /// device or the XDR's verified front pair (lanes 0 and 1).
    public init(_ plan: AggregatePlan, source: FanOutSource.Kind = .pairAggregate) {
        let leftOffset = plan.subdevices[0].channelOffset
        let rightOffset = plan.subdevices[1].channelOffset
        speakers = plan.subdevices.map(\.uid)
        self.source = source
        switch source {
        case .pairAggregate:
            sourceLeft = plan.stereoChannels.left - 1
            sourceRight = plan.stereoChannels.right - 1
        case .native, .xdr:
            sourceLeft = 0
            sourceRight = 1
        }
        leftTargets = plan.leftFront.map { leftOffset + $0 - 1 }
        rightTargets = plan.rightFront.map { rightOffset + $0 - 1 }
        lanes = plan.totalOutputChannels
    }

    /// 1-based, for people: "Left → 1+2, Right → 9+10".
    public var summary: String {
        let l = leftTargets.map { String($0 + 1) }.joined(separator: "+")
        let r = rightTargets.map { String($0 + 1) }.joined(separator: "+")
        return "Left → \(l), Right → \(r)"
    }
}

/// Where the engine reads apps' stereo from.
public struct FanOutSource: Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable { case pairAggregate, native, xdr }
    public var kind: Kind
    public var uid: String
    public var excludedApps: [String]
    public init(_ kind: Kind, uid: String, excludedApps: [String] = []) {
        self.kind = kind
        self.uid = uid
        self.excludedApps = excludedApps
    }
}

/// Native volume curve shared by the driver and the mixer: the driver publishes
/// dB = 40·log10(scalar) (floor -96 dB), so the linear gain is scalar².
public enum NativeVolume {
    public static let minDecibels = -96.0
    public static func decibels(scalar: Double) -> Double {
        scalar <= 0 ? minDecibels : max(minDecibels, 40 * log10(min(scalar, 1)))
    }
    public static func gain(scalar: Double, muted: Bool) -> Float {
        muted || scalar <= 0 ? 0 : Float(min(scalar, 1) * min(scalar, 1))
    }
}

/// Manual delay of one physical screen's speakers, to line the two screens up by ear.
public struct SpeakerTiming: Codable, Equatable, Sendable {
    public static let maxMilliseconds = 50.0
    public static let step = 0.1
    /// Speakers (UID) that are delayed; nil or 0 ms means no delay.
    public var delayedSpeakerUID: String?
    public var milliseconds: Double

    public init(delayedSpeakerUID: String? = nil, milliseconds: Double = 0) {
        self.delayedSpeakerUID = delayedSpeakerUID
        self.milliseconds = Self.clamp(milliseconds)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(delayedSpeakerUID: try c.decodeIfPresent(String.self, forKey: .delayedSpeakerUID),
                  milliseconds: (try? c.decode(Double.self, forKey: .milliseconds)) ?? 0)
    }

    public static func clamp(_ ms: Double) -> Double {
        guard ms.isFinite else { return 0 }
        return (min(max(ms, 0), maxMilliseconds) / step).rounded() * step
    }

    /// Delay in milliseconds for each side of `route` (left, right).
    public func delays(for speakers: [String]) -> (left: Double, right: Double) {
        guard milliseconds > 0, let uid = delayedSpeakerUID else { return (0, 0) }
        return (speakers.first == uid ? milliseconds : 0, speakers.dropFirst().first == uid ? milliseconds : 0)
    }
}

/// Test sounds share the playback route and have their own signal levels.
public enum TestSignal: Equatable, Sendable {
    /// 0.6 s tone on one side only.
    case tone(Side)
    /// Synchronized clicks every half second until stopped.
    case click
}

/// Real-time fan-out. Per side it takes one mono signal (the source lane times the
/// volume gain, or a test signal), passes it through that side's delay line and
/// writes it to every front target of that side. All other output lanes are silent.
/// Nothing is summed across sides and gain never exceeds 1.
///
/// Threading: setters run on any thread and publish each control (gain, both delays,
/// test command) as one lock-free 64-bit word, so the I/O thread always reads a
/// coherent value. The I/O thread keeps its own state and publishes readouts the same
/// way. `render` takes no locks and allocates nothing; changes are smoothed there
/// (gain ramps, delay changes crossfade).
public final class FanOutMixer: @unchecked Sendable {
    public static let testAmplitude: Float = 0.08 // -22 dBFS
    public static let toneSeconds = 0.6
    public static let clickAmplitude: Float = 0.4 // 5x the test tone, about +14 dB
    public static let clickInterval = 0.5
    /// Gain moves at most this much per second (full scale in 20 ms).
    static let gainRampSeconds = 0.02
    /// Delay changes crossfade over this long.
    static let delayFadeSeconds = 0.01
    static let ringSize = 16_384 // > 50 ms at 192 kHz
    /// Frames rendered per inner pass; larger callbacks are done in several passes.
    static let chunk = 1024

    public let route: FanOutRoute
    public var renderedFrames: UInt64 { load(.rendered) }
    public let sampleRate: Double

    /// Shared words. Writers → I/O: gain, delay, test, serial. I/O → readers: the rest.
    private enum Word: Int, CaseIterable {
        case targetGain, targetDelay, testCommand, testSerial, holdMusic
        case rendered, lastHeard, appliedDelay, testState
        /// Address of a heartbeat page the I/O thread reports each callback to (0 = none).
        case pulse
    }

    /// Touched only by the I/O thread once audio starts.
    private struct IOState {
        var gain: Float = 0
        var delay = (0, 0)
        var fadeFrom = (0, 0)
        var fadePos = (Int.max, Int.max)
        var seenSerial: UInt64 = 0
        var testActive = 0
        var testFrame = 0
        var write = 0
        var rendered = 0
        var lastHeard = 0
    }

    private let words: UnsafeMutablePointer<UInt64>
    private let io: UnsafeMutablePointer<IOState>
    private let rings: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>
    private let targets: UnsafeMutablePointer<Int>
    private let match: OpaquePointer?
    private let leftCount: Int
    private let rightCount: Int

    public static var isLockFree: Bool { st_is_lock_free() != 0 }

    /// `gain` is the starting target; the output always fades in from silence.
    /// The starting delay applies at once, without a crossfade.
    public init(route: FanOutRoute, sampleRate: Double, gain: Float = 1, delay: (left: Double, right: Double) = (0, 0)) {
        self.route = route
        self.sampleRate = sampleRate
        match = route.source == .xdr ? st_match_create() : nil
        words = .allocate(capacity: Word.allCases.count)
        words.initialize(repeating: 0, count: Word.allCases.count)
        io = .allocate(capacity: 1)
        io.initialize(to: IOState())
        rings = .allocate(capacity: 2 * Self.ringSize)
        rings.initialize(repeating: 0, count: 2 * Self.ringSize)
        scratch = .allocate(capacity: 2 * Self.chunk)
        scratch.initialize(repeating: 0, count: 2 * Self.chunk)
        leftCount = route.leftTargets.count
        rightCount = route.rightTargets.count
        targets = .allocate(capacity: max(1, leftCount + rightCount))
        for (i, t) in (route.leftTargets + route.rightTargets).enumerated() { (targets + i).initialize(to: t) }
        setGain(gain)
        setDelay(leftMilliseconds: delay.left, rightMilliseconds: delay.right)
        let d = Self.unpack(load(.targetDelay))
        io.pointee.delay = d
        store(.appliedDelay, Self.pack(d))
    }

    deinit {
        st_match_destroy(match)
        words.deallocate()
        io.deallocate()
        rings.deallocate()
        scratch.deallocate()
        targets.deallocate()
    }

    @inline(__always) private func load(_ w: Word) -> UInt64 { st_load(words + w.rawValue) }
    @inline(__always) private func store(_ w: Word, _ v: UInt64) { st_store(words + w.rawValue, v) }
    @inline(__always) private static func pack(_ d: (Int, Int)) -> UInt64 { UInt64(UInt32(d.0)) | UInt64(UInt32(d.1)) << 32 }
    @inline(__always) private static func unpack(_ v: UInt64) -> (Int, Int) { (Int(UInt32(truncatingIfNeeded: v)), Int(UInt32(truncatingIfNeeded: v >> 32))) }

    public var targetGain: Float { Float(bitPattern: UInt32(truncatingIfNeeded: load(.targetGain))) }

    /// Single control-thread writer. Coefficients are prepared outside the I/O callback.
    @MainActor public func setMatch(_ profile: SpeakerMatch?, curve: TargetCurve = .matched) throws {
        guard let match else { throw AudioSystemError.verification("Speaker matching requires the XDR route.") }
        if let profile, curve != .original {
            guard profile.valid, profile.speakers == route.speakers, (44_100...192_000).contains(sampleRate) else {
                throw AudioSystemError.verification("This profile doesn’t match the current speakers or sample rate.")
            }
            guard !curve.shapesTone || profile.supportsTargets else {
                throw AudioSystemError.verification("Run Auto-Match again to measure shared peaks.")
            }
            let sections = profile.filters(for: curve).map { $0.section(rate: sampleRate) }
            guard sections.count <= Int(STBankCapacity) else {
                throw AudioSystemError.verification("Too many filters for this speaker profile.")
            }
            st_match_publish(match, sections, Int32(sections.count))
        } else {
            st_match_publish(match, nil, 0)
        }
    }

    public func setGain(_ gain: Float) {
        let g = gain.isNaN ? 0 : min(max(gain, 0), 1)
        store(.targetGain, UInt64(g.bitPattern))
    }

    /// Both sides change together in one word.
    public func setDelay(leftMilliseconds: Double, rightMilliseconds: Double) {
        store(.targetDelay, Self.pack((frames(leftMilliseconds), frames(rightMilliseconds))))
    }

    /// Whole frames for `ms` at this sample rate (0.1 ms = 4.8 frames at 48 kHz → 5).
    public func frames(_ ms: Double) -> Int {
        min(Self.ringSize - 1, max(0, Int((SpeakerTiming.clamp(ms) * sampleRate / 1000).rounded())))
    }

    /// Frames of delay the I/O thread is applying per side (the latest target once a
    /// crossfade has started).
    public var appliedDelayFrames: (left: Int, right: Int) { Self.unpack(load(.appliedDelay)) }

    /// Publishes kind and a fresh serial in one word; the I/O thread starts it once.
    public func start(_ signal: TestSignal) {
        let kind: UInt64
        switch signal {
        case .tone(let side): kind = side == .left ? 1 : 2
        case .click: kind = 3
        }
        publishTest(kind)
    }

    public var clicksPlaying: Bool { load(.testCommand) & 0xFF == 3 }
    public func startMeasurement(response: Bool = false) { publishTest(response ? 5 : 4) }
    public func holdMusic(_ hold: Bool) { store(.holdMusic, hold ? 1 : 0) }
    public func stopMeasurement() {
        let kind = load(.testCommand) & 0xFF
        if kind == 4 || kind == 5 { publishTest(0) }
    }
    public func stopClicks() {
        if clicksPlaying { publishTest(0) }
    }

    private func publishTest(_ kind: UInt64) {
        let serial = st_add(words + Word.testSerial.rawValue, 1)
        store(.testCommand, serial << 8 | kind)
    }

    public func startTest(_ side: Side) { start(.tone(side)) }

    /// Each callback records its frame count and time in `page` (a `HeartbeatPage`),
    /// so a separate process can tell a running renderer from a stalled one.
    public func attachPulse(_ page: UnsafeMutablePointer<UInt64>?) {
        store(.pulse, UInt64(UInt(bitPattern: page)))
    }

    public var testPlaying: Bool {
        let state = load(.testState)
        return state & 0xFF != 0 || load(.testCommand) >> 8 != state >> 8
    }

    /// True if apps' sound (not test signals) reached the mixer in the last `window` seconds.
    public func receivedSound(within window: Double = 2) -> Bool {
        let heard = load(.lastHeard), rendered = load(.rendered)
        return heard > 0 && Double(rendered &- heard) <= window * sampleRate
    }

    public func render(input: UnsafePointer<AudioBufferList>?, output: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        let st = io
        let out = UnsafeMutableAudioBufferListPointer(output)
        for b in out { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        let inp = input.map { UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: $0)) }
        let srcL = inp.flatMap { Self.lane($0, route.sourceLeft, frames) }
        let srcR = inp.flatMap { Self.lane($0, route.sourceRight, frames) }

        var heard = false
        if let s = srcL { for i in 0..<frames where s.pointer[i * s.stride] != 0 { heard = true; break } }
        if !heard, let s = srcR { for i in 0..<frames where s.pointer[i * s.stride] != 0 { heard = true; break } }
        st.pointee.rendered += frames
        if heard { st.pointee.lastHeard = st.pointee.rendered }

        let command = load(.testCommand)
        if command >> 8 != st.pointee.seenSerial {
            st.pointee.seenSerial = command >> 8
            st.pointee.testActive = Int(command & 0xFF)
            st.pointee.testFrame = 0
        }
        let test = st.pointee.testActive
        let testStart = st.pointee.testFrame
        let testTotal: Int
        switch test {
        case 3: testTotal = max(1, Int(sampleRate * Self.clickInterval))
        case 4: testTotal = Int(sampleRate * TimingMeasurement.duration)
        case 5: testTotal = Int(sampleRate * FrequencyResponse.duration)
        default: testTotal = Int(sampleRate * Self.toneSeconds)
        }

        // Delay changes start a crossfade only when none is running.
        let fadeLen = max(1, Int(sampleRate * Self.delayFadeSeconds))
        let target = Self.unpack(load(.targetDelay))
        if st.pointee.fadePos.0 >= fadeLen, target.0 != st.pointee.delay.0 {
            st.pointee.fadeFrom.0 = st.pointee.delay.0; st.pointee.delay.0 = target.0; st.pointee.fadePos.0 = 0
        }
        if st.pointee.fadePos.1 >= fadeLen, target.1 != st.pointee.delay.1 {
            st.pointee.fadeFrom.1 = st.pointee.delay.1; st.pointee.delay.1 = target.1; st.pointee.fadePos.1 = 0
        }

        let step = Float(1 / max(1, sampleRate * Self.gainRampSeconds))
        let playbackGain = self.targetGain
        let targetGain: Float = load(.holdMusic) != 0 ? 0 : playbackGain
        var gain = st.pointee.gain
        let mask = Self.ringSize - 1
        let ringL = rings, ringR = rings + Self.ringSize
        let monoL = scratch, monoR = scratch + Self.chunk
        var w = st.pointee.write
        let delay = st.pointee.delay, from = st.pointee.fadeFrom
        var fade = st.pointee.fadePos

        var base = 0
        while base < frames {
            let n = min(Self.chunk, frames - base)
            for j in 0..<n {
                let i = base + j
                if gain < targetGain { gain = min(targetGain, gain + step) } else if gain > targetGain { gain = max(targetGain, gain - step) }
                var xl: Float = 0, xr: Float = 0
                if test != 0 {
                    let k = testStart + i
                    switch test {
                    case 1: xl = tone(k, total: testTotal)
                    case 2: xr = tone(k, total: testTotal)
                    case 4:
                        if targetGain > 0 { (xl, xr) = TimingMeasurement.sample(k, rate: sampleRate) }
                    case 5:
                        if playbackGain > 0 { (xl, xr) = FrequencyResponse.sample(k, rate: sampleRate) }
                    default:
                        if targetGain > 0 || route.source == .pairAggregate {
                            xl = click(k % testTotal)
                            xr = xl
                        }
                    }
                } else {
                    if let s = srcL { xl = s.pointer[i * s.stride] * gain }
                    if let s = srcR { xr = s.pointer[i * s.stride] * gain }
                }
                ringL[w] = xl
                ringR[w] = xr
                monoL[j] = Self.read(ringL, w, delay.0, from.0, &fade.0, fadeLen, mask)
                monoR[j] = Self.read(ringR, w, delay.1, from.1, &fade.1, fadeLen, mask)
                w = (w + 1) & mask
            }
            if let match, test == 0 || test == 5 {
                st_match_process(match, monoL, monoR, Int32(n), 1 / (sampleRate * 0.02))
            }
            for t in 0..<(leftCount + rightCount) {
                guard let d = Self.lane(out, targets[t], frames) else { continue }
                let mono = t < leftCount ? monoL : monoR
                for j in 0..<n { d.pointer[(base + j) * d.stride] = mono[j] }
            }
            base += n
        }
        st.pointee.gain = gain
        st.pointee.write = w
        st.pointee.fadePos = fade
        if test == 3 {
            st.pointee.testFrame = (testStart + frames) % testTotal
        } else if test != 0 {
            st.pointee.testFrame = testStart + frames
            if testStart + frames >= testTotal { st.pointee.testActive = 0 }
        }
        store(.rendered, UInt64(st.pointee.rendered))
        store(.lastHeard, UInt64(st.pointee.lastHeard))
        store(.appliedDelay, Self.pack(st.pointee.delay))
        store(.testState, st.pointee.seenSerial << 8 | UInt64(st.pointee.testActive))
        let pulse = load(.pulse)
        if pulse != 0, let page = UnsafeMutablePointer<UInt64>(bitPattern: UInt(pulse)) { st_pulse(page, UInt64(frames)) }
    }

    @inline(__always)
    private static func read(_ ring: UnsafeMutablePointer<Float>, _ w: Int, _ delay: Int, _ from: Int, _ fade: inout Int, _ len: Int, _ mask: Int) -> Float {
        let now = ring[(w - delay) & mask]
        guard fade < len else { return now }
        let a = Float(fade) / Float(len)
        fade += 1
        return ring[(w - from) & mask] * (1 - a) + now * a
    }

    private func tone(_ n: Int, total: Int) -> Float {
        guard n < total else { return 0 }
        let fade = max(1, Int(sampleRate * 0.02))
        let envelope = Float(min(1, Double(min(n, total - n)) / Double(fade)))
        return Self.testAmplitude * envelope * Float(sin(2 * .pi * 660 * Double(n) / sampleRate))
    }

    /// 2 ms raised-cosine-windowed 1 kHz burst at the start of each interval.
    private func click(_ k: Int) -> Float {
        let len = max(2, Int(sampleRate * 0.002))
        guard k < len else { return 0 }
        let window = 0.5 - 0.5 * cos(2 * .pi * Double(k) / Double(len - 1))
        return Self.clickAmplitude * Float(window * sin(2 * .pi * 1000 * Double(k) / sampleRate))
    }

    /// Pointer and stride for one lane, if its buffer holds `frames` Float32 frames.
    static func lane(_ list: UnsafeMutableAudioBufferListPointer, _ lane: Int, _ frames: Int) -> (pointer: UnsafeMutablePointer<Float>, stride: Int)? {
        guard lane >= 0 else { return nil }
        var first = 0
        for b in list {
            let n = Int(b.mNumberChannels)
            if lane < first + n {
                guard n > 0, let d = b.mData, Int(b.mDataByteSize) >= frames * n * MemoryLayout<Float>.size else { return nil }
                return (d.assumingMemoryBound(to: Float.self) + (lane - first), n)
            }
            first += n
        }
        return nil
    }
}

public typealias FanOutPlaybackState = (route: FanOutRoute?, receivingSound: Bool, clicksPlaying: Bool)

/// Plays system audio through the pair by reading the StudioTools aggregate's
/// stereo lanes and fanning each side out to its screen's front speakers.
public protocol FanOutEngine: AnyObject {
    /// Read all three indicators from the same renderer update.
    var playbackState: FanOutPlaybackState { get }
    /// Route of the running engine, nil when stopped.
    var runningRoute: FanOutRoute? { get }
    /// Starts reading `source` and playing through the plan's speakers. Replaces a
    /// running engine. New engines use the last gain and delay that were set.
    func start(plan: AggregatePlan, source: FanOutSource) throws
    func stop()
    /// Linear gain for apps' sound (native volume and mute); 1 for the pair aggregate.
    func setGain(_ gain: Float)
    /// Delay of each side's front speakers in milliseconds.
    func setDelay(left: Double, right: Double)
    /// Test sound through the fan-out. Uses the running engine when there is one;
    /// otherwise a temporary output-only engine (no capture).
    func play(_ signal: TestSignal, plan: AggregatePlan) throws
    var clicksPlaying: Bool { get }
    func stopClicks() throws
    /// Apps' sound reached the engine recently.
    var receivingSound: Bool { get }
    /// Heartbeat page that running engines report each audio callback to.
    func attachPulse(_ page: UnsafeMutablePointer<UInt64>?)
    /// Plays in another process (the menu app's view of the background renderer).
    /// That process owns the speakers' levels, so this one doesn't write them.
    var isRemote: Bool { get }
}

/// Another StudioTools process (the background renderer, or the menu app) is
/// already playing the pair. Not a failure: the pair stays on and this process waits.
public struct FanOutEngineBusy: Error, CustomStringConvertible {
    public init() {}
    public var description: String { "Another StudioTools process is playing the stereo pair." }
}

public extension FanOutEngine {
    var playbackState: FanOutPlaybackState { (runningRoute, receivingSound, clicksPlaying) }
    func attachPulse(_ page: UnsafeMutablePointer<UInt64>?) {}
    var isRemote: Bool { false }

    func playTest(_ side: Side, plan: AggregatePlan) throws { try play(.tone(side), plan: plan) }
}

public final class FakeFanOutEngine: FanOutEngine {
    public private(set) var clicksPlaying = false
    public func stopClicks() { clicksPlaying = false }
    public private(set) var runningRoute: FanOutRoute?
    public private(set) var log: [String] = []
    public private(set) var signals: [(TestSignal, FanOutRoute)] = []
    public private(set) var gain: Float = 1
    public private(set) var delay: (left: Double, right: Double) = (0, 0)
    public private(set) var source: FanOutSource?
    public var failStart = false
    public var receivingSound = false
    /// Stands in for the menu app's proxy to the background renderer.
    public var isRemote = false
    public init() {}

    /// Tone tests only, for older assertions.
    public var tests: [(Side, FanOutRoute)] {
        signals.compactMap { if case .tone(let side) = $0.0 { return (side, $0.1) } else { return nil } }
    }

    public func start(plan: AggregatePlan, source: FanOutSource) throws {
        if failStart { throw AudioSystemError.status("Fake engine start", -1) }
        runningRoute = FanOutRoute(plan, source: source.kind)
        self.source = source
        log.append("start \(source.uid) \(plan.subdevices.map(\.uid))")
    }

    public func stop() {
        if runningRoute != nil { clicksPlaying = false }
        if runningRoute != nil { log.append("stop") }
        runningRoute = nil
        source = nil
    }

    /// Called after every gain change, to check intermediate states.
    public var didSetGain: (() -> Void)?
    public func setGain(_ gain: Float) {
        if gain != self.gain { log.append("gain \(gain)") }
        self.gain = gain
        didSetGain?()
    }

    public func setDelay(left: Double, right: Double) {
        if (left, right) != delay { log.append("delay \(left) \(right)") }
        delay = (left, right)
    }

    public func play(_ signal: TestSignal, plan: AggregatePlan) throws {
        clicksPlaying = signal == .click
        signals.append((signal, runningRoute ?? FanOutRoute(plan)))
    }
}
