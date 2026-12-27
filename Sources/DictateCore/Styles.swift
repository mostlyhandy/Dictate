import AppKit

/// How cleanup should sound for the target app.
public enum DictationStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case agent = "Agent", message = "Message", email = "Email"
    public var id: Self { self }
}

/// "When the app or page title contains `match`, use `style`." First match wins.
public struct StyleRule: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var match: String
    public var style: DictationStyle
    public init(match: String, style: DictationStyle) { self.match = match; self.style = style }
}

/// How far cleanup may move away from the original words. Clean is today's cleanup.
public enum Wording: String, Codable, CaseIterable, Identifiable, Sendable {
    case clean = "Clean", tighten = "Tighten", restructure = "Restructure"
    public var id: Self { self }
}

public enum Tone: String, Codable, CaseIterable, Identifiable, Sendable {
    case asSaid = "As Said", friendlier = "Friendlier", professional = "Professional"
    public var id: Self { self }
}

public struct StyleSettings: Codable, Equatable, Sendable {
    public var instructions: [String: String]
    public var rules: [StyleRule]
    /// Keyed by style name like `instructions`; a missing entry is Clean and As Said.
    public var wording: [String: Wording] = [:]
    public var tone: [String: Tone] = [:]

    public static let defaults = StyleSettings(instructions: [
        DictationStyle.agent.rawValue: "",
        DictationStyle.message.rawValue: """
            This is a chat message to people (Slack, Signal, Messages). Keep it conversational, in the speaker’s own voice. \
            Plain sentences and short paragraphs; no headings, and no numbered list unless the speaker announces items. \
            A one-sentence message gets no trailing period. Don't add a greeting or sign-off the speaker didn’t include.
            """,
        DictationStyle.email.rawValue: """
            This is an email. Use full sentences and paragraphs with complete punctuation. \
            Keep a greeting or sign-off the speaker says, each on its own line, but never add one. \
            Keep the speaker’s voice; don't make it stiff or formal.
            """,
    ], rules: [
        StyleRule(match: "Slack", style: .message), StyleRule(match: "Signal", style: .message),
        StyleRule(match: "Messages", style: .message), StyleRule(match: "Mail", style: .email),
    ])

    public func instructions(for style: DictationStyle) -> String {
        (instructions[style.rawValue] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func rewrite(for style: DictationStyle) -> Rewrite {
        Rewrite(wording: wording[style.rawValue] ?? .clean, tone: tone[style.rawValue] ?? .asSaid)
    }

    public func style(for target: DictationTarget) -> DictationStyle {
        let haystacks = [target.appName, target.pageTitle].compactMap { $0?.lowercased() }
        for rule in rules {
            let needle = rule.match.trimmingCharacters(in: .whitespaces).lowercased()
            if !needle.isEmpty, haystacks.contains(where: { $0.contains(needle) }) { return rule.style }
        }
        return .agent
    }
}

extension StyleSettings {
    private enum CodingKeys: String, CodingKey { case instructions, rules, wording, tone }
    // styles.json written before wording and tone existed must still load.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        instructions = try values.decode([String: String].self, forKey: .instructions)
        rules = try values.decode([StyleRule].self, forKey: .rules)
        wording = try values.decodeIfPresent([String: Wording].self, forKey: .wording) ?? [:]
        tone = try values.decodeIfPresent([String: Tone].self, forKey: .tone) ?? [:]
    }
}

/// The app in front when Fn went down.
public struct DictationTarget: Equatable, Sendable {
    public var appName: String?
    public var bundleID: String?
    /// Only read for browsers, where the tab title is the only way to tell Slack from anything else.
    /// Other apps' window titles are thread or file names, which would match rules by accident.
    public var pageTitle: String?
    public var pid: pid_t?
    public init(appName: String?, bundleID: String?, pageTitle: String? = nil, pid: pid_t? = nil) {
        self.appName = appName; self.bundleID = bundleID; self.pageTitle = pageTitle; self.pid = pid
    }

    static let browsers: Set<String> = ["com.apple.Safari", "net.imput.helium", "app.zen-browser.zen", "com.brave.Browser",
        "com.google.Chrome", "company.thebrowser.Browser", "org.mozilla.firefox", "com.microsoft.edgemac"]

    @MainActor static func currentApp() -> DictationTarget {
        guard let app = NSWorkspace.shared.frontmostApplication else { return DictationTarget(appName: nil, bundleID: nil) }
        return DictationTarget(appName: app.localizedName, bundleID: app.bundleIdentifier, pid: app.processIdentifier)
    }

    func readingPageTitle() async -> DictationTarget {
        var target = self
        if let id = bundleID, Self.browsers.contains(id), let pid {
            target.pageTitle = await TextAccessibility.shared.pageTitle(pid: pid)
        }
        return target
    }

    @MainActor public static func frontmost() async -> DictationTarget {
        await currentApp().readingPageTitle()
    }
}
