import AppKit
import StudioToolsCore
import SwiftUI

struct MenuContentView: View {
    @ObservedObject var model: DisplaysModel
    @ObservedObject var keys: VolumeKeysController
    @ObservedObject var background: BackgroundPlayback
    @ObservedObject var stereo: StereoDisplays
    @ObservedObject private var measurement: MicrophoneMeasurement
    var setBackground: (Bool) -> Void = { _ in }
    var startAfterPause: () -> Void = {}
    @State private var showSetup = false
    @State private var showOffsets = false
    @State private var confirmRemoveMatches = false
    @State private var showTiming: Bool

    init(model: DisplaysModel, keys: VolumeKeysController, background: BackgroundPlayback, stereo: StereoDisplays, showTiming: Bool = false,
         setBackground: @escaping (Bool) -> Void = { _ in }, startAfterPause: @escaping () -> Void = {}) {
        self.model = model
        self.keys = keys
        self.background = background
        self.stereo = stereo
        self.measurement = stereo.measurement
        self.setBackground = setBackground
        self.startAfterPause = startAfterPause
        _showTiming = State(initialValue: showTiming)
    }
    @State private var timingSide: Side = .right

    var body: some View {
        ViewThatFits(in: .vertical) {
            panel.fixedSize(horizontal: false, vertical: true)
            ScrollView { panel }
        }
        .frame(width: 360)
        .frame(maxHeight: min(850, (NSScreen.main?.visibleFrame.height ?? 800) - 50))
        // MenuBarExtra can propose a tiny initial height, selecting the empty scroll viewport.
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: model.speakerTiming) { _, timing in stereo.updateTiming(timing) }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if measurement.running {
                Button("Cancel Measurement") { measurement.cancel() }
            }
            if clicksPlaying && !showTiming { clickButton }
            Divider()
            if model.brightnessTrial != nil {
                Button("Continue Matching Brightness") { StudioToolsApp.controller.brightnessWindow.show() }
            } else {
                brightnessSection
            }
            Divider()
            if #available(macOS 26, *) {
                stereoSection
                if !stereo.enabled || legacyActive {
                    if legacyActive { soundSection }
                    else { DisclosureGroup("Previous stereo pair") { soundSection } }
                }
            } else { soundSection }
            if !stereo.enabled {
                Divider()
                setupSection.disabled(model.brightnessTrial != nil)
            }
            if let message = model.message {
                Label {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                }
                .font(.callout)
            }
            Divider()
            HStack {
                if background.rendererOwns, background.phase != .running(.pausedAfterCrashes) {
                    Text("Sound keeps playing after you quit.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Quit StudioTools") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(16)
        .frame(width: 360)
        .controlSize(.regular)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Displays").font(.headline)
            Spacer()
            Text("StudioTools").font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Brightness

    private var brightnessSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { model.prefs.brightnessLinked }, set: { model.setLinked($0) })) {
                Text("Link brightness").font(.subheadline.weight(.semibold))
            }
            .toggleStyle(.switch)
            .disabled(!model.canLinkBrightness)

            if !model.canLinkBrightness {
                Text("Assign two screens below to link their brightness.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if model.paused {
                Label("Waiting for screens to wake…", systemImage: "moon.zzz").font(.callout).foregroundStyle(.secondary)
            } else if model.prefs.brightnessLinked {
                let maximum = model.calibration?.maximum ?? 1
                let level = model.sharedBrightness
                brightnessSlider(label: (level ?? 0) > 1 ? "XDR only" : "Both screens",
                                 value: level, maximum: maximum) { value in
                    let snap = min(0.012, (maximum - 1) / 2)
                    model.setSharedBrightness(abs(value - 1) <= snap ? 1 : value)
                }
                if maximum > 1 {
                    HStack {
                        Button("100%") { model.setSharedBrightness(1) }
                            .controlSize(.small).accessibilityLabel("100%, brightest match")
                        Text("Above 100%, only the XDR gets brighter.")
                            .font(.caption)
                    }
                }
                if let diff = model.brightnessMismatch, diff > 0.01 {
                    HStack(spacing: 6) {
                        Text("Screens differ by \(percent(diff)).").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Match Left") { model.matchNow(reference: .left) }
                        Button("Match Right") { model.matchNow(reference: .right) }
                    }
                    .controlSize(.small)
                }
                if model.calibration == nil { offsetControls }
            } else {
                ForEach(Side.allCases, id: \.self) { side in
                    if let d = model.display(side) {
                        brightnessSlider(label: "\(side.title): \(d.name)", value: model.brightness[d.key]) { model.setBrightness($0, for: d.key) }
                    }
                }
            }

            if model.calibrationScreens != nil && !model.paused {
                HStack {
                    Button(model.calibration == nil ? "Match Brightness…" : "Recalibrate…") {
                        StudioToolsApp.controller.brightnessWindow.show()
                    }
                    .disabled(!model.autoBrightnessDisplays.isEmpty)
                    if model.calibration != nil {
                        Button("Remove Matches…") { confirmRemoveMatches = true }
                            .alert("Remove brightness matches?", isPresented: $confirmRemoveMatches) {
                                Button("Remove", role: .destructive) { model.removeBrightnessCalibration() }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("Linked brightness will use your previous per-screen offsets. Current brightness won’t change.")
                            }
                    }
                }.controlSize(.small)
            }

            if !model.autoBrightnessDisplays.isEmpty && (model.prefs.brightnessLinked || model.calibrationScreens != nil) {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text("Turn off automatic brightness on \(model.autoBrightnessDisplays.joined(separator: " and ")) for consistent matching.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.callout)
                    Button("Open Displays Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            }
        }
    }

    private var offsetControls: some View {
        DisclosureGroup("Per-screen offset", isExpanded: $showOffsets) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Side.allCases, id: \.self) { side in
                    if let d = model.display(side) { offsetRow(side, d) }
                }
                Text("Offsets keep one screen brighter or dimmer than the other.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
        .font(.callout)
    }

    private func brightnessSlider(label: String, value: Double?, maximum: Double = 1, set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label).font(.callout)
                Spacer()
                Text(value.map(percent) ?? "Unavailable").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Image(systemName: "sun.min").foregroundStyle(.secondary).accessibilityHidden(true)
                Slider(value: Binding(get: { value ?? 0 }, set: set), in: 0...maximum)
                    .disabled(value == nil)
                    .accessibilityLabel(label + " brightness")
                    .accessibilityValue(value.map(percent) ?? "Unavailable")
                Image(systemName: "sun.max").foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
    }

    private func offsetRow(_ side: Side, _ d: DisplayInfo) -> some View {
        let trim = model.prefs.trim(for: d.key)
        return HStack {
            Text("\(side.title): \(d.name)").lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(signedPercent(trim)).monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            Stepper("Offset for \(d.name)", value: Binding(get: { trim }, set: { model.setTrim($0, for: d.key) }), in: -BrightnessLinker.maxTrim...BrightnessLinker.maxTrim, step: 0.05)
                .labelsHidden()
        }
        .font(.callout)
    }

    // MARK: Sound

    private var legacyActive: Bool {
        background.isOn || model.prefs.stereoPlaybackOptIn || model.pairState == .active
    }

    private var stereoSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Stereo Displays", isOn: Binding(get: { stereo.enabled }, set: { on in
                if on { keys.refresh(enabled: false) }
                stereo.setEnabled(on, timing: model.speakerTiming)
            }))
            .font(.subheadline.weight(.semibold))
            .toggleStyle(.switch)
            .disabled(measurement.running || (!stereo.enabled && (legacyActive || background.busy || model.clicksPlaying)))
            if legacyActive {
                noteText("Stop the previous pair and turn off background playback to use Stereo Displays.")
                if model.prefs.stereoPlaybackOptIn && model.pairState != .active && model.pairState != .standby {
                    Button("Stop Previous Pair") { model.disableStereoPair() }
                }
            } else if stereo.enabled {
                Text(stereo.status).font(.callout).fixedSize(horizontal: false, vertical: true)
                if stereo.profile != nil && stereo.position == nil {
                    MatchPicker(stereo: stereo).disabled(measurement.running)
                }
                HStack {
                    Button("Test Left") { stereo.play(.tone(.left), timing: model.speakerTiming) }
                    Button("Test Right") { stereo.play(.tone(.right), timing: model.speakerTiming) }
                    Button("Frequency Response…") { StudioToolsApp.controller.showResponse() }
                }.controlSize(.small).disabled(measurement.running)
                if model.speaker(.left)?.name == "Studio Display Speakers",
                   model.speaker(.right)?.name == "Studio Display XDR Speakers" {
                    timingSection
                } else if stereo.clicksPlaying && showTiming {
                    clickButton
                }
                DisclosureGroup("Apps on XDR only") {
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Keep Teams on XDR only", isOn: Binding(
                            get: { stereo.teamsOnXDROnly }, set: { stereo.setTeamsOnXDROnly($0) }
                        )).toggleStyle(.checkbox).font(.callout)
                        noteText("Choose System Default in Teams. Uncheck to use both displays and the selected EQ.")
                        ScrollView {
                            ForEach(stereo.apps.keys.sorted(), id: \.self) { id in
                                HStack {
                                    Text(stereo.apps[id] ?? id).lineLimit(1).help(id)
                                    Spacer()
                                    Button("Remove") { stereo.remove(id) }
                                        .accessibilityLabel("Remove \(stereo.apps[id] ?? id)")
                                }
                            }
                        }.frame(height: CGFloat(min(4, stereo.apps.count)) * 30)
                        Button("Add App…") { stereo.chooseApp() }
                    }.controlSize(.small).padding(.top, 6)
                }.font(.callout).disabled(measurement.running)
                if stereo.waitingForAudio && !measurement.running {
                    noteText("Waiting for stereo audio. If music is silent, allow StudioTools in Screen & System Audio Recording.")
                    privacyLink
                }
            } else {
                Text("Choose Studio Display XDR Speakers in Sound and System Default in Teams. Stereo uses system audio permission.").font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Launch at login", isOn: Binding(get: {
                stereo.login == .enabled || stereo.login == .requiresApproval
            }, set: { stereo.setLogin($0) }))
            .disabled(background.locationProblem != nil && stereo.login == .notRegistered)
            if stereo.login == .requiresApproval {
                Button("Allow in Login Items…") { background.openLoginItems() }.buttonStyle(.link)
            } else if background.locationProblem != nil {
                noteText("Move StudioTools to Applications before enabling Launch at login.")
            }
            if let problem = stereo.problem {
                Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var soundSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stereo speakers").font(.subheadline.weight(.semibold))
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: stateIcon).foregroundStyle(model.pairState == .active && !model.playbackNeedsStart ? Color.accentColor : .secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.playbackNeedsStart ? "Selected, stereo playback not started" : model.pairState.summary).font(.callout)
                    if let out = model.defaultOutputName, model.pairState != .active {
                        Text("Current output: \(out)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            if !model.pendingChanges.isEmpty { pendingBanner }
            pairButtons
            playbackNote

            if let reading = model.volumeReading {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(model.usesNative ? "Volume" : "Volume (both screens)").font(.callout)
                        Spacer()
                        Text(reading.muted ? "Muted" : percent(reading.level)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        Button { model.setMuted(!reading.muted) } label: {
                            Image(systemName: reading.muted ? "speaker.slash.fill" : "speaker.fill")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(reading.muted ? "Unmute" : "Mute")
                        Slider(value: Binding(get: { reading.level }, set: { model.setVolume($0) }), in: 0...1)
                            .accessibilityLabel(model.usesNative ? "StudioTools Stereo volume" : "Volume for both screens")
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    if model.usesNative {
                        noteText("Same volume as Control Center and the volume keys while StudioTools Stereo is the output.")
                    } else if reading.differs {
                        Text("The speakers are at different levels; moving the slider sets both.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Text("Test").font(.callout)
                Button { model.testChannel(.left) } label: { Label("Left", systemImage: "speaker.wave.1") }
                    .disabled(model.speaker(.left) == nil)
                Button { model.testChannel(.right) } label: { Label("Right", systemImage: "speaker.wave.1") }
                    .disabled(model.speaker(.right) == nil)
                Spacer()
            }
            .controlSize(.small)
            timingSection
            if model.pairState != .unassigned { backgroundSection }
            if !model.pendingChanges.isEmpty {
                Text(model.engineRoute != nil
                     ? "Tests play the current setup until you apply the changes."
                     : "Tests play the new setup.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if model.usesNative {
                noteText("Volume keys and Control Center work normally with StudioTools Stereo.")
            } else {
                volumeKeysRow
                if !model.nativeInstalled {
                    noteText("For Control Center volume and normal volume keys, install StudioToolsAudio.pkg (see the README).")
                }
            }
        }
    }

    private var clicksPlaying: Bool { stereo.clicksPlaying || model.clicksPlaying }

    private var clickButton: some View {
        Button {
            if stereo.clicksPlaying { stereo.stopClicks() }
            else if model.clicksPlaying { model.stopSyncClicks() }
            else if stereo.enabled { stereo.play(.click, timing: model.speakerTiming) }
            else { model.playSyncClick() }
        } label: {
            Label(clicksPlaying ? "Stop Sync Clicks" : "Play Sync Clicks",
                  systemImage: clicksPlaying ? "stop.fill" : "metronome")
        }
        .disabled(!clicksPlaying && model.plan == nil && model.engineRoute == nil)
        .accessibilityHint(clicksPlaying ? "Returns to normal playback" : "Repeats clicks on both displays until stopped")
    }

    private var microphoneSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Microphone", selection: $measurement.selected) {
                Text("Choose a mic").tag("")
                ForEach(measurement.inputs, id: \.uid) { input in
                    Text(input.name).tag(input.uid)
                }
                if !measurement.selected.isEmpty && !micAvailable {
                    Text("Disconnected").tag(measurement.selected)
                }
            }
            .disabled(measurement.running || stereo.position != nil)
            noteText("Place the mic near your listening position. Pause music and start at low volume.")
            if measurement.inputs.first(where: { $0.uid == measurement.selected })?.name.hasPrefix("Studio Display") == true {
                noteText("This mic is closer to one speaker, which can skew the result.")
            }
            if !measurement.running {
                Button("Measure Timing") { stereo.measure(timing: model.speakerTiming) }
                    .disabled(!micAvailable || clicksPlaying || stereo.position != nil)
            }
            if measurement.mode == .timing, let message = measurement.message {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if measurement.denied {
                Button("Open Microphone Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                }.buttonStyle(.link)
            }
        }
        .onAppear { measurement.refresh() }
    }

    private var micAvailable: Bool {
        measurement.inputs.contains { $0.uid == measurement.selected }
    }

    /// Manual delay of one screen so both play in step. Applies to playback and tests.
    private var timingSection: some View {
        DisclosureGroup(isExpanded: $showTiming) {
            VStack(alignment: .leading, spacing: 6) {
                if stereo.enabled {
                    microphoneSection
                    Divider()
                }
                Picker("Delay", selection: Binding(get: { model.delayedSide ?? timingSide }, set: { side in
                    timingSide = side
                    if model.speakerTiming.milliseconds > 0 { model.setSpeakerDelay(model.speakerTiming.milliseconds, side: side) }
                })) {
                    ForEach(Side.allCases, id: \.self) { side in
                        Text(model.speaker(side)?.name ?? "\(side.title) screen").tag(side)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(measurement.running)
                .labelsHidden()
                .accessibilityLabel("Screen to delay")
                HStack(spacing: 6) {
                    Slider(value: Binding(get: { model.speakerTiming.milliseconds }, set: { model.setSpeakerDelay($0, side: model.delayedSide ?? timingSide) }),
                           in: 0...SpeakerTiming.maxMilliseconds)
                        .accessibilityLabel("Delay in milliseconds")
                        .accessibilityValue(String(format: "%.1f milliseconds", model.speakerTiming.milliseconds))
                    Stepper(value: Binding(get: { model.speakerTiming.milliseconds }, set: { model.setSpeakerDelay($0, side: model.delayedSide ?? timingSide) }),
                            in: 0...SpeakerTiming.maxMilliseconds, step: SpeakerTiming.step) {
                        Text(String(format: "%.1f ms", model.speakerTiming.milliseconds)).font(.callout.monospacedDigit())
                    }
                    .accessibilityLabel("Fine delay, 0.1 millisecond steps")
                }
                .disabled(measurement.running)
                Text(model.timingSummary).font(.caption).foregroundStyle(.secondary)
                HStack {
                    clickButton
                    Button("Reset") { model.resetSpeakerTiming() }
                        .disabled(model.speakerTiming.milliseconds == 0)
                    Spacer()
                }
                .disabled(measurement.running)
                noteText("Start at low volume. Clicks repeat until stopped. Delay the earlier screen until you hear a single click.")
            }
            .controlSize(.small)
            .padding(.top, 4)
        } label: {
            HStack {
                Text("Speaker timing").font(.callout)
                Spacer()
                if model.delayedSide != nil {
                    Text(String(format: "%.1f ms", model.speakerTiming.milliseconds)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Background playback

    private var backgroundSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { background.isOn }, set: { setBackground($0) })) {
                Text("Keep playing when StudioTools quits").font(.callout)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(background.busy || (!background.isOn && background.locationProblem != nil))
            .accessibilityHint("Plays stereo from a background service that also switches to the screens' speakers if it stops working")
            backgroundStatus
            if let error = background.error { noteText(error).foregroundStyle(.red) }
        }
    }

    @ViewBuilder private var backgroundStatus: some View {
        switch background.phase {
        case .off:
            noteText(background.locationProblem ?? "Stereo keeps playing if the menu app quits or crashes. If playback stops working, sound moves to the screens' speakers at no louder a level. Adds StudioTools to Login Items.")
        case .needsApproval:
            VStack(alignment: .leading, spacing: 2) {
                noteText("Allow both StudioTools items in Login Items to finish. Until then, this app plays, and quitting it stops sound.")
                Button("Open Login Items…") { background.openLoginItems() }.buttonStyle(.link).font(.caption)
            }
        case .missing:
            noteText("macOS can't find the background services (was StudioTools moved?). This app plays for now. Turn this off and on again.")
        case .starting:
            noteText("Starting background playback…")
        case .notResponding:
            noteText("Background playback isn't responding. This app takes over once it lets go; until then, if StudioTools Stereo stays silent, sound moves to the speakers.")
        case .unguarded(let state):
            VStack(alignment: .leading, spacing: 2) {
                noteText(state == .playing ? "Playing from the background service, but its guardian isn't running, so a crash won't switch to the speakers." : "The guardian isn't running, so a crash won't switch to the speakers.")
                Button("Open Login Items…") { background.openLoginItems() }.buttonStyle(.link).font(.caption)
            }
        case .running(let state):
            switch state {
            case .pausedAfterCrashes:
                VStack(alignment: .leading, spacing: 4) {
                    noteText("Paused after stopping unexpectedly several times. Sound was moved to the speakers.")
                    Button("Start Again") { startAfterPause() }
                        .controlSize(.small)
                        .disabled(background.busy)
                }
            case .playing: noteText("Playing from the background service.")
            case .waiting: noteText("Waiting for StudioTools to release the screens…")
            case .idle, .stopping: noteText("On. Plays whenever StudioTools Stereo is the output.")
            }
        }
    }

    private var pendingBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Not applied yet", systemImage: "clock.arrow.circlepath")
                .font(.callout.weight(.semibold))
            ForEach(model.pendingChanges, id: \.self) { Text("• \($0)").font(.caption) }
            Button("Apply Changes") { model.applyPendingChanges() }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .accessibilityHint("Rebuilds the stereo pair with the new speaker setup")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var pairButtons: some View {
        switch model.pairState {
        case .off:
            Button("Play Stereo Through Both Screens") { model.enableStereoPair() }
                .buttonStyle(.borderedProminent)
        case .standby:
            HStack {
                Button(model.nativeInstalled && model.usesNative ? "Use StudioTools Stereo" : "Use Stereo Pair") { model.enableStereoPair() }.buttonStyle(.borderedProminent)
                Button(model.usesNative ? "Turn Off" : "Remove Pair") { model.disableStereoPair() }
            }
            if model.nativeInstalled && !model.usesNative { useNativeButton }
        case .active where model.playbackNeedsStart:
            HStack {
                Button("Start Stereo Playback") { model.enableStereoPair() }.buttonStyle(.borderedProminent)
                Button("Stop Stereo Pair") { model.disableStereoPair() }
            }
        case .active:
            Button("Stop Stereo Pair") { model.disableStereoPair() }
            if model.nativeInstalled && !model.usesNative { useNativeButton }
        case .unassigned, .speakersMissing:
            EmptyView()
        }
    }

    /// Moves an older aggregate pair to the native output (explicit; the volume
    /// starts at the native level, not louder).
    private var useNativeButton: some View {
        Button("Switch to StudioTools Stereo") { model.enableStereoPair() }
            .accessibilityHint("Uses the native output so Control Center and the volume keys work")
    }

    /// What the user needs to know about playback for the current state.
    @ViewBuilder private var playbackNote: some View {
        if model.pairState == .off || model.pairState == .standby {
            VStack(alignment: .leading, spacing: 2) {
                noteText("Left plays on both speakers of the left screen and Right on both speakers of the right screen. macOS asks once to let StudioTools use system audio (Screen & System Audio Recording). It only copies the sound to the speakers; nothing is recorded or saved.")
                privacyLink
            }
        } else if model.playbackNeedsStart {
            VStack(alignment: .leading, spacing: 2) {
                noteText("Until you start stereo playback, each screen plays only one of its speakers. Starting asks macOS once to let StudioTools use system audio.")
                privacyLink
            }
        } else if model.pairState == .active, model.engineRoute != nil, !model.receivingSound {
            VStack(alignment: .leading, spacing: 2) {
                noteText("Waiting for sound. If something is playing and you hear nothing, allow StudioTools under Screen & System Audio Recording.")
                privacyLink
            }
        }
    }

    private var privacyLink: some View {
        Button("Open Privacy Settings…") { openAudioCaptureSettings() }
            .buttonStyle(.link)
            .font(.caption)
            .accessibilityHint("Opens Screen & System Audio Recording in System Settings")
    }

    private func noteText(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func openAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private var stateIcon: String {
        switch model.pairState {
        case .active: return "hifispeaker.2.fill"
        case .standby, .off: return "hifispeaker.2"
        case .speakersMissing, .unassigned: return "exclamationmark.triangle"
        }
    }

    private var volumeKeysRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { model.prefs.volumeKeysEnabled }, set: { on in
                model.setVolumeKeysEnabled(on)
                if on && !keys.trusted { keys.requestPermission() }
                keys.refresh(enabled: on)
            })) {
                Text("Volume keys control the pair").font(.callout)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            Group {
                if model.prefs.volumeKeysEnabled && !keys.trusted {
                    HStack(spacing: 4) {
                        Text("Needs Accessibility permission.")
                        Button("Open Settings…") { keys.openAccessibilitySettings() }.buttonStyle(.link)
                    }
                } else {
                    Text("Only while the stereo pair is the output. Other outputs keep normal volume keys.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Setup

    private var setupSection: some View {
        DisclosureGroup(isExpanded: $showSetup) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Side.allCases, id: \.self) { side in sideRow(side) }
                HStack {
                    Button {
                        model.swapSides()
                    } label: { Label("Swap Left and Right", systemImage: "arrow.left.arrow.right") }
                    Spacer()
                }
                if let plan = model.plan {
                    Text(model.usesNative
                         ? "Left plays on both front speakers of the left screen, Right on both of the right screen (channels \(FanOutRoute(plan, source: .native).summary) of \(plan.totalOutputChannels)). StudioTools Stereo sets the volume; the left screen is the clock and the right is drift-corrected."
                         : "Left plays on both front speakers of the left screen, Right on both of the right screen (channels \(FanOutRoute(plan).summary) of \(plan.totalOutputChannels)). Left screen is the clock; right is drift-corrected.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 6)
            .controlSize(.small)
        } label: {
            Text("Screens and speakers").font(.subheadline.weight(.semibold))
        }
    }

    private func sideRow(_ side: Side) -> some View {
        let a = side == .left ? model.left : model.right
        return VStack(alignment: .leading, spacing: 4) {
            Text(side.title).font(.callout.weight(.medium))
            Picker("Screen", selection: Binding<DisplayKey?>(get: { a.display }, set: { model.assignDisplay($0, to: side) })) {
                Text("None").tag(DisplayKey?.none)
                ForEach(model.candidateDisplays) { d in Text(d.name).tag(DisplayKey?.some(d.key)) }
                if let k = a.display, !model.candidateDisplays.contains(where: { $0.key == k }) {
                    Text("Disconnected screen").tag(DisplayKey?.some(k))
                }
            }
            Picker("Speakers", selection: Binding<String?>(get: { a.speakerUID }, set: { model.assignSpeaker($0, to: side) })) {
                Text("None").tag(String?.none)
                ForEach(model.candidateSpeakers) { s in Text(s.name).tag(String?.some(s.uid)) }
                if let u = a.speakerUID, !model.candidateSpeakers.contains(where: { $0.uid == u }) {
                    Text("Disconnected speakers").tag(String?.some(u))
                }
            }
        }
    }

    private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    private func signedPercent(_ v: Double) -> String {
        let p = Int((v * 100).rounded())
        return p == 0 ? "0%" : (p > 0 ? "+\(p)%" : "\(p)%")
    }
}
