import Foundation

/// Suggests which screen is left/right and which speakers belong to each screen.
/// Suggestions are never applied silently; the app persists them only when the
/// user confirms or changes an assignment.
public enum PairingAdvisor {
    /// External screens that can change brightness, ordered left to right by arrangement.
    public static func candidateDisplays(_ displays: [DisplayInfo]) -> [DisplayInfo] {
        displays.filter { !$0.isBuiltin }.sorted { $0.originX < $1.originX }
    }

    /// Physical outputs (no aggregates, not the StudioTools Stereo virtual output).
    public static func candidateSpeakers(_ outputs: [AudioOutputInfo]) -> [AudioOutputInfo] {
        outputs.filter { !$0.isAggregate && $0.uid != NativeOutput.uid }
    }

    /// The speaker whose name is exactly "<display name> Speakers"; otherwise the
    /// unique output whose name starts with the display name. Returns nil when ambiguous.
    public static func speaker(for display: DisplayInfo, in outputs: [AudioOutputInfo]) -> AudioOutputInfo? {
        let speakers = candidateSpeakers(outputs)
        if let exact = speakers.first(where: { $0.name == "\(display.name) Speakers" }) { return exact }
        let prefixed = speakers.filter { $0.name.hasPrefix(display.name + " ") }
        return prefixed.count == 1 ? prefixed[0] : nil
    }

    public static func suggest(displays: [DisplayInfo], outputs: [AudioOutputInfo]) -> (left: SideAssignment, right: SideAssignment)? {
        let screens = candidateDisplays(displays)
        guard screens.count >= 2, let l = screens.first, let r = screens.last else { return nil }
        return (
            SideAssignment(display: l.key, speakerUID: speaker(for: l, in: outputs)?.uid),
            SideAssignment(display: r.key, speakerUID: speaker(for: r, in: outputs)?.uid)
        )
    }

    /// Fills unset fields of the stored assignment with suggestions; never replaces a user choice.
    public static func resolve(_ prefs: Preferences, displays: [DisplayInfo], outputs: [AudioOutputInfo]) -> (left: SideAssignment, right: SideAssignment) {
        let s = suggest(displays: displays, outputs: outputs)
        func merge(_ stored: SideAssignment, _ suggested: SideAssignment?) -> SideAssignment {
            var out = stored
            if out.display == nil { out.display = suggested?.display }
            if out.speakerUID == nil {
                if let key = out.display, let d = displays.first(where: { $0.key == key }) {
                    out.speakerUID = speaker(for: d, in: outputs)?.uid
                } else {
                    out.speakerUID = suggested?.speakerUID
                }
            }
            return out
        }
        return (merge(prefs.left, s?.left), merge(prefs.right, s?.right))
    }
}
