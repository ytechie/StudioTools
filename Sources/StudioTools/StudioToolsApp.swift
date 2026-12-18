import AppKit
import StudioToolsCore
import SwiftUI

/// Owns the real platform adapters, timers and system notifications.
@MainActor
final class AppController {
    let audio = CoreAudioSystem()
    let model: DisplaysModel
    let keys = VolumeKeysController()
    let background = BackgroundPlayback()
    let stereo = StereoDisplays()
    private var timer: Timer?
    private var ticks = 0
    private var menuVisible = false
    private var responseWindow: NSWindowController?
    lazy var brightnessWindow = BrightnessCalibrationWindow(model: model)

    func showResponse() {
        if responseWindow == nil {
            let view = FrequencyResponseView(measurement: stereo.measurement, stereo: stereo, model: model)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Frequency Response and Auto-Match"
            window.identifier = NSUserInterfaceItemIdentifier("StudioTools.Response")
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.setContentSize(NSSize(width: 920, height: 740))
            window.center()
            window.isReleasedWhenClosed = false
            responseWindow = NSWindowController(window: window)
        }
        stereo.measurement.refresh()
        NSApp.activate()
        responseWindow?.showWindow(nil)
        responseWindow?.window?.makeKeyAndOrderFront(nil)
    }
    private var observers: [NSObjectProtocol] = []
    /// The model's engine is the background renderer's proxy.
    private(set) var serviceMode = false

    init() {
        // With background playback on, the renderer agent plays and this app only
        // sends it settings; otherwise playback runs in this app as before.
        let engine: FanOutEngine = background.rendererOwns ? background.proxy : TapFanOutEngine(audio: audio)
        model = DisplaysModel(brightness: DisplayServicesBrightness(), audio: audio, store: UserDefaultsPreferencesStore(), engine: engine)
        serviceMode = background.rendererOwns
        // Starts playback only if the user turned it on in this version; a failure
        // turns the pair off and is shown in the panel.
        model.syncEngineOrFallBack()
        keys.handler = { [weak model] key in model?.handleVolumeKey(key) ?? false }
        if !stereo.enabled && model.prefs.volumeKeysEnabled && !model.usesNative { keys.refresh(enabled: true) }
        audio.observeChanges { [weak self] in
            self?.model.devicesChanged()
            self?.observeNativeLevels()
        }
        observeNativeLevels()

        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stereo.sleep()
                self?.model.systemWillSleep()
            }
        })
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWorkspace.didWakeNotification { self?.stereo.wake() }
                    self?.model.systemDidWake()
                }
            })
        }
        // Speakers keep playing while only the screens sleep, so audio keeps running.
        observers.append(ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.systemWillSleep(stopAudio: false) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.devicesChanged() }
        })

        // 4 Hz while linked so a change on either screen is mirrored promptly; 1 Hz otherwise.
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fire() }
        }
        timer?.tolerance = 0.05
    }

    /// Native volume and mute changes (Control Center, keys) reach the slider and
    /// the engine's gain right away instead of on the next 1 s poll.
    private func observeNativeLevels() {
        audio.observeLevels(uid: NativeOutput.uid) { [weak self] in
            MainActor.assumeIsolated { self?.model.audioLevelsChanged() }
        }
    }

    func setBackgroundPlayback(_ on: Bool) {
        if on {
            if background.enable() { useService() }
        } else {
            background.disable()
            useLocalEngine()
        }
    }

    /// The renderer agent takes over; this app's own engine stops first and the
    /// renderer starts within about a second (the model waits and retries).
    private func useService() {
        guard !serviceMode else { return }
        serviceMode = true
        model.replaceEngine(background.proxy)
        model.syncEngineOrFallBack()
    }

    /// Playback back in this app once the renderer has exited (waits for its lock).
    private func useLocalEngine() {
        guard serviceMode else { return }
        serviceMode = false
        model.replaceEngine(TapFanOutEngine(audio: audio))
        model.syncEngineOrFallBack()
    }

    func startAfterPause() {
        background.startAfterPause { [weak self] _ in _ = self?.model.reloadPreferences() }
    }

    func setMenuVisible(_ visible: Bool) {
        menuVisible = visible
        if visible {
            model.tick()
            if !stereo.enabled { model.audioLevelsChanged() }
        }
    }

    private func fire() {
        ticks += 1
        if model.brightnessTrial != nil || (model.prefs.brightnessLinked && model.canLinkBrightness) ||
            (ticks % 4 == 0 && (menuVisible || model.paused)) { model.tick() }
        if ticks % 4 == 0 {
            if background.isOn || serviceMode || menuVisible || ticks % 40 == 0 { background.refresh() }
            // Reuse this tick's status only if no command can change the route before the level read.
            let reuseStatus = serviceMode && background.rendererOwns && !model.waitingForEngine && !model.recoveryPending
            // Only a renderer that is enabled and answering owns playback. Approval
            // pending or revoked, a missing agent or a renderer that stopped answering
            // all mean this app plays (it waits while a hung renderer holds the lock).
            if background.rendererOwns && !serviceMode { useService() }
            if !background.rendererOwns && serviceMode { useLocalEngine() }
            if serviceMode {
                // The renderer saves settings when it has to turn the pair off.
                _ = model.reloadPreferences()
            }
            if model.waitingForEngine { model.syncEngineOrFallBack() }
            model.retryRecoveryIfDue()
            let legacy = background.isOn || model.prefs.stereoPlaybackOptIn || model.pairState == .active
            if legacy || (menuVisible && !stereo.enabled) {
                model.audioLevelsChanged(playback: reuseStatus ? ServiceProxyEngine.playbackState(from: background.status) : nil)
            }
            // Native mode: macOS owns the volume keys, so StudioTools doesn't watch them.
            stereo.refresh(timing: model.speakerTiming, legacy: legacy, menuVisible: menuVisible)
            let wantKeys = !stereo.enabled && model.prefs.volumeKeysEnabled && !model.usesNative
            if wantKeys != keys.running { keys.refresh(enabled: wantKeys) }
        }
    }
}

/// Every quit path (menu, ⌘Q, logout) stops the renderer and, if StudioTools owns
/// the selected output, switches it back first. A failure is shown rather than
/// quitting into an output that would play nothing. With background playback on,
/// quitting only closes the menu; the renderer keeps playing.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        StudioToolsApp.controller.model.cancelBrightnessTrial()
        StudioToolsApp.controller.stereo.quit()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let model = StudioToolsApp.controller.model
            if model.clicksPlaying { model.stopSyncClicks() }
            if StudioToolsApp.controller.serviceMode { return .terminateNow }
            guard let problem = model.prepareToQuit() else { return .terminateNow }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "StudioTools couldn't restore your sound output"
            alert.informativeText = problem
            alert.addButton(withTitle: "Keep StudioTools Running")
            alert.addButton(withTitle: "Quit Anyway")
            NSApp.activate()
            if alert.runModal() == .alertSecondButtonReturn { return .terminateNow }
            model.resumeAfterCancelledQuit()
            model.message = problem
            return .terminateCancel
        }
    }
}

struct StudioToolsApp: App {
    @MainActor static let controller = AppController()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: Self.controller.model, keys: Self.controller.keys, background: Self.controller.background,
                            stereo: Self.controller.stereo,
                            setBackground: { Self.controller.setBackgroundPlayback($0) },
                            startAfterPause: { Self.controller.startAfterPause() })
                .onAppear { Self.controller.setMenuVisible(true) }
                .onDisappear { Self.controller.setMenuVisible(false) }
        } label: {
            Image(systemName: "display.2")
                .accessibilityLabel("StudioTools")
        }
        .menuBarExtraStyle(.window)
    }
}
