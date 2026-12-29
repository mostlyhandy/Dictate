import DictateCore
import SwiftUI

// Search only the names of settings. Personal terms, transcripts and accounts
// never enter the index. Dictionary and History have separate content filters.
struct SettingsMatch: Identifiable {
    enum Target: Hashable {
        case microphone, accessibility, globe, shortcuts, account, cleanup, privacy, metrics
        case voice, speed, replies, style, rules, restore, learning, saved, sync, backup
    }

    let pane: SettingsPane
    let title: String
    let target: Target?
    private let keywords: String
    var id: String { title }

    private init(_ pane: SettingsPane, _ title: String, _ target: Target?, _ keywords: String) {
        self.pane = pane
        self.title = title
        self.target = target
        self.keywords = "\(pane.rawValue) \(title) \(keywords)"
    }

    private static let index: [Self] = [
        .init(.general, "Microphone", .microphone, "setup permissions audio recording input speech recognition model"),
        .init(.general, "Accessibility", .accessibility, "setup permissions paste selection text access"),
        .init(.general, "Globe key", .globe, "setup keyboard fn function do nothing"),
        .init(.general, "Keyboard shortcuts", .shortcuts, "hotkeys fn shift option esc hands free double tap cancel edit selection dictate"),
        .init(.cleanup, "ChatGPT account", .account, "openai sign in sign out login logout plan"),
        .init(.cleanup, "Automatic cleanup", .cleanup, "automatically clean up dictation chatgpt"),
        .init(.cleanup, "Agent cleanup statistics", .metrics, "performance metrics latency timing retries recovery rejections failures fallback"),
        .init(.cleanup, "Privacy", .privacy, "what leaves this mac separate requests local offline audio data openai cursor context"),
        .init(.reading, "Voice", .voice, "preview aloud speech kokoro accent " + ReadVoice.allCases.map { "\($0.name) \($0.accent)" }.joined(separator: " ")),
        .init(.reading, "Reading speed", .speed, "playback voice rate slower faster"),
        .init(.reading, "T3 Code replies", .replies, "read aloud automatic agent reply"),
        .init(.styles, "Wording and tone", .style, "custom instructions cleanup agent message email clean tighten restructure as said friendlier professional"),
        .init(.styles, "App rules", .rules, "browser page title match order priority add remove"),
        .init(.styles, "Restore defaults", .restore, "reset styles"),
        .init(.dictionary, "Dictionary", nil, "words names terms vocabulary spelling add remove"),
        .init(.learning, "T3 corrections", .learning, "suggestions learn spelling pronunciation agent edits"),
        .init(.learning, "Saved Agent rules", .saved, "remember learned writing preferences corrections"),
        .init(.history, "History", nil, "dictations recent transcripts raw original copy clean again clear delete save keep retention expire privacy automatic removal"),
        .init(.devices, "Personal sync", .sync, "tailscale host pair link macs disconnect revoke merge"),
        .init(.devices, "Profile backup", .backup, "import export restore dictionary"),
        .init(.updates, "Updates", nil, "software version build alpha check download install automatic sparkle"),
        .init(.preview, "Preview profile", nil, "build revision import copy terms dictionary learning rules styles switch transfer"),
    ]

    static func results(for query: String) -> [Self] {
        let words = query.split { $0.isWhitespace || $0 == "-" }
        guard !words.isEmpty else { return [] }
        return index.filter { item in
            if Installation.current.isPreview {
                if item.pane == .devices || item.pane == .updates { return false }
            } else if item.pane == .preview { return false }
            return words.allSatisfy { item.keywords.localizedStandardContains(String($0)) }
        }
    }
}
