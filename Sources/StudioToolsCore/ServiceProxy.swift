import Foundation

/// The menu app's view of the background renderer when background playback is on.
/// Playback itself (and every start or stop decision) belongs to the renderer; the
/// menu app saves settings and asks it to pick them up. A renderer that isn't
/// running is reported as "waiting", never as a failure, so the menu app doesn't
/// turn the pair off while launchd restarts it; the guardian covers real outages.
public final class ServiceProxyEngine: FanOutEngine, @unchecked Sendable {
    public let paths: ServicePaths
    private let queue = DispatchQueue(label: "local.StudioTools.service.proxy")
    private var lastStart: Date?
    private var syncPending = false
    private let now: () -> Date

    public init(paths: ServicePaths = .standard, now: @escaping () -> Date = Date.init) {
        self.paths = paths
        self.now = now
    }

    /// Current renderer status, or nil when no renderer is running or it's stale.
    public var status: ServiceStatus? {
        guard FileLock.isHeld(paths.rendererLock), let s = ServiceStatus.read(paths.status),
              now().timeIntervalSince(s.updated) < 5 else { return nil }
        return s
    }

    public var rendererRunning: Bool { FileLock.isHeld(paths.rendererLock) }
    public var isRemote: Bool { true }

    public static func playbackState(from status: ServiceStatus?) -> FanOutPlaybackState {
        let playing = status?.state == .playing
        return (playing ? status?.route : nil, playing && status?.receivingSound == true, status?.clicksPlaying == true)
    }

    public var playbackState: FanOutPlaybackState { Self.playbackState(from: status) }
    public var runningRoute: FanOutRoute? { playbackState.route }
    public var receivingSound: Bool { playbackState.receivingSound }
    public var clicksPlaying: Bool { playbackState.clicksPlaying }

    public func start(plan: AggregatePlan, source: FanOutSource) throws {
        let wanted = FanOutRoute(plan, source: source.kind)
        if runningRoute == wanted { return }
        guard rendererRunning else { throw FanOutEngineBusy() }
        // At most one request a second; in between, report "still starting".
        if let last = lastStart, now().timeIntervalSince(last) < 1 { throw FanOutEngineBusy() }
        lastStart = now()
        let reply: String
        do { reply = try ServiceClient.send(.sync, socket: paths.socket, timeout: 3) } catch { throw FanOutEngineBusy() }
        if reply.hasPrefix("err") {
            throw AudioSystemError.verification(String(reply.dropFirst(4)))
        }
        if runningRoute == wanted { return }
        throw FanOutEngineBusy()
    }

    /// The renderer decides for itself (from the saved settings and selected output);
    /// just nudge it to look now rather than within the second.
    public func stop() { requestSync() }

    /// The renderer reads volume and mute from StudioTools Stereo itself.
    public func setGain(_ gain: Float) {}

    /// The new timing is already saved; have the renderer pick it up now.
    public func setDelay(left: Double, right: Double) { requestSync() }

    public func stopClicks() throws { try sendTest(.stopClicks) }

    public func play(_ signal: TestSignal, plan: AggregatePlan) throws {
        let command: ServiceCommand
        switch signal {
        case .tone(.left): command = .testLeft
        case .tone(.right): command = .testRight
        case .click: command = .click
        }
        try sendTest(command)
    }

    private func sendTest(_ command: ServiceCommand) throws {
        guard rendererRunning else { throw AudioSystemError.verification("Background playback isn't running yet.") }
        let reply = try ServiceClient.send(command, socket: paths.socket, timeout: 3)
        if reply.hasPrefix("err") { throw AudioSystemError.verification(String(reply.dropFirst(4))) }
    }

    /// Explicit user Start: also clears a pause after repeated crashes.
    public func explicitStart() throws -> String {
        guard rendererRunning else { throw AudioSystemError.verification("Background playback isn't running yet.") }
        let reply = try ServiceClient.send(.start, socket: paths.socket, timeout: 8)
        if reply.hasPrefix("err") { throw AudioSystemError.verification(String(reply.dropFirst(4))) }
        return reply
    }

    /// Coalesced, off the main thread, after the caller's settings save completes.
    private func requestSync() {
        let socket = paths.socket
        queue.async { [weak self] in
            guard let self, !self.syncPending else { return }
            self.syncPending = true
            self.queue.asyncAfter(deadline: .now() + 0.05) {
                self.syncPending = false
                _ = try? ServiceClient.send(.sync, socket: socket, timeout: 3)
            }
        }
    }
}
