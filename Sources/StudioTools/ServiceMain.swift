import CoreAudio
import Foundation
import IOKit.pwr_mgt
import StudioToolsCore

/// `StudioTools --service renderer|guardian|client` — the background processes.
///
/// launchd starts the renderer and guardian from the app bundle once the user turns
/// on background playback. For tests, `--state-dir`, `--synthetic-world` and `--prefs`
/// run the same code against files only: no real audio devices, preferences or the
/// user's service state are touched.
struct ServiceOptions {
    var role: String
    var paths = ServicePaths.standard
    var synthetic: URL?
    var prefs: URL?
    var stallFile: URL?
    var command: ServiceCommand?
    var limits = GuardianPolicy.Limits()

    init(_ args: [String]) throws {
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        guard let role = value("--service"), ["renderer", "guardian", "client", "ui"].contains(role) else {
            throw ServiceError.invalid("--service needs renderer, guardian or client")
        }
        self.role = role
        if let dir = value("--state-dir") { paths = ServicePaths(directory: URL(fileURLWithPath: dir)) }
        synthetic = value("--synthetic-world").map { URL(fileURLWithPath: $0) }
        prefs = value("--prefs").map { URL(fileURLWithPath: $0) }
        stallFile = value("--stall-file").map { URL(fileURLWithPath: $0) }
        if let c = value("--command") {
            guard let command = ServiceCommand(rawValue: c) else { throw ServiceError.invalid("unknown command \(c)") }
            self.command = command
        }
        // Synthetic runs must be fully isolated from the real service and settings.
        if synthetic != nil, value("--state-dir") == nil || prefs == nil {
            throw ServiceError.invalid("--synthetic-world needs --state-dir and --prefs")
        }
        if role == "ui", synthetic == nil { throw ServiceError.invalid("--service ui is a synthetic test stand-in") }
        if let spec = value("--limits") {
            for pair in spec.split(separator: ",") {
                let kv = pair.split(separator: "=")
                guard kv.count == 2, let v = Double(kv[1]) else { throw ServiceError.invalid("bad --limits \(pair)") }
                switch kv[0] {
                case "startupGrace": limits.startupGrace = v
                case "hang": limits.hang = v
                case "ioStall": limits.ioStall = v
                case "wakeGrace": limits.wakeGrace = v
                case "cleanExitWait": limits.cleanExitWait = v
                case "retry": limits.retry = v
                case "deadPolls": limits.deadPolls = Int(v)
                default: throw ServiceError.invalid("bad --limits \(pair)")
                }
            }
        }
    }

    var store: PreferencesStore { prefs.map { FilePreferencesStore($0) } ?? UserDefaultsPreferencesStore() }
}

@MainActor private var keep: [AnyObject] = []
@MainActor private var signalSources: [DispatchSourceSignal] = []

/// Never returns.
@MainActor
func runService(_ args: [String]) -> Never {
    let options: ServiceOptions
    do { options = try ServiceOptions(args) } catch {
        FileHandle.standardError.write("StudioTools: \(error)\n".data(using: .utf8)!)
        exit(64)
    }
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    do {
        switch options.role {
        case "client":
            guard let command = options.command else { throw ServiceError.invalid("--command is required") }
            let reply = try ServiceClient.send(command, socket: options.paths.socket, timeout: 10)
            print(reply)
            exit(reply.hasPrefix("ok") ? 0 : 1)
        case "renderer":
            try startRenderer(options, version: version)
        case "ui":
            startSyntheticUI(options)
        default:
            try startGuardian(options)
        }
    } catch {
        FileHandle.standardError.write("StudioTools \(options.role): \(error)\n".data(using: .utf8)!)
        // A second copy exits quietly; launchd's KeepAlive won't spin on it thanks to its throttle.
        exit(error is ServiceError ? 75 : 1)
    }
    RunLoop.main.run()
    exit(0)
}

@MainActor
private func startRenderer(_ o: ServiceOptions, version: String) throws {
    let service: RendererService
    if let world = o.synthetic {
        let audio = FileBackedAudioSystem(world)
        let engine = SyntheticFanOutEngine(audio: audio, engineLock: o.paths.engineLock, stallFile: o.stallFile)
        service = RendererService(paths: o.paths, audio: audio, store: o.store, engine: engine, version: version,
                                  diagnostics: { ["violations": Double(st_load_u64(engine.violations))] })
    } else {
        let audio = CoreAudioSystem()
        let engine = TapFanOutEngine(audio: audio, paths: o.paths)
        service = RendererService(paths: o.paths, audio: audio, store: o.store, engine: engine, version: version)
        audio.observeChanges { MainActor.assumeIsolated { service.devicesChanged() } }
        let levels = { MainActor.assumeIsolated { service.model.audioLevelsChanged() } }
        audio.observeLevels(uid: NativeOutput.uid, levels)
        PowerEvents.shared.onSleep = { service.willSleep() }
        PowerEvents.shared.onWake = { service.didWake() }
        PowerEvents.shared.start()
        keep.append(audio)
    }
    try service.start()
    keep.append(service)
    onTerminate { service.terminate() }
}

@MainActor
private func startGuardian(_ o: ServiceOptions) throws {
    let audio: AudioSystem = o.synthetic.map { FileBackedAudioSystem($0) } ?? CoreAudioSystem()
    let guardian = GuardianService(paths: o.paths, audio: audio, store: o.store, limits: o.limits)
    try guardian.start()
    keep.append(guardian)
    onTerminate { guardian.stop() }
}

/// The menu app's model and service proxy without its window, for process tests:
/// same settings, proxy and timers, synthetic devices only.
@MainActor
private func startSyntheticUI(_ o: ServiceOptions) {
    let audio = FileBackedAudioSystem(o.synthetic!)
    let model = DisplaysModel(brightness: FakeBrightnessSystem(list: [], values: [:]), audio: audio, store: o.store, engine: ServiceProxyEngine(paths: o.paths))
    model.syncEngineOrFallBack()
    let t = Timer(timeInterval: 1, repeats: true) { _ in
        MainActor.assumeIsolated {
            model.reloadPreferences()
            model.audioLevelsChanged()
            if model.waitingForEngine { model.syncEngineOrFallBack() }
        }
    }
    RunLoop.main.add(t, forMode: .common)
    keep.append(model)
    keep.append(t)
}

/// launchd sends SIGTERM at logout, shutdown and when the agent is turned off.
@MainActor
private func onTerminate(_ work: @escaping @MainActor () -> Void) {
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { work() }
            exit(0)
        }
        source.resume()
        signalSources.append(source)
    }
}

private func st_load_u64(_ p: UnsafeMutablePointer<UInt64>) -> UInt64 { p.pointee }

/// System sleep and wake for a process without AppKit's workspace notifications.
@MainActor
final class PowerEvents {
    static let shared = PowerEvents()
    var onSleep: (() -> Void)?
    var onWake: (() -> Void)?
    private var root: io_connect_t = 0
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0

    func start() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        root = IORegisterForSystemPower(refcon, &port, { refcon, _, message, argument in
            guard let refcon else { return }
            let me = Unmanaged<PowerEvents>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { me.handle(message, argument) }
        }, &notifier)
        guard root != 0, let port else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
    }

    private func handle(_ message: UInt32, _ argument: UnsafeMutableRawPointer?) {
        let id = Int(bitPattern: argument)
        switch message {
        case 0xE000_0270: // kIOMessageCanSystemSleep
            IOAllowPowerChange(root, id)
        case 0xE000_0280: // kIOMessageSystemWillSleep
            onSleep?()
            IOAllowPowerChange(root, id)
        case 0xE000_0300: // kIOMessageSystemHasPoweredOn
            onWake?()
        default:
            break
        }
    }
}
