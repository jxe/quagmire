import SwiftUI

/// A quiet reminder of the spoken list commands, shown while a recording
/// runs until the person has seen it in a dozen recordings or used the
/// commands a few times. Hosts can show it beside their own recording UI
/// and report finished recordings with `noteRecording(usedCommands:)`.
public struct DictationHint: View {
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Say \u{201C}next item\u{201D} to start a new line,")
            Text("\u{201C}next item indented\u{201D} or \u{201C}next item out\u{201D} to change level.")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    static let recordingsKey = "quagmire.dictationHint.recordings"
    static let commandUsesKey = "quagmire.dictationHint.commandUses"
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
