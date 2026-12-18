import Foundation

/// launchd registration of one background agent (mirrors SMAppService.Status).
public enum AgentRegistration: Equatable, Sendable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

/// Who plays the pair: the background renderer or the menu app itself.
///
/// Registration is only intent. The renderer owns playback only while it is enabled
/// and answering (or still within its startup grace). In every other case (approval
/// pending or revoked, an agent missing, the renderer not answering) the menu app
/// plays locally. The two can't both play: the engine lock lets only one process
/// start, so the app waits while a hung renderer still holds it, and the guardian
/// handles that case.
public struct BackgroundOwnership: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case off
        /// At least one agent needs approval in System Settings ▸ Login Items.
        case needsApproval
        /// The renderer runs but the guardian isn't allowed or is missing, so a crash
        /// wouldn't be caught.
        case unguarded
        /// Turned on, but launchd can't find an agent (the app moved or was replaced).
        case missing
        case starting
        case running
        case notResponding
    }

    public static let startupGrace: TimeInterval = 15

    public var phase: Phase
    /// The toggle: the user asked for background playback (some agent is registered).
    public var intent: Bool
    /// The renderer is verified to own playback; otherwise the app plays itself.
    public var rendererOwns: Bool

    public static func decide(renderer: AgentRegistration, guardian: AgentRegistration,
                              responding: Bool, sinceEnabled: TimeInterval?) -> BackgroundOwnership {
        let registered: (AgentRegistration) -> Bool = { $0 == .enabled || $0 == .requiresApproval }
        let intent = registered(renderer) || registered(guardian)
        guard intent else { return .init(phase: .off, intent: false, rendererOwns: false) }

        let inGrace = sinceEnabled.map { $0 < startupGrace } ?? false
        let rendererOwns = renderer == .enabled && (responding || inGrace)

        let phase: Phase
        if renderer == .requiresApproval || guardian == .requiresApproval {
            phase = .needsApproval
        } else if renderer != .enabled {
            phase = .missing
        } else if !responding {
            phase = inGrace ? .starting : .notResponding
        } else if guardian != .enabled {
            phase = .unguarded
        } else {
            phase = .running
        }
        return .init(phase: phase, intent: intent, rendererOwns: rendererOwns)
    }
}
