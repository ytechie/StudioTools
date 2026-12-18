import AppKit
import ApplicationServices
import StudioToolsCore

/// Optional: lets the keyboard volume keys drive the stereo pair. Only active
/// after the user turns it on and grants Accessibility; keys are consumed only
/// while the StudioTools pair is the selected output.
@MainActor
final class VolumeKeysController: ObservableObject {
    @Published private(set) var trusted = false
    @Published private(set) var running = false

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var consumedDown: Set<Int> = []
    var handler: ((SharedVolume.Key) -> Bool)?

    /// Checks permission without prompting.
    func refresh(enabled: Bool) {
        trusted = AXIsProcessTrusted()
        if enabled && trusted { start() } else if !enabled || !trusted { stop() }
    }

    /// User turned the feature on: show the system permission prompt if needed.
    func requestPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        trusted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func start() {
        guard tap == nil else { return }
        let mask = CGEventMask(1 << 14) // NSEvent.EventType.systemDefined
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, refcon in
            let me = Unmanaged<VolumeKeysController>.fromOpaque(refcon!).takeUnretainedValue()
            return MainActor.assumeIsolated { me.handle(type: type, event: event) }
        }, userInfo: refcon) else { running = false; return }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        running = true
    }

    private func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        tap = nil
        source = nil
        running = false
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return Unmanaged.passUnretained(event) }
        let code = (ns.data1 & 0xFFFF_0000) >> 16
        let isDown = ((ns.data1 & 0xFF00) >> 8) == 0xA
        let key: SharedVolume.Key
        switch code {
        case 0: key = .up // NX_KEYTYPE_SOUND_UP
        case 1: key = .down // NX_KEYTYPE_SOUND_DOWN
        case 7: key = .mute // NX_KEYTYPE_MUTE
        default: return Unmanaged.passUnretained(event)
        }
        if isDown {
            guard handler?(key) == true else { return Unmanaged.passUnretained(event) }
            consumedDown.insert(code)
            return nil
        }
        return consumedDown.remove(code) != nil ? nil : Unmanaged.passUnretained(event)
    }
}
