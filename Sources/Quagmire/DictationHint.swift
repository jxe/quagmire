import SwiftUI

/// A quiet reminder of the spoken list commands, shown while a recording
/// runs until the person has seen it in a dozen recordings or used the
/// commands a few times. Hosts can show it beside their own recording UI
/// and report finished recordings with `noteRecording(usedCommands:)`.
public struct DictationHint: View {
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Say \u{201C}bullet\u{201D} to start each item,")
            Text("\u{201C}sub bullet\u{201D} for one under it.")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    // Versioned: a new set of commands starts the count again, so someone
    // who used up the "next item" tip still sees the "bullet" one.
    static let recordingsKey = "quagmire.dictationHint.v2.recordings"
    static let commandUsesKey = "quagmire.dictationHint.v2.commandUses"
    static let recordingLimit = 12
    static let commandUseLimit = 3

    /// Whether the hint still has something to teach.
    @MainActor public static var isShown: Bool {
        let defaults = UserDefaults.standard
        return defaults.integer(forKey: recordingsKey) < recordingLimit
            && defaults.integer(forKey: commandUsesKey) < commandUseLimit
    }

    /// Counts a finished recording, and whether it used a list command.
    @MainActor public static func noteRecording(usedCommands: Bool) {
        let defaults = UserDefaults.standard
        defaults.set(defaults.integer(forKey: recordingsKey) + 1, forKey: recordingsKey)
        if usedCommands {
            defaults.set(defaults.integer(forKey: commandUsesKey) + 1, forKey: commandUsesKey)
        }
    }
}
