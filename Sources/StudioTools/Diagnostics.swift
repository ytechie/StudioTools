import AppKit
import StudioToolsCore
import SwiftUI

/// Read-only report of what the app sees. Writes nothing to hardware or preferences.
@MainActor
func runDiagnostics() {
    let audio = CoreAudioSystem()
    let brightness = DisplayServicesBrightness()
    let store = InMemoryPreferencesStore(UserDefaultsPreferencesStore().load())
    let model = DisplaysModel(brightness: brightness, audio: audio, store: store)

    print("StudioTools diagnostics (read-only)")
    print("DisplayServices available: \(brightness.isAvailable)")
    print("\nDisplays:")
    for d in model.displays {
        let b = brightness.brightness(runtimeID: d.runtimeID).map { String(format: "%.3f", $0) } ?? "unreadable"
        let auto = brightness.autoBrightnessEnabled(runtimeID: d.runtimeID).map { $0 ? "on" : "off" } ?? "unknown"
        print("  \(d.name) id=\(d.key) x=\(Int(d.originX)) builtin=\(d.isBuiltin) brightness=\(b) adjustable=\(d.canChangeBrightness) auto=\(auto)")
    }
    print("\nOutputs (default: \(audio.defaultOutputUID() ?? "none")):")
    for o in model.outputs {
        let vol = audio.volume(uid: o.uid).map { String(format: "%.3f", $0) } ?? "n/a"
        let stereo = o.preferredStereo.map { "\($0.0),\($0.1)" } ?? "n/a"
        var line = "  \(o.name) uid=\(o.uid) ch=\(o.outputChannels) labels=\(o.channelLabels) stereo=\(stereo) aggregate=\(o.isAggregate) volume=\(vol) muted=\(audio.isMuted(uid: o.uid).map(String.init) ?? "n/a")"
        if o.isAggregate { line += " subdevices=\(audio.aggregateSubdevices(uid: o.uid) ?? [])" }
        print(line)
    }
    print("\nAssignment (stored or suggested):")
    for side in Side.allCases {
        print("  \(side.title): screen=\(model.display(side)?.name ?? "none") speakers=\(model.speaker(side)?.name ?? "none")")
    }
    print("Brightness linked: \(model.prefs.brightnessLinked) linkable=\(model.canLinkBrightness)")
    if let p = model.plan {
        print("Stereo plan: \(p.totalOutputChannels) channels, offsets \(p.subdevices.map(\.channelOffset)), stereo \(p.stereoChannels.left),\(p.stereoChannels.right), clock=\(p.clockUID)")
        let r = FanOutRoute(p, source: model.usesNative ? .native : .pairAggregate)
        print("Fan-out (1-based lanes): source L=\(r.sourceLeft + 1) -> \(r.leftTargets.map { $0 + 1 }), source R=\(r.sourceRight + 1) -> \(r.rightTargets.map { $0 + 1 }); all other lanes silent")
    } else {
        print("Stereo plan: unavailable")
    }
    print("Stereo pair state: \(model.pairState.summary)")
    print("StudioTools aggregate present: \(audio.aggregateExists(uid: AggregatePlan.uid))")
    print("StudioTools Stereo driver installed: \(model.nativeInstalled) (uses native: \(model.usesNative))")
    if model.nativeInstalled {
        let v = audio.volume(uid: NativeOutput.uid).map { String(format: "%.3f", $0) } ?? "unreadable"
        print("StudioTools Stereo volume=\(v) muted=\(audio.isMuted(uid: NativeOutput.uid).map(String.init) ?? "unknown") engine gain=\(String(format: "%.3f", NativeVolume.gain(scalar: audio.volume(uid: NativeOutput.uid) ?? 0, muted: audio.isMuted(uid: NativeOutput.uid) ?? false)))")
    }
    print("Speaker timing: \(model.timingSummary)")
    print("Pending changes: \(model.pendingChanges.isEmpty ? "none" : model.pendingChanges.joined(separator: "; "))")
}

/// Builds the private engine device (no taps, no audio I/O, no default-output change),
/// prints its read-back layout and removes it. Silent and permission-free.
@MainActor
func verifyEngineDevice() {
    let audio = CoreAudioSystem()
    let model = DisplaysModel(brightness: DisplayServicesBrightness(), audio: audio, store: InMemoryPreferencesStore(UserDefaultsPreferencesStore().load()))
    guard let plan = model.plan else { print("No plan: both screens' speakers are needed"); exit(1) }
    let before = audio.defaultOutputUID()
    do {
        let report = try TapFanOutEngine(audio: audio).verifyStructure(plan: plan)
        print("Engine device: \(report)")
    } catch {
        print("error: \(error)")
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    print("Test device removed: \(!audio.aggregateExists(uid: TapFanOutEngine.testUID))")
    print("Default output unchanged: \(audio.defaultOutputUID() == before)")
}

/// Renders the menu panel with synthetic hardware into PNGs (light and dark),
/// in an offscreen window. No real hardware or screen capture is involved.
@MainActor
func renderSnapshots(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    struct Scenario {
        let name: String
        /// Relaunch with preferences saved by 0.1 (no stereo playback opt-in).
        var relaunchFromOlderVersion = false
        var native = false
        var background: BackgroundPlayback.Phase = .off
        let configure: (DisplaysModel, FakeAudioSystem) -> Void
    }
    let scenarios: [Scenario] = [
        Scenario(name: "stereo-displays") { m, _ in m.setLinked(true) },
        Scenario(name: "linked") { m, _ in m.setLinked(true) },
        Scenario(name: "xdr-headroom") { m, _ in
            m.beginBrightnessTrial()
            for match in [0.8, 0.63, 0.45, 0.22] {
                m.adjustTrialXDR(match)
                m.acceptBrightnessStep()
            }
            m.setSharedBrightness(1.12)
        },
        Scenario(name: "unlinked") { _, _ in },
        Scenario(name: "pair-active") { m, _ in m.setLinked(true); m.enableStereoPair() },
        Scenario(name: "pair-not-started", relaunchFromOlderVersion: true) { m, _ in m.setLinked(true); m.enableStereoPair() },
        Scenario(name: "pair-pending") { m, _ in m.setLinked(true); m.enableStereoPair(); m.swapSides() },
        Scenario(name: "native-active", native: true) { m, _ in m.setLinked(true); m.enableStereoPair(); m.setSpeakerDelay(1.2, side: .right) },
        Scenario(name: "native-ready", native: true) { m, _ in m.setLinked(true) },
        Scenario(name: "background-playing", native: true, background: .running(.playing)) { m, _ in m.setLinked(true); m.enableStereoPair() },
        Scenario(name: "background-approval", native: true, background: .needsApproval) { m, _ in m.setLinked(true); m.enableStereoPair() },
        Scenario(name: "background-paused", native: true, background: .running(.pausedAfterCrashes)) { m, _ in m.setLinked(true) },
        Scenario(name: "background-unguarded", native: true, background: .unguarded(.playing)) { m, _ in m.setLinked(true); m.enableStereoPair() },
        Scenario(name: "background-missing", native: true, background: .missing) { m, _ in m.setLinked(true); m.enableStereoPair() },
        Scenario(name: "speakers-missing") { m, a in
            a.devices.removeAll { $0.uid == SampleSetup.rightSpeakers.uid }
            a.defaultUID = SampleSetup.headphones.uid
            m.devicesChanged()
        },
    ]

    // Produce a known response from the same sweep and analyzer as a real run.
    let rate = 48_000.0
    let simulated = (0..<Int(rate * FrequencyResponse.duration)).map { index -> Float in
        let (l, r) = FrequencyResponse.sample(index, rate: rate)
        let t = Double(index) / rate
        let left = 0.6 + 0.13 * cos(3.2 * .pi * t)
        let right = 0.66 - 0.19 * cos(4 * .pi * t)
        return l * Float(left) + r * Float(right)
    }
    let example = try FrequencyResponse.analyze(simulated, rate: rate)
    let match = try SpeakerMatch.fit([example, example, example], speakers: ["left", "right"],
                                     microphone: "demo", volume: 0.2, rate: rate)
    let sweepSet = try [Float(0.8), 1, 1.2].map { factor in
        let input = simulated.enumerated().map { i, sample in
            let slot = Int((Double(i) / rate - 0.6) / 2.5)
            return slot.isMultiple(of: 2) ? sample : sample * factor
        }
        return try FrequencyResponse.analyze(input, rate: rate)
    }
    let adaptive = try AdaptiveMatch.fit(Array(repeating: sweepSet, count: 3), levels: [0.1, 0.2, 0.35],
                                         speakers: ["left", "right"], mic: "demo", rate: rate)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        let model = DisplaysModel(brightness: SampleSetup.brightness(), audio: SampleSetup.audio(), store: InMemoryPreferencesStore())
        let screens = SampleSetup.brightness()
        screens.auto[2] = false
        let matching = DisplaysModel(brightness: screens, audio: SampleSetup.audio(), store: InMemoryPreferencesStore())
        matching.beginBrightnessTrial()
        matching.acceptBrightnessStep()
        let wizard = BrightnessCalibrationView(model: matching).background(Color(nsColor: .windowBackgroundColor))
        let view = FrequencyResponseView(measurement: MicrophoneMeasurement(preview: true, example: example),
                                         stereo: StereoDisplays(preview: true), model: model)
        let matched = FrequencyResponseView(measurement: MicrophoneMeasurement(preview: true, example: example),
                                            stereo: StereoDisplays(preview: true, exampleMatch: match), model: model)
        let volume = FrequencyResponseView(measurement: MicrophoneMeasurement(preview: true),
                                           stereo: StereoDisplays(preview: true, exampleMatch: adaptive.anchors[1],
                                                                  exampleAdaptive: adaptive), model: model)
        let setup = FrequencyResponseView(measurement: MicrophoneMeasurement(preview: true),
                                          stereo: StereoDisplays(preview: true), model: model, choosingLevels: true)
        for (name, content) in [("brightness", AnyView(wizard)), ("response", AnyView(view)),
                                ("volume", AnyView(volume)), ("volume-setup", AnyView(setup)),
                                ("matched", AnyView(matched)),
                                ("difference", AnyView(ResponsePlot(result: example, display: .difference).padding())),
                                ("values", AnyView(ResponsePlot(result: example, display: .values).padding()))] {
            let host = NSHostingView(rootView: content.frame(width: 860, height: 650).background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 650), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let suffix = appearance == .aqua ? "light" : "dark"
            try rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }

    for scenario in scenarios {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let audio = scenario.native ? SampleSetup.audioWithNative() : SampleSetup.audio()
            let screens = SampleSetup.brightness()
            if scenario.name == "xdr-headroom" { screens.auto[2] = false }
            var model = DisplaysModel(brightness: screens, audio: audio, store: InMemoryPreferencesStore(), engine: FakeFanOutEngine())
            scenario.configure(model, audio)
            if scenario.relaunchFromOlderVersion {
                var prefs = model.prefs
                prefs.stereoPlaybackOptIn = false
                model = DisplaysModel(brightness: SampleSetup.brightness(), audio: audio, store: InMemoryPreferencesStore(prefs), engine: FakeFanOutEngine())
                model.syncEngineOrFallBack()
            }
            let keys = VolumeKeysController()
            let view = MenuContentView(model: model, keys: keys, background: BackgroundPlayback(preview: scenario.background),
                                       stereo: StereoDisplays(preview: scenario.name == "stereo-displays",
                                                              exampleMatch: scenario.name == "stereo-displays" ? match : nil),
                                       showTiming: scenario.native || scenario.name == "stereo-displays").background(Color(nsColor: .windowBackgroundColor))
            let controller = NSHostingController(rootView: view)
            let host = controller.view
            host.appearance = NSAppearance(named: appearance)
            let compact = controller.sizeThatFits(in: NSSize(width: 360, height: 10))
            let size = host.fittingSize
            guard compact.height >= 200, abs(compact.height - size.height) < 1 else {
                throw AudioSystemError.verification("\(scenario.name) menu collapsed to \(compact.height) points (ideal \(size.height)).")
            }
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.backgroundColor = .windowBackgroundColor
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let suffix = appearance == .aqua ? "light" : "dark"
            let url = directory.appendingPathComponent("\(scenario.name)-\(suffix).png")
            try rep.representation(using: .png, properties: [:])?.write(to: url)
            print("wrote \(url.path) \(Int(size.width))x\(Int(size.height))")
        }
    }
}
