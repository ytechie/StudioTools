import Foundation

public enum AudioSystemError: Error, CustomStringConvertible {
    case status(String, Int32)
    case deviceMissing(String)
    case timeout(String)
    /// A write reported success but the readback doesn't match.
    case verification(String)

    public var description: String {
        switch self {
        case .verification(let what): return what
        case .status(let what, let code): return "\(what) failed (\(code))."
        case .deviceMissing(let uid): return "Audio device \(uid) is not connected."
        case .timeout(let what): return "Timed out waiting for \(what)."
        }
    }
}

/// Platform boundary for Core Audio. The real implementation lives in the app;
/// tests use `FakeAudioSystem`.
public protocol AudioSystem: AnyObject {
    func outputs() -> [AudioOutputInfo]
    func defaultOutputUID() -> String?
    func setDefaultOutput(uid: String) throws

    func volume(uid: String) -> Double?
    func setVolume(_ value: Double, uid: String) throws
    func isMuted(uid: String) -> Bool?
    func setMuted(_ muted: Bool, uid: String) throws

    func aggregateExists(uid: String) -> Bool
    /// Current composition of an aggregate: subdevice UIDs in channel order.
    func aggregateSubdevices(uid: String) -> [String]?
    func createAggregate(_ plan: AggregatePlan) throws
    func destroyAggregate(uid: String) throws
    func stereoChannels(uid: String) -> (Int, Int)?
    func setStereoChannels(_ channels: (Int, Int), uid: String) throws

    /// The device's own conversion of its volume scalar to decibels and back
    /// (read-only). Nil when the device doesn't publish one.
    func volumeDecibels(scalar: Double, uid: String) -> Double?
    func volumeScalar(decibels: Double, uid: String) -> Double?
}

public extension AudioSystem {
    func volumeDecibels(scalar: Double, uid: String) -> Double? { nil }
    func volumeScalar(decibels: Double, uid: String) -> Double? { nil }
}

/// The StudioTools Stereo virtual output (StudioToolsAudio.driver). When it's
/// installed, apps play into it and macOS volume, mute, Control Center and the
/// volume keys work natively; StudioTools reads it and fans it out.
public enum NativeOutput {
    public static let uid = "local.StudioTools.VirtualOutput"
    public static let name = "StudioTools Stereo"
}

public enum StereoPairState: Equatable, Sendable {
    case unassigned
    case speakersMissing
    case off
    /// The pair is set up but another output (e.g. headphones) is selected.
    case standby
    case active

    public var summary: String {
        switch self {
        case .unassigned: return "Choose left and right speakers"
        case .speakersMissing: return "Speakers not connected"
        case .off: return "Off"
        case .standby: return "Ready, another output is selected"
        case .active: return "Playing through both screens"
        }
    }
}

/// Owns the StudioTools aggregate and nothing else. Any other aggregate,
/// including user-made ones, is never modified. With the native output installed
/// the pair is that device plus the recorded speaker route; no aggregate is built.
public final class StereoPairController {
    public let audio: AudioSystem
    public init(audio: AudioSystem) { self.audio = audio }

    public var nativeInstalled: Bool { audio.outputs().contains { $0.uid == NativeOutput.uid } }

    /// Where the selected output feeds the fan-out from, nil when neither StudioTools output is selected.
    public var selectedSource: FanOutSource.Kind? {
        Self.source(for: audio.defaultOutputUID())
    }

    private static func source(for uid: String?) -> FanOutSource.Kind? {
        switch uid {
        case NativeOutput.uid: return .native
        case AggregatePlan.uid: return .pairAggregate
        default: return nil
        }
    }

    /// The pair plays through the native output (when it's selected, or when it's
    /// installed and no older pair aggregate is left).
    public var usesNative: Bool {
        if let source = selectedSource { return source == .native }
        return nativeInstalled && !audio.aggregateExists(uid: AggregatePlan.uid)
    }

    public func speakers(_ prefs: Preferences) -> (AudioOutputInfo, AudioOutputInfo)? {
        Self.speakers(prefs, in: audio.outputs())
    }

    private static func speakers(_ prefs: Preferences, in outs: [AudioOutputInfo]) -> (AudioOutputInfo, AudioOutputInfo)? {
        guard let l = prefs.left.speakerUID.flatMap({ u in outs.first { $0.uid == u } }),
              let r = prefs.right.speakerUID.flatMap({ u in outs.first { $0.uid == u } }) else { return nil }
        return (l, r)
    }

    public func plan(_ prefs: Preferences) throws -> AggregatePlan? {
        guard let (l, r) = speakers(prefs) else { return nil }
        return try StereoPlanner.plan(left: l, right: r)
    }

    /// Plan of the route the aggregate was built with (never pending edits), or nil
    /// when the aggregate or one of its speakers is missing.
    public func appliedPlan(_ prefs: Preferences) -> AggregatePlan? {
        snapshot(prefs).appliedPlan
    }

    public func state(_ prefs: Preferences) -> StereoPairState {
        snapshot(prefs).state
    }

    /// The route the aggregate is actually using: the recorded applied route,
    /// or a live readback when none was recorded.
    public func liveRoute(_ prefs: Preferences) -> AppliedRoute? {
        guard audio.aggregateExists(uid: AggregatePlan.uid) else {
            return nativeInstalled ? prefs.appliedRoute : nil
        }
        return aggregateRoute(prefs)
    }

    private func aggregateRoute(_ prefs: Preferences) -> AppliedRoute? {
        guard let subs = audio.aggregateSubdevices(uid: AggregatePlan.uid) else { return nil }
        if let applied = prefs.appliedRoute, applied.subdevices == subs { return applied }
        let stereo = audio.stereoChannels(uid: AggregatePlan.uid).map { [$0.0, $0.1] } ?? []
        return AppliedRoute(subdevices: subs, stereo: stereo)
    }

    /// Differences between the edited setup and the route the aggregate is using.
    /// Empty when nothing is pending or the aggregate doesn't exist.
    public func pendingChanges(_ prefs: Preferences) -> [String] {
        snapshot(prefs).pendingChanges
    }

    /// Device topology for one refresh. Volume and mute are always read live.
    struct Snapshot {
        let outputs: [AudioOutputInfo]
        let defaultUID: String?
        let source: FanOutSource.Kind?
        let nativeInstalled: Bool
        let usesNative: Bool
        let liveRoute: AppliedRoute?
        let state: StereoPairState
        let pendingChanges: [String]

        var appliedPlan: AggregatePlan? {
            guard let live = liveRoute, live.subdevices.count == 2,
                  let l = outputs.first(where: { $0.uid == live.subdevices[0] }),
                  let r = outputs.first(where: { $0.uid == live.subdevices[1] }) else { return nil }
            return try? StereoPlanner.plan(left: l, right: r)
        }
    }

    func snapshot(_ prefs: Preferences, outputs: [AudioOutputInfo]? = nil) -> Snapshot {
        let devices = outputs ?? audio.outputs()
        let uid = audio.defaultOutputUID()
        let source = Self.source(for: uid)
        let native = devices.contains { $0.uid == NativeOutput.uid }
        let aggregate = audio.aggregateExists(uid: AggregatePlan.uid)
        let route = aggregate ? aggregateRoute(prefs) : (native ? prefs.appliedRoute : nil)
        let speakers = Self.speakers(prefs, in: devices)
        let state: StereoPairState
        if prefs.left.speakerUID == nil || prefs.right.speakerUID == nil { state = .unassigned }
        else if source != nil { state = .active }
        else if speakers == nil { state = .speakersMissing }
        else if aggregate || (native && prefs.appliedRoute != nil) { state = .standby }
        else { state = .off }
        return Snapshot(outputs: devices, defaultUID: uid, source: source, nativeInstalled: native,
                        usesNative: source.map { $0 == .native } ?? (native && !aggregate),
                        liveRoute: route, state: state, pendingChanges: Self.changes(route, speakers))
    }

    private static func changes(_ route: AppliedRoute?, _ speakers: (AudioOutputInfo, AudioOutputInfo)?) -> [String] {
        guard let live = route, let (left, right) = speakers,
              let plan = try? StereoPlanner.plan(left: left, right: right) else { return [] }
        var changes: [String] = []
        let wanted = plan.subdevices.map(\.uid)
        if live.subdevices != wanted {
            changes.append(live.subdevices == wanted.reversed() ? "Left and right speakers are swapped" : "Different speakers are chosen")
        }
        let stereo = [plan.stereoChannels.left, plan.stereoChannels.right]
        if live.stereo != stereo {
            changes.append("Stereo moves from channels \(live.stereo.map(String.init).joined(separator: ",")) to \(stereo.map(String.init).joined(separator: ","))")
        }
        return changes
    }

    /// Explicit user action: build (or rebuild) the aggregate, verify it, and select it.
    /// Returns preferences updated with the applied route and the output to restore later.
    public func enable(_ prefs: Preferences) throws -> Preferences {
        nativeInstalled ? try enableNative(prefs) : try build(prefs, select: true)
    }

    /// Selects the native output, verifies it, then removes any older pair aggregate.
    private func enableNative(_ prefs: Preferences) throws -> Preferences {
        guard let plan = try plan(prefs) else { throw AudioSystemError.deviceMissing(prefs.left.speakerUID ?? prefs.right.speakerUID ?? "speakers") }
        var updated = prefs
        let current = audio.defaultOutputUID()
        if let current, current != NativeOutput.uid, current != AggregatePlan.uid { updated.previousOutputUID = current }
        if current != NativeOutput.uid {
            try audio.setDefaultOutput(uid: NativeOutput.uid)
            guard audio.defaultOutputUID() == NativeOutput.uid else {
                throw AudioSystemError.verification("macOS didn't switch output to \(NativeOutput.name).")
            }
        }
        if audio.aggregateExists(uid: AggregatePlan.uid) {
            do {
                try audio.destroyAggregate(uid: AggregatePlan.uid)
            } catch {
                var text = "Couldn't remove the older stereo pair device: \(error)."
                if let back = updated.previousOutputUID {
                    do { try audio.setDefaultOutput(uid: back); text += " Sound plays through \(back) again." } catch let e { text += " Switching back to \(back) also failed: \(e)" }
                }
                throw AudioSystemError.verification(text)
            }
        }
        updated.appliedRoute = AppliedRoute(subdevices: plan.subdevices.map(\.uid), stereo: [plan.stereoChannels.left, plan.stereoChannels.right])
        return updated
    }

    /// Explicit user action: make the existing aggregate match the edited setup.
    /// Keeps the selected output as it was (re-selects the pair only if it was selected).
    public func apply(_ prefs: Preferences) throws -> Preferences {
        if nativeInstalled, !audio.aggregateExists(uid: AggregatePlan.uid) {
            // Native: the route is just which speakers get which side; nothing to rebuild.
            guard prefs.appliedRoute != nil else { return prefs }
            guard let plan = try plan(prefs) else { throw AudioSystemError.deviceMissing(prefs.left.speakerUID ?? prefs.right.speakerUID ?? "speakers") }
            var updated = prefs
            updated.appliedRoute = AppliedRoute(subdevices: plan.subdevices.map(\.uid), stereo: [plan.stereoChannels.left, plan.stereoChannels.right])
            return updated
        }
        guard audio.aggregateExists(uid: AggregatePlan.uid) else { return prefs }
        return try build(prefs, select: audio.defaultOutputUID() == AggregatePlan.uid)
    }

    private func build(_ prefs: Preferences, select: Bool) throws -> Preferences {
        guard let plan = try plan(prefs) else { throw AudioSystemError.deviceMissing(prefs.left.speakerUID ?? prefs.right.speakerUID ?? "speakers") }
        var updated = prefs
        let current = audio.defaultOutputUID()
        if select, let current, current != AggregatePlan.uid { updated.previousOutputUID = current }
        let wasSelected = current == AggregatePlan.uid

        var created = false
        if audio.aggregateExists(uid: AggregatePlan.uid),
           audio.aggregateSubdevices(uid: AggregatePlan.uid) != plan.subdevices.map(\.uid) {
            try audio.destroyAggregate(uid: AggregatePlan.uid)
            updated.appliedRoute = nil
        }
        do {
            if !audio.aggregateExists(uid: AggregatePlan.uid) {
                try audio.createAggregate(plan)
                created = true
            }
            try verifyComposition(plan)
            try audio.setStereoChannels(plan.stereoChannels, uid: AggregatePlan.uid)
            try verifyStereo(plan)
            if select && audio.defaultOutputUID() != AggregatePlan.uid {
                try audio.setDefaultOutput(uid: AggregatePlan.uid)
                guard audio.defaultOutputUID() == AggregatePlan.uid else {
                    throw AudioSystemError.verification("macOS didn't switch output to the stereo pair.")
                }
            }
        } catch {
            var text = "\(error)"
            if created && audio.defaultOutputUID() != AggregatePlan.uid && audio.aggregateExists(uid: AggregatePlan.uid) {
                do {
                    try audio.destroyAggregate(uid: AggregatePlan.uid)
                    text += " The partly built pair was removed."
                } catch let cleanup {
                    text += " The partly built pair couldn't be removed: \(cleanup)"
                }
            }
            if wasSelected && audio.defaultOutputUID() != AggregatePlan.uid {
                text += " Sound now plays through \(audio.defaultOutputUID() ?? "no output")."
            }
            throw text == "\(error)" ? error : AudioSystemError.verification(text)
        }
        updated.appliedRoute = AppliedRoute(subdevices: plan.subdevices.map(\.uid), stereo: [plan.stereoChannels.left, plan.stereoChannels.right])
        return updated
    }

    private func verifyComposition(_ plan: AggregatePlan) throws {
        let subs = audio.aggregateSubdevices(uid: AggregatePlan.uid)
        guard subs == plan.subdevices.map(\.uid) else {
            throw AudioSystemError.verification("The stereo pair's speakers are in the wrong order (\(subs ?? [])).")
        }
        let channels = audio.outputs().first { $0.uid == AggregatePlan.uid }?.outputChannels ?? 0
        guard channels == plan.totalOutputChannels else {
            throw AudioSystemError.verification("The stereo pair has \(channels) channels; expected \(plan.totalOutputChannels).")
        }
    }

    private func verifyStereo(_ plan: AggregatePlan) throws {
        let s = audio.stereoChannels(uid: AggregatePlan.uid)
        guard s?.0 == plan.stereoChannels.left, s?.1 == plan.stereoChannels.right else {
            throw AudioSystemError.verification("Stereo channels read back as \(s.map { "\($0.0),\($0.1)" } ?? "none"), expected \(plan.stereoChannels.left),\(plan.stereoChannels.right).")
        }
    }

    /// Explicit user action: remove the aggregate. If a StudioTools output was
    /// selected, switch back to the previous output (or the left speakers).
    /// The native output itself stays installed.
    public func disable(_ prefs: Preferences) throws -> Preferences {
        var updated = prefs
        if selectedSource != nil, let fallback = fallbackOutput(prefs) {
            try switchOutput(to: fallback)
        }
        if audio.aggregateExists(uid: AggregatePlan.uid) {
            try audio.destroyAggregate(uid: AggregatePlan.uid)
        }
        updated.previousOutputUID = nil
        updated.appliedRoute = nil
        return updated
    }

    /// The output to go back to: the one in use before the pair, else either speaker.
    /// Never a StudioTools output.
    public func fallbackOutput(_ prefs: Preferences) -> String? {
        let available = Set(audio.outputs().map(\.uid))
        return [prefs.previousOutputUID, prefs.left.speakerUID, prefs.right.speakerUID]
            .compactMap { $0 }
            .first { $0 != AggregatePlan.uid && $0 != NativeOutput.uid && available.contains($0) }
    }

    /// Selects `uid` and verifies macOS reports it.
    public func switchOutput(to uid: String) throws {
        try audio.setDefaultOutput(uid: uid)
        guard audio.defaultOutputUID() == uid else {
            throw AudioSystemError.verification("macOS didn't switch output back to \(uid).")
        }
    }

    /// After device changes or wake: if Core Audio reset our aggregate's stereo
    /// mapping, restore the *applied* mapping (never pending edits) and verify it.
    /// Never changes the selected output. Returns true when it wrote.
    @discardableResult
    public func reconcile(_ prefs: Preferences) throws -> Bool {
        guard let applied = prefs.appliedRoute, applied.stereo.count == 2,
              audio.aggregateExists(uid: AggregatePlan.uid),
              audio.aggregateSubdevices(uid: AggregatePlan.uid) == applied.subdevices,
              let current = audio.stereoChannels(uid: AggregatePlan.uid),
              [current.0, current.1] != applied.stereo else { return false }
        try audio.setStereoChannels((applied.stereo[0], applied.stereo[1]), uid: AggregatePlan.uid)
        let back = audio.stereoChannels(uid: AggregatePlan.uid)
        guard back.map({ [$0.0, $0.1] }) == applied.stereo else {
            throw AudioSystemError.verification("Couldn't restore the stereo mapping (reads back \(back.map { "\($0.0),\($0.1)" } ?? "none")).")
        }
        return true
    }
}

/// A shared write that reached some speakers but not others.
public struct PartialWriteError: Error, CustomStringConvertible {
    public var action: String
    public var succeeded: [String]
    public var failed: [String: String]

    public var description: String {
        let f = failed.keys.sorted().joined(separator: ", ")
        return succeeded.isEmpty ? "\(action) failed on \(f)." : "\(action) only partly worked: failed on \(f), applied on \(succeeded.joined(separator: ", "))."
    }
}

/// While the pair plays through StudioTools Stereo, StudioTools Stereo's volume and
/// mute are mirrored onto both screens' own speakers, so one control (menu, Control
/// Center, volume keys) moves both screens together over their full range, and the
/// renderer plays at unity. Attenuation is applied once, by the screens.
public struct PairSpeakerLevels {
    public let audio: AudioSystem
    public init(audio: AudioSystem) { self.audio = audio }

    /// Master volume that keeps today's loudness when switching from the older scheme
    /// (screens at their own level, the renderer scaling by volume²): for each screen
    /// that was audible, the screen level that sounds like level × volume², using the
    /// screen's own dB curve; the quietest of those, so no screen gets louder. Without
    /// a dB curve it uses level × volume², which is no louder for any taper that's at
    /// least linear in amplitude. If no screen was audible, every screen counts.
    public func migratedMaster(_ uids: [String], nativeLevel v: Double) -> Double {
        let v = min(max(v, 0), 1)
        guard v > 0 else { return 0 }
        let audible = uids.filter { audio.isMuted(uid: $0) != true && (audio.volume(uid: $0) ?? 0) > 0 }
        let candidates = (audible.isEmpty ? uids : audible).compactMap { uid -> Double? in
            guard let h = audio.volume(uid: uid) else { return nil }
            let simple = h * v * v
            guard let db = audio.volumeDecibels(scalar: h, uid: uid),
                  let s = audio.volumeScalar(decibels: db + 40 * log10(v), uid: uid),
                  let check = audio.volumeDecibels(scalar: s, uid: uid),
                  check <= db + 40 * log10(v) + 0.1 else { return simple }
            return s
        }
        return min(max(candidates.min() ?? 0, 0), 1)
    }

    /// Brings every speaker to `level` and `muted`, writing only what differs and
    /// verifying each write. Muting happens before a level change and unmuting after,
    /// so a stale muted screen never sounds at an old level. Every speaker is tried;
    /// failures are reported together. Returns true when anything was written.
    @discardableResult
    public func reconcile(_ uids: [String], level: Double, muted: Bool) throws -> Bool {
        let level = min(max(level, 0), 1)
        var wrote = false, ok: [String] = [], failed: [String: String] = [:]
        for uid in uids {
            do {
                let hasMute = audio.isMuted(uid: uid) != nil
                guard hasMute || audio.volume(uid: uid) != nil else { throw AudioSystemError.deviceMissing(uid) }
                if muted, hasMute, audio.isMuted(uid: uid) != true {
                    try audio.setMuted(true, uid: uid)
                    wrote = true
                }
                if let v = audio.volume(uid: uid), abs(v - level) > 0.005 {
                    try audio.setVolume(level, uid: uid)
                    wrote = true
                    guard let back = audio.volume(uid: uid), abs(back - level) <= 0.02 else {
                        throw AudioSystemError.verification("\(uid) volume didn't take.")
                    }
                }
                if !muted, hasMute, audio.isMuted(uid: uid) != false {
                    try audio.setMuted(false, uid: uid)
                    wrote = true
                }
                if hasMute, audio.isMuted(uid: uid) != muted {
                    throw AudioSystemError.verification("\(uid) didn't \(muted ? "mute" : "unmute").")
                }
                ok.append(uid)
            } catch {
                failed[uid] = "\(error)"
            }
        }
        if !failed.isEmpty { throw PartialWriteError(action: "Matching the screens' speakers", succeeded: ok, failed: failed) }
        return wrote
    }
}

/// One volume and mute for both screens' speakers.
public final class SharedVolume {
    public static let keyStep = 1.0 / 16.0
    public let audio: AudioSystem
    public init(audio: AudioSystem) { self.audio = audio }

    public struct Reading: Equatable, Sendable {
        public var level: Double
        public var muted: Bool
        /// True when the two speakers report different levels or mute states.
        public var differs: Bool
    }

    public func read(_ uids: [String]) -> Reading? {
        let levels = uids.compactMap { audio.volume(uid: $0) }
        guard levels.count == uids.count, !levels.isEmpty else { return nil }
        let mutes = uids.map { audio.isMuted(uid: $0) ?? false }
        let differs = (levels.max()! - levels.min()!) > 0.01 || Set(mutes).count > 1
        return Reading(level: levels.reduce(0, +) / Double(levels.count), muted: mutes.allSatisfy { $0 }, differs: differs)
    }

    /// Writes every speaker even if one fails, then reports exactly which failed.
    public func set(_ level: Double, uids: [String]) throws {
        let v = min(max(level, 0), 1)
        try each("Changing volume", uids) { try audio.setVolume(v, uid: $0) }
    }

    public func setMuted(_ muted: Bool, uids: [String]) throws {
        try each(muted ? "Muting" : "Unmuting", uids) { try audio.setMuted(muted, uid: $0) }
    }

    private func each(_ action: String, _ uids: [String], _ write: (String) throws -> Void) throws {
        var ok: [String] = [], failed: [String: String] = [:]
        for uid in uids {
            do { try write(uid); ok.append(uid) } catch { failed[uid] = "\(error)" }
        }
        if !failed.isEmpty { throw PartialWriteError(action: action, succeeded: ok, failed: failed) }
    }

    public enum Key: Sendable { case up, down, mute }

    public enum KeyResult {
        /// Pair isn't the selected output: let macOS handle the key normally.
        case passThrough
        case handled
        /// Pair is selected so the key was consumed, but a write failed.
        case failed(Error)
    }

    /// Handles a volume key only while the StudioTools pair is the selected output.
    /// In that case the key is always consumed: passing it on would target the
    /// aggregate (which has no volume of its own), never another output.
    public func handle(_ key: Key, uids: [String]) -> KeyResult {
        guard audio.defaultOutputUID() == AggregatePlan.uid else { return .passThrough }
        guard uids.count == 2, let r = read(uids) else {
            return .failed(AudioSystemError.deviceMissing(uids.first { audio.volume(uid: $0) == nil } ?? "speakers"))
        }
        var errors: [String] = []
        switch key {
        case .mute:
            do { try setMuted(!r.muted, uids: uids) } catch { errors.append("\(error)") }
        case .up, .down:
            let step = key == .up ? Self.keyStep : -Self.keyStep
            let next = (r.level / Self.keyStep).rounded() * Self.keyStep + step
            if r.muted || r.differs {
                let anyMuted = uids.contains { audio.isMuted(uid: $0) == true }
                if anyMuted { do { try setMuted(false, uids: uids) } catch { errors.append("\(error)") } }
            }
            do { try set(next, uids: uids) } catch { errors.append("\(error)") }
        }
        return errors.isEmpty ? .handled : .failed(AudioSystemError.verification(errors.joined(separator: " ")))
    }
}
