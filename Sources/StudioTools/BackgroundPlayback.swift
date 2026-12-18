import AppKit
import Foundation
import ServiceManagement
import StudioToolsCore

/// "Keep playing when StudioTools quits": the renderer and guardian as per-user
/// launchd agents (macOS Login Items), turned on and off only by the user.
@MainActor
final class BackgroundPlayback: ObservableObject {
    static let rendererPlist = "local.StudioTools.renderer.plist"
    static let guardianPlist = "local.StudioTools.guardian.plist"

    enum Phase: Equatable {
        case off
        /// Registered; the user must allow it in System Settings ▸ Login Items.
        case needsApproval
        /// launchd can't find an agent (the app moved or was replaced).
        case missing
        case starting
        case running(ServiceStatus.State)
        /// The renderer plays, but the guardian isn't allowed or running.
        case unguarded(ServiceStatus.State)
        case notResponding
    }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var status: ServiceStatus?
    @Published var error: String?
    @Published private(set) var busy = false

    let proxy = ServiceProxyEngine()
    private let renderer = SMAppService.agent(plistName: rendererPlist)
    private let guardian = SMAppService.agent(plistName: guardianPlist)
    private var enabledAt: Date?
    /// Snapshot rendering only: a fixed phase, never touching launchd.
    private let preview: Phase?

    /// launchd remembers the app's path, so the app must stay in an Applications folder.
    var locationProblem: String? {
        if preview != nil { return nil }
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/") { return nil }
        return "Move StudioTools to Applications (or ~/Applications) first, so background playback keeps working after updates."
    }

    /// The toggle: the user asked for background playback (registration intent).
    @Published private(set) var isOn = false
    /// The renderer is verified to own playback; otherwise the menu app plays.
    @Published private(set) var rendererOwns = false

    init(preview: Phase) {
        self.preview = preview
        phase = preview
        isOn = preview != .off
        switch preview {
        case .running, .unguarded: rendererOwns = true
        default: rendererOwns = false
        }
    }

    init() {
        preview = nil
        // Just launched (maybe at login alongside the agents): give them time to report.
        if renderer.status == .enabled { enabledAt = Date() }
        refresh()
    }

    func refresh() {
        if preview != nil { return }
        let registration = renderer.status
        let current = registration == .enabled ? proxy.status : nil
        if status != current { status = current }
        if status != nil { enabledAt = nil }
        let d = BackgroundOwnership.decide(renderer: Self.registration(registration), guardian: Self.registration(guardian.status),
                                           responding: status != nil, sinceEnabled: enabledAt.map { Date().timeIntervalSince($0) })
        if isOn != d.intent { isOn = d.intent }
        if rendererOwns != d.rendererOwns { rendererOwns = d.rendererOwns }
        let state = status?.state ?? .idle
        let next: Phase = switch d.phase {
        case .off: .off
        case .needsApproval: .needsApproval
        case .missing: .missing
        case .starting: .starting
        case .running: .running(state)
        case .unguarded: .unguarded(state)
        case .notResponding: .notResponding
        }
        if phase != next { phase = next }
    }

    static func registration(_ s: SMAppService.Status) -> AgentRegistration {
        switch s {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        default: return .notRegistered
        }
    }

    /// Registers both agents (guardian first, so it's watching before playback moves).
    /// Returns true when they're running; false when approval is pending or it failed.
    func enable() -> Bool {
        error = nil
        if let locationProblem { error = locationProblem; return false }
        do {
            try guardian.register()
            try renderer.register()
        } catch {
            try? renderer.unregister()
            try? guardian.unregister()
            self.error = "Couldn't turn on background playback: \(error.localizedDescription)"
            refresh()
            return false
        }
        enabledAt = Date()
        refresh()
        if renderer.status == .requiresApproval || guardian.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        return rendererOwns
    }

    /// Stops the guardian first (so it doesn't react), then the renderer, which exits
    /// cleanly without changing the output.
    func disable() {
        error = nil
        var problems: [String] = []
        for agent in [guardian, renderer] where agent.status != .notRegistered && agent.status != .notFound {
            do { try agent.unregister() } catch { problems.append(error.localizedDescription) }
        }
        if !problems.isEmpty { error = "Couldn't fully turn off background playback: \(problems.joined(separator: "; "))" }
        enabledAt = nil
        refresh()
    }

    /// Start after repeated crashes paused playback (the only way to clear that pause).
    func startAfterPause(completion: @escaping @MainActor (String?) -> Void) {
        busy = true
        let proxy = proxy
        DispatchQueue.global(qos: .userInitiated).async {
            var problem: String?
            do {
                let reply = try proxy.explicitStart()
                if reply.hasPrefix("err ") { problem = String(reply.dropFirst(4)) }
            } catch {
                problem = "Background playback didn't respond: \(error)"
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.busy = false
                    self.error = problem
                    self.refresh()
                    completion(problem)
                }
            }
        }
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}
