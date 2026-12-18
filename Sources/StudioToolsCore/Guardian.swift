import Foundation

/// One look at the world by the guardian, gathered every poll.
public struct GuardianObservation: Equatable, Sendable {
    /// Uptime clock (stops while asleep), nanoseconds.
    public var uptime: UInt64
    /// Wall clock, seconds. A jump beyond the uptime clock means the Mac slept.
    public var wall: TimeInterval
    /// Some process holds the renderer lock.
    public var rendererAlive: Bool
    public var heartbeat: HeartbeatPage.Snapshot?
    /// The default output is a StudioTools output (the native device or the pair aggregate).
    public var appOwnedSelected: Bool
    /// The user turned stereo playback on.
    public var optedIn: Bool
    /// Background playback is paused after repeated crashes.
    public var tripped: Bool
    /// Some StudioTools process (renderer or menu app) is playing the pair.
    public var engineHeld: Bool

    public init(uptime: UInt64, wall: TimeInterval, rendererAlive: Bool, heartbeat: HeartbeatPage.Snapshot?, appOwnedSelected: Bool, optedIn: Bool, tripped: Bool, engineHeld: Bool) {
        self.uptime = uptime
        self.wall = wall
        self.rendererAlive = rendererAlive
        self.heartbeat = heartbeat
        self.appOwnedSelected = appOwnedSelected
        self.optedIn = optedIn
        self.tripped = tripped
        self.engineHeld = engineHeld
    }
}

public enum GuardianAction: Equatable, Sendable {
    case none
    /// Switch to a physical output now.
    case fallback(reason: String)
    /// Switch, then stop the hung renderer so launchd starts a fresh one.
    case fallbackAndStop(pid: Int32, reason: String)
}

/// Decides when the selected StudioTools output has become a silent sink and the
/// guardian must switch to real speakers. Pure: all time and state come in through
/// `GuardianObservation`, so tests drive it directly.
///
/// It only acts while a StudioTools output is selected and stereo playback is on.
/// Anything else, including headphones or another output the user picked, is left
/// alone. Quiet audio never triggers it: the audio callback keeps running during
/// silence, and only missing callbacks or a frozen main thread count.
public struct GuardianPolicy: Sendable {
    public struct Limits: Sendable {
        /// Renderer missing this long after the guardian starts before it counts as dead.
        public var startupGrace: TimeInterval = 10
        /// Polls in a row the renderer must be missing (a restart is not a crash).
        public var deadPolls = 2
        /// Main thread silent this long while awake: hung.
        public var hang: TimeInterval = 2
        /// No audio callback this long while playing: I/O stalled.
        public var ioStall: TimeInterval = 1.5
        /// After waking from sleep, give everything this long to settle.
        public var wakeGrace: TimeInterval = 5
        /// A clean exit with nothing playing for this long (service stopped outside the app).
        public var cleanExitWait: TimeInterval = 20
        /// Wait this long before trying again after a fallback that didn't take.
        public var retry: TimeInterval = 5
        public init() {}
    }

    public var limits: Limits
    private var started: UInt64?
    private var lastWall: TimeInterval?
    private var lastUptime: UInt64?
    private var wokeAt: UInt64?
    private var missingPolls = 0
    private var idleSince: UInt64?
    private var lastAttempt: UInt64?
    /// Fallbacks in a row that found no safe output; each doubles the wait (max 60 s).
    public private(set) var failedFallbacks = 0
    private var retryWait: UInt64 { ns(min(limits.retry * pow(2, Double(failedFallbacks)), 60)) }

    public mutating func noteFallback(succeeded: Bool) {
        failedFallbacks = succeeded ? 0 : min(failedFallbacks + 1, 8)
    }
    private var lastStop: UInt64?

    public init(limits: Limits = Limits()) { self.limits = limits }

    private func ns(_ s: TimeInterval) -> UInt64 { UInt64(s * 1e9) }

    public mutating func evaluate(_ o: GuardianObservation) -> GuardianAction {
        if started == nil { started = o.uptime }
        defer { lastWall = o.wall; lastUptime = o.uptime }
        // The wall clock ran ahead of the uptime clock: the Mac was asleep.
        if let lw = lastWall, let lu = lastUptime, o.uptime >= lu {
            let slept = (o.wall - lw) - Double(o.uptime - lu) / 1e9
            if slept > 1 { wokeAt = o.uptime }
        }

        if let w = wokeAt, o.uptime - w < ns(limits.wakeGrace) { return .none }
        // A frozen renderer is restarted whatever is selected (launchd starts a fresh
        // one); the fallback inside re-checks that a StudioTools output is selected.
        if o.rendererAlive, let hb = o.heartbeat, let pid = hung(hb, o) {
            if let s = lastStop, o.uptime - s < ns(limits.retry) { return .none }
            lastStop = o.uptime
            lastAttempt = o.uptime
            return .fallbackAndStop(pid: pid, reason: "The StudioTools renderer stopped responding.")
        }
        guard o.appOwnedSelected, o.optedIn else {
            missingPolls = 0
            idleSince = nil
            return .none
        }
        if let a = lastAttempt, o.uptime - a < retryWait { return .none }

        var action = decide(o)
        if action == .none { action = abandoned(o) }
        if action != .none { lastAttempt = o.uptime; idleSince = nil }
        return action
    }

    private func hung(_ hb: HeartbeatPage.Snapshot, _ o: GuardianObservation) -> Int32? {
        guard !hb.flags.contains(.sleeping), !hb.flags.contains(.cleanExit), hb.busyUntil <= o.uptime,
              o.uptime > hb.mainBeat, o.uptime - hb.mainBeat > ns(limits.hang) else { return nil }
        return hb.pid
    }

    private mutating func decide(_ o: GuardianObservation) -> GuardianAction {
        if o.tripped, !o.engineHeld {
            return .fallback(reason: "Background playback paused after repeated crashes.")
        }
        guard o.rendererAlive else {
            missingPolls += 1
            // Someone else (the menu app with background playback off) is playing.
            if o.engineHeld { missingPolls = 0; return .none }
            let clean = o.heartbeat?.flags.contains(.cleanExit) ?? false
            if clean {
                if idleSince == nil { idleSince = o.uptime }
                return .none
            }
            idleSince = nil
            guard missingPolls >= limits.deadPolls, o.uptime - (started ?? o.uptime) >= ns(limits.startupGrace) || o.heartbeat != nil else {
                return .none
            }
            return .fallback(reason: "The StudioTools renderer stopped unexpectedly.")
        }
        missingPolls = 0
        guard let hb = o.heartbeat else { return .none }

        if hb.flags.contains(.cleanExit) || (!hb.flags.contains(.expectingIO) && !o.engineHeld) {
            // Alive but not playing (pair waiting, stopping or nothing to play).
            if idleSince == nil { idleSince = o.uptime }
        } else {
            idleSince = nil
        }
        if hb.flags.contains(.sleeping) || hb.busyUntil > o.uptime { return .none }
        // Callbacks and the main thread both stopped: wait for the hang rule above
        // rather than calling a frozen process a device stall.
        if o.uptime > hb.mainBeat, o.uptime - hb.mainBeat > ns(limits.ioStall) { return .none }
        if hb.flags.contains(.expectingIO), o.uptime > hb.ioBeat, o.uptime - hb.ioBeat > ns(limits.ioStall) {
            return .fallback(reason: "Audio stopped reaching the screens.")
        }
        return .none
    }

    /// Nothing has played the selected StudioTools output for a long time (for
    /// example the service was stopped outside StudioTools). A normal restart, a clean
    /// exit followed by a new renderer within seconds, never gets this far.
    private func abandoned(_ o: GuardianObservation) -> GuardianAction {
        guard !o.engineHeld, o.heartbeat.map({ !$0.flags.contains(.sleeping) }) ?? true, let since = idleSince,
              o.uptime - since > ns(limits.cleanExitWait) else { return .none }
        return .fallback(reason: "Nothing has played the StudioTools output for \(Int(limits.cleanExitWait)) seconds.")
    }
}

/// What the guardian changed when it switched outputs, so the renderer can undo the
/// level change when the user goes back to StudioTools Stereo.
public struct FallbackRecord: Codable, Equatable, Sendable {
    public var from: String
    public var target: String
    public var reason: String
    public var date: Date
    public var originalVolume: Double?
    public var originalMuted: Bool?
    public var appliedVolume: Double?
    public var appliedMuted: Bool?

    public static func read(_ url: URL) -> FallbackRecord? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? ServiceStatus.decoder.decode(FallbackRecord.self, from: d)
    }

    public func write(_ url: URL) throws { try writePrivateFile(try ServiceStatus.encoder.encode(self), to: url) }
}

/// Moves playback from a StudioTools output that has gone silent to real speakers,
/// at no more than the level the user was hearing.
public struct FallbackPlanner {
    public let audio: AudioSystem
    public init(audio: AudioSystem) { self.audio = audio }

    public static func isAppOwned(_ uid: String?) -> Bool { uid == NativeOutput.uid || uid == AggregatePlan.uid }

    /// Candidates in order: left speakers, right speakers, the output used before the
    /// pair (or the previous output first, for the menu app's own recovery). Never a
    /// StudioTools output or any aggregate.
    public func targets(_ prefs: Preferences, previousFirst: Bool = false) -> [AudioOutputInfo] {
        let outputs = audio.outputs()
        var seen = Set<String>()
        let order = previousFirst ? [prefs.previousOutputUID, prefs.left.speakerUID, prefs.right.speakerUID]
                                  : [prefs.left.speakerUID, prefs.right.speakerUID, prefs.previousOutputUID]
        return order.compactMap { uid in
            guard let uid, !Self.isAppOwned(uid), seen.insert(uid).inserted,
                  let o = outputs.first(where: { $0.uid == uid }), !o.isAggregate else { return nil }
            return o
        }
    }

    /// How a target must be set before it can be selected.
    public enum Level: Equatable, Sendable {
        /// Already no louder than what was heard; leave it.
        case unchanged
        /// Lower the volume to this (verified).
        case volume(Double)
        /// What was heard can't be matched (unknown or zero gain, muted source, or a
        /// device without volume control): only a verified mute is safe.
        case mute
    }

    /// Level for `target` so it's no louder than the StudioTools output was.
    /// Once the screens follow StudioTools Stereo's volume (`screensFollowVolume`), the
    /// screens played at that volume, so the target is set no higher than it. Before
    /// that, StudioTools Stereo scaled audio by volume² on top of the screens' own
    /// level, so that level times volume² is what was heard. The pair aggregate plays
    /// through the screens at their own level, so they're unchanged; anything else
    /// after the aggregate has no known match. Unknown means silent, never a guess.
    public func level(for target: AudioOutputInfo, from source: String, pairSpeakers: Set<String>, screensFollowVolume: Bool = false) -> Level {
        if audio.isMuted(uid: source) == true { return .mute }
        if source == AggregatePlan.uid {
            return pairSpeakers.contains(target.uid) ? .unchanged : .mute
        }
        guard target.hasVolume, let current = audio.volume(uid: target.uid),
              let v = audio.volume(uid: source), v > 0.001 else { return .mute }
        let heard = screensFollowVolume ? min(current, v) : current * v * v
        return heard < current - 0.0005 ? .volume(heard) : .unchanged
    }

    public enum Outcome: Equatable {
        /// The user already picked another output; nothing changed.
        case notNeeded
        case switched(FallbackRecord)
        case failed(String)
    }

    /// Re-checks that a StudioTools output is still selected, sets the target's level
    /// first (verified), then switches and verifies. A target whose safe level can't be
    /// set (no mute control, or a write that didn't take) is skipped. If none is safe,
    /// nothing is switched: a silent StudioTools output is better than a loud surprise.
    public func perform(_ prefs: Preferences, reason: String, previousFirst: Bool = false, now: Date = Date()) -> Outcome {
        guard let source = audio.defaultOutputUID(), Self.isAppOwned(source) else { return .notNeeded }
        let pairSpeakers = Set([prefs.left.speakerUID, prefs.right.speakerUID].compactMap { $0 })
        var errors: [String] = []
        for target in targets(prefs, previousFirst: previousFirst) {
            // The user may change outputs at any moment; never override their choice.
            guard audio.defaultOutputUID() == source else { return .notNeeded }
            let level = level(for: target, from: source, pairSpeakers: pairSpeakers, screensFollowVolume: prefs.screensFollowVolume)
            var record = FallbackRecord(from: source, target: target.uid, reason: reason, date: now,
                                        originalVolume: audio.volume(uid: target.uid), originalMuted: audio.isMuted(uid: target.uid))
            do {
                switch level {
                case .unchanged:
                    break
                case .mute:
                    guard target.hasMute else { throw AudioSystemError.verification("\(target.name) can't be muted, and its safe level isn't known.") }
                    if record.originalMuted != true {
                        try audio.setMuted(true, uid: target.uid)
                        record.appliedMuted = true
                    }
                    guard audio.isMuted(uid: target.uid) == true else { throw AudioSystemError.verification("\(target.name) didn't mute.") }
                case .volume(let v):
                    try audio.setVolume(v, uid: target.uid)
                    record.appliedVolume = v
                    guard let back = audio.volume(uid: target.uid), back <= v + 0.02 else {
                        throw AudioSystemError.verification("\(target.name) volume didn't take.")
                    }
                    record.appliedVolume = back
                }
                guard audio.defaultOutputUID() == source else { throw Superseded() }
                try audio.setDefaultOutput(uid: target.uid)
                let now = audio.defaultOutputUID()
                if now == target.uid { return .switched(record) }
                // Something else changed the output during the switch (most likely the
                // user). Trying another speaker could override their choice, so stop.
                undo(record)
                if now != source { return .notNeeded }
                return .failed("\(target.name): output changed back during the switch; left as chosen.")
            } catch is Superseded {
                undo(record)
                return .notNeeded
            } catch {
                errors.append("\(target.name): \(error)")
                undo(record)
            }
        }
        if errors.isEmpty { return .failed("No connected speakers to switch to.") }
        return .failed("No speakers could be switched to safely. " + errors.joined(separator: " "))
    }

    private struct Superseded: Error {}

    /// Didn't switch: put this output's level back as it was.
    private func undo(_ record: FallbackRecord) {
        if record.appliedVolume != nil, let original = record.originalVolume { try? audio.setVolume(original, uid: record.target) }
        if record.appliedMuted == true, record.originalMuted == false { try? audio.setMuted(false, uid: record.target) }
    }

    /// When StudioTools Stereo is playing again, undo the level change the guardian
    /// made, but only if the user hasn't changed that output since. Outputs in
    /// `following` (the pair's own speakers, which now follow the one volume) are
    /// never restored: their saved level and mute are obsolete.
    public func restore(_ record: FallbackRecord, following: Set<String> = []) throws {
        guard !following.contains(record.target) else { return }
        if let applied = record.appliedVolume, let original = record.originalVolume,
           let now = audio.volume(uid: record.target), abs(now - applied) < 0.02 {
            try audio.setVolume(original, uid: record.target)
        }
        if record.appliedMuted == true, record.originalMuted == false, audio.isMuted(uid: record.target) == true {
            try audio.setMuted(false, uid: record.target)
        }
    }
}
