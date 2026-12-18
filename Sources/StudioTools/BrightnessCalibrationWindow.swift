import AppKit
import Combine
import StudioToolsCore
import SwiftUI

@MainActor
final class BrightnessCalibrationWindow: NSObject, NSWindowDelegate {
    private let model: DisplaysModel
    private var patterns: [NSWindow] = []
    private var controls: NSWindow?
    private var observation: AnyCancellable?

    init(model: DisplaysModel) {
        self.model = model
        super.init()
        observation = model.$brightnessTrial.sink { [weak self] trial in
            if trial == nil { self?.dismiss() }
        }
    }

    func show() {
        NSApp.activate()
        if let controls {
            controls.makeKeyAndOrderFront(nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Match brightness on both displays"
        alert.informativeText = """
        Turn off automatic brightness, True Tone and Night Shift first.

        Both screens will show light gray. The Studio Display starts at full brightness, then steps down to 75%, 50% and 25%. Adjust the XDR to match each time.

        Cancel restores your original settings. Saving links the screens at the Studio Display’s original brightness.
        """
        alert.addButton(withTitle: "Start Matching")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        model.refresh()
        guard let pair = model.calibrationScreens, let studio = screen(pair.studio),
              let xdr = screen(pair.xdr), studio.frame != xdr.frame else {
            model.message = "Use both Studio Displays as separate desktops to match brightness."
            return
        }
        model.beginBrightnessTrial()
        guard model.brightnessTrial != nil else { return }

        patterns = [studio, xdr].map { screen in
            let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.backgroundColor = NSColor(srgbRed: 0.8, green: 0.8, blue: 0.8, alpha: 1)
            window.hasShadow = false
            window.level = .floating
            window.hidesOnDeactivate = true
            window.isReleasedWhenClosed = false
            window.orderFront(nil)
            return window
        }
        let panel = NSWindow(contentViewController: NSHostingController(rootView: BrightnessCalibrationView(model: model)))
        panel.title = "Match brightness"
        panel.styleMask = [.titled, .closable]
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.setFrameTopLeftPoint(NSPoint(x: xdr.visibleFrame.midX - panel.frame.width / 2,
                                           y: xdr.visibleFrame.minY + panel.frame.height + 40))
        controls = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func screen(_ display: DisplayInfo) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.runtimeID
        }
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelBrightnessTrial()
    }

    private func dismiss() {
        controls?.delegate = nil
        controls?.orderOut(nil)
        controls = nil
        for window in patterns { window.orderOut(nil) }
        patterns = []
    }
}

struct BrightnessCalibrationView: View {
    @ObservedObject var model: DisplaysModel

    var body: some View {
        if let trial = model.brightnessTrial {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Studio Display at \(Int(trial.reference * 100))%").font(.headline)
                    Spacer()
                    Text("Step \(trial.step + 1) of \(BrightnessCalibration.levels.count)")
                }
                Text("Adjust the XDR until the gray looks equally bright on both screens.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Slider(value: Binding(get: { trial.setting }, set: { model.adjustTrialXDR(($0 * 100).rounded() / 100) }),
                           in: 0.01...1) { Text("XDR") }
                        .accessibilityLabel("XDR brightness")
                        .accessibilityValue(trial.setting.formatted(.percent.precision(.fractionLength(0))))
                    Text(trial.setting, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().frame(width: 48, alignment: .trailing)
                    Stepper("Adjust XDR by one percent", onIncrement: {
                        model.adjustTrialXDR(min(1, (trial.setting * 100 + 1).rounded() / 100))
                    }, onDecrement: {
                        model.adjustTrialXDR(max(0.01, (trial.setting * 100 - 1).rounded() / 100))
                    }).labelsHidden()
                }
                if let problem = model.trialProblem {
                    HStack {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Retry") { model.retryBrightnessStep() }
                    }.font(.callout)
                }
                Divider()
                HStack {
                    Button("Cancel") { model.cancelBrightnessTrial() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Back") { model.previousBrightnessStep() }.disabled(trial.step == 0)
                    Button(trial.isLast ? "Save and Link" : "Next") { model.acceptBrightnessStep() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 430)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
