import AppKit
import Charts
import StudioToolsCore
import SwiftUI

struct FrequencyResponseView: View {
    @ObservedObject var measurement: MicrophoneMeasurement
    @ObservedObject var stereo: StereoDisplays
    let model: DisplaysModel
    @State var choosingLevels = false
    @State var showVolume = false
    @State private var percentages = [10, 20, 30]
    private var levels: [Double] { percentages.map { Double($0) / 100 } }
    private var current: Int { Int(((stereo.currentVolume ?? 0) * 100).rounded(.down)) }
    private var available: Bool { measurement.inputs.contains { $0.uid == measurement.selected } }
    private var ready: Bool { available && stereo.enabled && !stereo.clicksPlaying && !model.clicksPlaying }

    private func labels(_ levels: [Double]) -> String {
        levels.map { "\(Int(($0 * 100).rounded()))%" }.joined(separator: ", ")
    }

    private var levelSetup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Volume-adaptive Auto-Match").font(.headline)
            Text("Pause music and calls. Set the Mac to your highest comfortable listening volume. The sweeps won’t go above it.")
            HStack(spacing: 18) {
                ForEach(0..<3, id: \.self) { i in
                    Stepper(value: $percentages[i], in: 5...100) {
                        Text("\(["Low", "Mid", "High"][i]) \(percentages[i])%").monospacedDigit()
                    }.fixedSize()
                }
                Spacer()
                Text("Current: \(current)%")
            }
            HStack {
                Text("Center the mic at ear level. Allow 35 seconds per position. Volume resets after each set.")
                Spacer()
                Button("Cancel") { choosingLevels = false }
                Button("Run Three Levels") {
                    stereo.matchStep(timing: model.speakerTiming, levels: levels)
                    if stereo.adaptiveSetup { choosingLevels = false; showVolume = true }
                }.buttonStyle(.borderedProminent)
                    .disabled(!ready || measurement.running || !AdaptiveMatch.validLevels(levels) || percentages[2] > current)
            }
            if !AdaptiveMatch.validLevels(levels) || percentages[2] > current {
                Text("Choose increasing levels at least 5 percentage points apart, up to the current Mac volume.").font(.callout)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var matching: some View {
        if let position = stereo.position {
            HStack {
                Text("Auto-Match · \(position + 1) of 3").font(.headline)
                Text(["Center the mic where you listen.", "Move the mic 15 cm (6 in) left of center.",
                      "Move the mic 15 cm (6 in) right of center."][position])
                Spacer()
                if !measurement.running {
                    Button("Cancel Setup") { stereo.cancelMatch() }
                    Button(["Measure Center", "Measure Left", "Measure Right & Apply"][position]) {
                        stereo.matchStep(timing: model.speakerTiming)
                    }.buttonStyle(.borderedProminent).disabled(!ready)
                }
            }
            Text(stereo.adaptiveSetup
                 ? "Each position uses \(labels(stereo.setupLevels)) with EQ off. Keep the mic at ear level."
                 : "Keep the same mic height, orientation and volume. All three positions use Original.")
                .font(.callout)
        } else if choosingLevels {
            levelSetup
        } else {
            if let profile = stereo.profile {
                MatchPicker(stereo: stereo, expanded: true).disabled(measurement.running)
                if !profile.supportsTargets {
                    Text("This profile only has speaker matching. Run Single Level or Adaptive EQ again to measure shared peaks.")
                        .font(.callout)
                } else {
                    Text(curveDescription).font(.callout)
                }
            }
            HStack {
                if let profile = stereo.profile {
                    Text(stereo.adaptive == nil ? "\(profile.stableBands) consistent bands" : "Adaptive · \(current)%")
                        .font(.callout)
                    Spacer()
                    if let adaptive = stereo.adaptive {
                        Menu("Verify at Center") {
                            ForEach(adaptive.anchors, id: \.volume) { anchor in
                                Button("Verify at \(Int((anchor.volume * 100).rounded()))%") {
                                    showVolume = false
                                    stereo.measure(timing: model.speakerTiming, mode: .response,
                                                   verify: true, verifyLevel: anchor.volume)
                                }.disabled(anchor.volume > (stereo.currentVolume ?? 0) + 0.00001)
                            }
                        }.fixedSize().disabled(!ready || !stereo.matched)
                    } else {
                        Button("Verify at Center") { stereo.measure(timing: model.speakerTiming, mode: .response, verify: true) }
                            .disabled(!ready || !stereo.matched)
                    }
                    Button("Single Level") { stereo.matchStep(timing: model.speakerTiming) }.disabled(!ready)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Auto-Match").font(.headline)
                        Text("Start at ear level in the center. Two more positions help identify repeatable differences.")
                            .font(.callout)
                    }
                    Spacer()
                    Button("Match Speakers") { stereo.matchStep(timing: model.speakerTiming) }
                        .buttonStyle(.borderedProminent).disabled(!ready)
                }
                Button("Adaptive EQ…") {
                    let high = max(15, min(100, current))
                    percentages = [high / 3, 2 * high / 3, high]
                    choosingLevels = true
                }.disabled(!ready)
            }.disabled(measurement.running)
            if let profile = stereo.profile, !measurement.running {
                if let check = stereo.verification, measurement.selected == profile.microphone {
                    Text(String(format: "Center at %.0f%% · Mean gap: %.1f dB Original → %.1f dB %@. %d of %d bands within ±1.5 dB.",
                                (stereo.verificationLevel ?? profile.volume) * 100, check.before, check.after, stereo.curve.rawValue, check.withinTarget, check.total))
                        .fontWeight(.medium)
                    if check.after >= check.before {
                        Text("Matching didn’t reduce the average gap. Switch to Original or repeat the measurements.")
                    }
                } else if let adaptive = stereo.adaptive {
                    Text("Verify at \(labels(adaptive.anchors.map(\.volume))). Levels above the current volume are disabled. Volume resets afterward.").font(.callout)
                } else {
                    Text("Verify at the original center position and \(Int((profile.volume * 100).rounded()))% volume.")
                        .font(.callout)
                }
            }
        }
    }

    private var curveDescription: String {
        if stereo.curve.shapesTone && stereo.sharedCuts == 0 {
            return "No shared peaks need trimming at this volume. This setting sounds the same as Matched."
        }
        switch stereo.curve {
        case .original: return "Bypasses speaker matching and tonal correction. Speaker timing stays active."
        case .matched: return "Reduces differences between the displays without changing their shared tone."
        case .balanced: return "Softens shared peaks while keeping some bass warmth and a gentle treble roll-off."
        case .reference: return "Trims shared peaks toward a flat response from 100 Hz to 8 kHz. Dips stay unboosted."
        case .warm: return "Preserves more bass and softens the upper frequencies."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Microphone", selection: $measurement.selected) {
                    Text("Choose a mic").tag("")
                    ForEach(measurement.inputs, id: \.uid) { input in Text(input.name).tag(input.uid) }
                    if !measurement.selected.isEmpty && !available {
                        Text("Disconnected").tag(measurement.selected)
                    }
                }
                .disabled(measurement.running || stereo.position != nil)
                Spacer()
                if measurement.running {
                    ProgressView().controlSize(.small)
                    Button("Cancel Measurement") { measurement.cancel() }
                } else if stereo.position == nil && !choosingLevels {
                    Button(measurement.response == nil ? "Measure Response" : "Measure Again") {
                        showVolume = false
                        stereo.measure(timing: model.speakerTiming, mode: .response)
                    }
                    .disabled(!ready)
                }
            }
            if !stereo.enabled || stereo.clicksPlaying || model.clicksPlaying {
                Text("Turn on Stereo Displays and stop any sync clicks before measuring.")
            } else if measurement.inputs.isEmpty {
                Text("No audio inputs found. Connect a microphone and reopen this window.")
            } else if measurement.inputs.first(where: { $0.uid == measurement.selected })?.name.hasPrefix("Studio Display") == true {
                Text("A display mic sits closer to one speaker. For a fair comparison, use a mic at your listening position.")
            } else if !choosingLevels && !stereo.adaptiveSetup {
                Text("Keep the mic near your ears. Pause other audio, turn off automatic mic gain and start at low volume.")
            }
            if measurement.mode == .response, let message = measurement.message {
                Text(message).fontWeight(.medium)
            }
            if let problem = stereo.problem { Text(problem) }
            if measurement.denied {
                Button("Open Microphone Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            Divider()
            matching
            Divider()
            if !stereo.volumeCurves.isEmpty && measurement.response != nil {
                Picker("Results", selection: $showVolume) {
                    Text("Volume Response").tag(true)
                    if measurement.response != nil { Text("Last Sweep").tag(false) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if !stereo.volumeCurves.isEmpty && (showVolume || measurement.response == nil) {
                VolumeResponsePlot(curves: stereo.volumeCurves)
            } else if let result = measurement.response {
                Text("Last measurement · \(measurement.responseCurve.rawValue)").font(.callout)
                ResponsePlot(result: result)
            } else {
                Spacer()
                if choosingLevels || stereo.adaptiveSetup {
                    ContentUnavailableView("Three levels at each position", systemImage: "waveform.path", description:
                        Text("Measure at center, then 6 inches left and right. After the center pass, compare the three curves before continuing."))
                        .frame(maxWidth: .infinity)
                } else {
                    ContentUnavailableView("Compare the two displays", systemImage: "waveform.path", description:
                        Text("Four sweeps alternate between the Studio Display and XDR over 11 seconds. You’ll see which frequencies sound louder on each side."))
                        .frame(maxWidth: .infinity)
                }
                Spacer()
            }
            Divider()
            Text("Results include the room and mic. Auto-Match saves the profile and center differences locally. No audio is saved.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(22)
        .frame(minWidth: 760, minHeight: 620)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            if let window = event.object as? NSWindow, window.identifier?.rawValue == "StudioTools.Response" {
                if measurement.mode == .response { measurement.cancel() }
                choosingLevels = false
                stereo.cancelMatch()
            }
        }
    }
}

private extension View {
    func decibelAxis() -> some View {
        chartYAxis {
            AxisMarks(position: .leading) { tick in
                AxisGridLine()
                AxisTick()
                if let value = tick.as(Double.self) {
                    AxisValueLabel {
                        Text("\(value, format: .number.precision(.fractionLength(0...2))) dB")
                            .monospacedDigit().fixedSize()
                    }
                }
            }
        }
    }
}

private struct VolumeResponsePlot: View {
    let curves: [(level: Double, bands: [Int: Double])]
    @Environment(\.colorScheme) private var scheme
    private let frequencies = FrequencyResponse.frequencies.filter { (100...8000).contains($0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Center position · XDR minus Studio Display before EQ").font(.headline)
            Chart {
                RuleMark(y: .value("Equal", 0)).foregroundStyle(.secondary)
                ForEach(curves.indices, id: \.self) { i in
                    let curve = curves[i]
                    let label = "\(Int((curve.level * 100).rounded()))%"
                    let valid = frequencies.indices.filter { curve.bands[frequencies[$0]] != nil }
                    ForEach(Array(valid.enumerated()), id: \.element) { ordinal, index in
                        if let value = curve.bands[frequencies[index]] {
                            LineMark(x: .value("Band", index), y: .value("Gap", value),
                                     series: .value("Segment", "\(label)-\(index - ordinal)"))
                                .foregroundStyle(by: .value("Volume", label))
                                .symbol(by: .value("Volume", label))
                                .accessibilityLabel("\(label) at \(frequencies[index]) Hz")
                                .accessibilityValue(String(format: "%+.1f dB", value))
                        }
                    }
                }
            }
            .chartForegroundStyleScale(range: scheme == .dark ? [Color.cyan, .yellow, .pink] : [Color.indigo, .teal, .pink])
            .chartXScale(domain: -0.8...19.8)
            .chartXAxis {
                AxisMarks(values: [0, 3, 6, 9, 12, 15, 17, 19]) { tick in
                    AxisGridLine()
                    if let index = tick.as(Int.self), frequencies.indices.contains(index) {
                        AxisValueLabel(anchor: .top) { Text(String(frequencies[index])).fixedSize() }
                    }
                }
            }
            .decibelAxis()
            .chartXAxisLabel("Frequency (Hz)", alignment: .center)
            Text("Above zero: XDR louder. Below zero: Studio Display louder. Separation between lines shows how the balance changes with volume.")
                .font(.callout)
        }
    }
}

struct MatchPicker: View {
    @ObservedObject var stereo: StereoDisplays
    var expanded = false

    private var picker: some View {
        Picker("Target Curve", selection: Binding(get: { stereo.curve }, set: { stereo.selectCurve($0) })) {
            ForEach(TargetCurve.allCases, id: \.self) { target in
                Text(target.rawValue).tag(target)
                    .disabled(target.shapesTone && stereo.profile?.supportsTargets != true)
            }
        }
    }

    var body: some View {
        if expanded { picker.pickerStyle(.segmented) }
        else { picker.pickerStyle(.menu) }
    }
}

struct ResponsePlot: View {
    let result: FrequencyResponse.Result
    enum Display: String, CaseIterable { case curves = "Both displays", difference = "Difference", values = "Values" }
    @State var display: Display = .curves
    @Environment(\.colorScheme) private var scheme
    private var left: Color { scheme == .dark ? .cyan : Color(red: 0, green: 0.33, blue: 0.68) }
    private var right: Color { scheme == .dark ? Color(red: 1, green: 0.58, blue: 0.76) : Color(red: 0.68, green: 0.1, blue: 0.35) }
    private let frequencies = FrequencyResponse.frequencies

    private func comparison(_ delta: Double) -> String {
        if abs(delta) < 0.05 { return "Within 0.1 dB" }
        return String(format: "%@ +%.1f dB", delta > 0 ? "XDR" : "Studio Display", abs(delta))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 32) {
                metric("Mean difference", comparison(result.meanDifference))
                if let peak = result.largest {
                    metric("Largest gap at \(peak.id) Hz", comparison(peak.difference))
                }
                Spacer()
                metric("Usable bands", "\(result.bands.count) of \(frequencies.count)")
            }
            HStack {
                Label("Studio Display · L", systemImage: "circle.fill").foregroundStyle(left)
                Label("XDR · R", systemImage: "square.fill").foregroundStyle(right)
                Spacer()
                Picker("View", selection: $display) {
                    ForEach(Display.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if display == .values {
                Table(result.bands) {
                    TableColumn("Frequency") { Text("\($0.id) Hz") }
                    TableColumn("Studio Display") { Text(String(format: "%+.1f dB", $0.left)) }
                    TableColumn("XDR") { Text(String(format: "%+.1f dB", $0.right)) }
                    TableColumn("XDR − Studio") { Text(String(format: "%+.1f dB", $0.difference)) }
                }.monospacedDigit()
            } else {
                graph
            }
            Text(display == .difference
                 ? "Above zero: XDR louder. Below zero: Studio Display louder. Each bar compares one band."
                 : "Relative dB. Zero is the shared average from 500 Hz to 2 kHz. The mean difference weights each measured band equally.")
                .font(.callout)
            if result.bands.count < frequencies.count {
                Text("Gaps mark bands that were too quiet or varied by more than 3 dB between runs.").font(.callout)
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.callout)
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
        }
    }

    private var graph: some View {
        let difference = display == .difference
        let bound = result.bands.reduce(0.0) { value, band in
            max(value, difference ? abs(band.difference) : max(abs(band.left), abs(band.right)))
        }
        let limit = max(3, ceil((bound + 0.1) / 3) * 3)
        return Chart {
            RuleMark(y: .value("Zero", 0)).foregroundStyle(.secondary)
            ForEach(Array(result.bands.enumerated()), id: \.element.id) { ordinal, band in
                let index = frequencies.firstIndex(of: band.id) ?? ordinal
                // The series changes after each missing band so no line bridges a gap.
                let segment = index - ordinal
                if difference {
                    RectangleMark(xStart: .value("Start", Double(index) - 0.36),
                                  xEnd: .value("End", Double(index) + 0.36),
                                  yStart: .value("Bottom", min(0, band.difference)),
                                  yEnd: .value("Top", max(0, band.difference)))
                        .foregroundStyle(band.difference < 0 ? left : right)
                        .accessibilityLabel("\(band.id) Hz")
                        .accessibilityValue(comparison(band.difference))
                } else {
                    LineMark(x: .value("Band", index), y: .value("Studio Display", band.left),
                             series: .value("Speaker", "L\(segment)"))
                        .foregroundStyle(left).symbol(.circle).symbolSize(26)
                        .accessibilityLabel("Studio Display at \(band.id) Hz")
                    LineMark(x: .value("Band", index), y: .value("XDR", band.right),
                             series: .value("Speaker", "R\(segment)"))
                        .foregroundStyle(right).symbol(.square).symbolSize(24)
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 3]))
                        .accessibilityLabel("XDR at \(band.id) Hz")
                }
            }
        }
        .chartXScale(domain: -0.8...26.8)
        .chartYScale(domain: -limit...limit)
        .decibelAxis()
        .chartXAxis {
            AxisMarks(values: [0, 2, 4, 7, 10, 12, 14, 17, 20, 23, 26]) { tick in
                AxisGridLine()
                if let index = tick.as(Int.self), frequencies.indices.contains(index) {
                    let hz = frequencies[index]
                    AxisValueLabel(anchor: .top) { Text(hz >= 1000 ? "\(hz / 1000)k" : String(hz)).fixedSize() }
                }
            }
        }
        .chartXAxisLabel("Frequency (Hz) · one-third octave", alignment: .center)
    }
}
