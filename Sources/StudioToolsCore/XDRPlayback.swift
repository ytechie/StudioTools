import Foundation

/// Keep physical speaker identities across sleep, login and partial reconnects.
public final class XDRPlayback {
    public struct Speakers: Codable, Equatable {
        public let master: String
        public let follower: String
    }
    public static let teamsExclusions = [
        "com.microsoft.teams2", "com.microsoft.teams2.helper",
        "com.microsoft.teams2.modulehost", "com.microsoft.teams",
        "com.microsoft.edgewebview2.helper", "com.microsoft.edgewebview2.helper.renderer"
    ]
    public let master: String
    public let follower: String
    private let audio: AudioSystem
    private let engine: FanOutEngine
    public private(set) var masterLevel: Double?
    public var speakers: Speakers { Speakers(master: master, follower: follower) }
    public var timing: SpeakerTiming {
        didSet { if timing != oldValue { applyTiming() } }
    }
    public var excludedApps: [String] = [] {
        didSet { if oldValue != excludedApps { stop() } }
    }
    public var teamsOnXDROnly = true {
        didSet { if oldValue != teamsOnXDROnly { stop() } }
    }
    public var tapExclusions: [String] {
        (teamsOnXDROnly ? Self.teamsExclusions : []) + excludedApps
    }
    private enum DockState { case idle, selected, detached, laptop(String) }
    private var dock: DockState = .idle

    public init(audio: AudioSystem, engine: FanOutEngine, timing: SpeakerTiming = SpeakerTiming(), saved: Speakers? = nil) throws {
        self.audio = audio
        self.engine = engine
        self.timing = timing
        let outputs = audio.outputs().filter { !$0.isAggregate }
        if let saved, !saved.master.isEmpty, !saved.follower.isEmpty, saved.master != saved.follower {
            master = saved.master
            follower = saved.follower
            if !outputs.contains(where: { $0.uid == master }) { dock = .detached }
            return
        }
        let xdr = outputs.filter { $0.name == "Studio Display XDR Speakers" }
        let studio = outputs.filter { $0.name == "Studio Display Speakers" }
        guard xdr.count == 1, studio.count == 1, xdr[0].uid != studio[0].uid else {
            throw AudioSystemError.verification("Connect one Studio Display and one Studio Display XDR before starting.")
        }
        master = xdr[0].uid
        follower = studio[0].uid
    }

    private func applyTiming() {
        let delay = timing.delays(for: [follower, master])
        engine.setDelay(left: delay.left, right: delay.right)
    }

    public func plan() throws -> AggregatePlan {
        try plan(from: audio.outputs())
    }

    private func plan(from outputs: [AudioOutputInfo]) throws -> AggregatePlan {
        guard let left = outputs.first(where: { $0.uid == follower }),
              let right = outputs.first(where: { $0.uid == master }),
              left.name == "Studio Display Speakers", right.name == "Studio Display XDR Speakers",
              [left, right].allSatisfy({ !$0.isAggregate && $0.outputChannels == 8 &&
                  $0.hasVolume && $0.hasMute && StereoPlanner.front(of: $0) == [1, 2] }),
              right.preferredStereo?.0 == 1, right.preferredStereo?.1 == 2 else {
            throw AudioSystemError.verification("Expected eight channels, front pair 1/2 and hardware volume and mute on both displays.")
        }
        return try StereoPlanner.plan(left: left, right: right)
    }

    public func stop() {
        if engine.runningRoute != nil { engine.stop() }
    }

    public func update(refreshDevices: Bool = true) throws -> String {
        do {
            if !refreshDevices, engine.runningRoute != nil, audio.defaultOutputUID() == master {
                return try matchLevels()
            }
            return try refreshRoute()
        } catch {
            stop()
            throw error
        }
    }

    private func refreshRoute() throws -> String {
        let outputs = audio.outputs()
        let present = Set(outputs.map(\.uid))
        let current = audio.defaultOutputUID()
        if !outputs.isEmpty, !present.contains(master), case .selected = dock {
            dock = .detached
        }
        if let current, let device = outputs.first(where: { $0.uid == current }) {
            switch dock {
            case .detached where device.name == "MacBook Pro Speakers" && !device.isAggregate:
                dock = .laptop(current)
            case .detached where current != follower, .selected where current != master:
                dock = .idle
            case .laptop(let uid) where current != uid:
                dock = .idle
            default: break
            }
        }
        let selected = outputs.first { $0.uid == current }?.name ?? "No output"
        guard present.contains(master), present.contains(follower) else {
            stop()
            return "\(selected) · Waiting for both displays"
        }
        if case .laptop(let laptopFallback) = dock, current == laptopFallback {
            _ = try plan(from: outputs)
            dock = .idle
            guard audio.defaultOutputUID() == laptopFallback,
                  let level = audio.volume(uid: master), level.isFinite,
                  let previous = audio.volume(uid: laptopFallback), level <= previous,
                  let muted = audio.isMuted(uid: master),
                  muted || audio.isMuted(uid: laptopFallback) == false else {
                stop()
                return "Select the XDR in Sound to resume. Switching automatically could raise the volume."
            }
            try audio.setDefaultOutput(uid: master)
            guard audio.defaultOutputUID() == master else {
                throw AudioSystemError.verification("The XDR did not become the default output.")
            }
        }
        guard audio.defaultOutputUID() == master else {
            stop()
            return "\(selected) · Stereo paused"
        }
        dock = .selected
        let layout = try plan(from: outputs)
        if engine.runningRoute == nil {
            applyTiming()
            engine.setGain(0)
            try engine.start(plan: layout, source: FanOutSource(.xdr, uid: master, excludedApps: tapExclusions))
        }
        guard audio.defaultOutputUID() == master else {
            stop()
            return "Output changed during setup."
        }
        return try matchLevels()
    }

    private func matchLevels() throws -> String {
        guard let level = audio.volume(uid: master), (0...1).contains(level),
              let muted = audio.isMuted(uid: master) else {
            throw AudioSystemError.verification("Cannot read XDR volume and mute.")
        }
        if muted || level == 0 { engine.setGain(0) }
        let matched = audio.volume(uid: follower).map { abs($0 - level) <= 0.005 } == true
        if !matched || audio.isMuted(uid: follower) != muted {
            try PairSpeakerLevels(audio: audio).reconcile([follower], level: level, muted: muted)
            guard let actual = audio.volume(uid: follower), abs(actual - level) <= 0.02,
                  audio.isMuted(uid: follower) == muted else {
                throw AudioSystemError.verification("Studio Display volume or mute did not match the XDR.")
            }
        }
        engine.setGain(muted || level == 0 ? 0 : 1)
        masterLevel = level
        return muted ? "Stereo · Muted" : "Stereo · Studio Display left, XDR right"
    }
}
