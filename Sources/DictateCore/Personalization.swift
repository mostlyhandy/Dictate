import Foundation
import Synchronization

public enum Topic: String, Codable, CaseIterable, Sendable {
    case photography = "Photography", development = "Development", browser = "Browser", general = "All Agent dictations"

    static func infer(_ text: String) -> Topic {
        if text.contains(/(?i)\b(photography|photos?|portraits?|culling|lightroom|aftershoot|evoto|retouching|filmstrip|parity)\b/) { return .photography }
        if text.contains(/(?i)\b(browser|bookmarks?|extensions?|cookies|tabs?)\b/) { return .browser }
        if text.contains(/(?i)\b(code|app|git|repo|branch|build|tests?|deploy|software|agents?|cli|swift)\b/) { return .development }
        return .general
    }
}

/// Fixed instructions only. Never interpolate text from a sent message as an instruction.
public enum WritingPreference: String, Codable, CaseIterable, Sendable {
    case contractions, casual, noPeriod, noDash
    case maybe, iThink, iGuess, iFeel, ifPossible, kindOf, sortOf, iMean

    var phrase: String? {
        switch self {
        case .maybe: "maybe"
        case .iThink: "I think"
        case .iGuess: "I guess"
        case .iFeel: "I feel like"
        case .ifPossible: "if possible"
        case .kindOf: "kind of"
        case .sortOf: "sort of"
        case .iMean: "I mean"
        default: nil
        }
    }

    public var instruction: String {
        switch self {
        case .contractions: "Use conversational contractions where they fit."
        case .casual: "Prefer casual wording over formal phrasing."
        case .noPeriod: "Omit the final period on a single sentence."
        case .noDash: "Avoid em dashes. Use commas or separate sentences."
        default: "Keep “\(phrase ?? "")” when spoken, even if it sounds like filler."
        }
    }

    static let contractionPairs = ["i am": "i'm", "we are": "we're", "you are": "you're", "it is": "it's",
                               "that is": "that's", "i will": "i'll", "we will": "we'll", "i would": "i'd",
                               "do not": "don't", "cannot": "can't", "does not": "doesn't"]
    static let informal = ["utilize": "use", "assist": "help", "regarding": "about", "approximately": "about",
                           "going to": "gonna", "want to": "wanna", "kind of": "kinda", "in order to": "to"]
}

public enum LearnedRule: Hashable, Codable, Sendable {
    case pronunciation(heard: String, spelling: String, topic: Topic)
    case writing(WritingPreference)

    public var label: String {
        switch self {
        case let .pronunciation(heard, spelling, _): "\(heard) → \(spelling)"
        case let .writing(preference): preference.instruction
        }
    }
    public var scope: String {
        switch self {
        case let .pronunciation(_, _, topic): topic.rawValue
        case .writing: "Agent · Clean, As Said"
        }
    }

    // Validation runs for each profile read and exchange. Cache only checked pairs,
    // never the surrounding dictation. The bounded cache is process-local.
    private static let validated = Mutex<Set<LearnedRule>>([])

    var valid: Bool {
        guard case let .pronunciation(heard, spelling, _) = self else { return true }
        guard heard.utf8.count <= 160, spelling.utf8.count <= 160 else { return false }
        if Self.validated.withLock({ $0.contains(self) }) { return true }
        guard Self.safePair(heard, spelling), heard == heard.lowercased(), heard != spelling.lowercased() else { return false }
        let x = heard.filter(\.isLetter), y = spelling.lowercased().filter(\.isLetter)
        guard x.difference(from: y).count <= max(2, max(x.count, y.count) / 2) else { return false }
        Self.validated.withLock { cache in
            if cache.count >= 1024 { cache.removeAll() }
            cache.insert(self)
        }
        return true
    }

    static func safePair(_ heard: String, _ spelling: String) -> Bool {
        let blocked: Set<String> = ["full", "send", "stop", "yes", "no", "allow", "deny", "cancel", "wait",
            "approved", "permission", "confirm", "execute", "run", "disable", "enable", "remove", "all"]
        for phrase in [heard, spelling] {
            let words = phrase.split(separator: " ")
            guard (3...40).contains(phrase.count), (1...3).contains(words.count),
                  words.joined(separator: " ") == phrase,
                  words.allSatisfy({ $0.allSatisfy(\.isLetter) && !blocked.contains($0.lowercased()) }) else { return false }
        }
        return spelling.contains(where: \.isUppercase) && DictationQuality.risk(raw: heard, reply: spelling) == nil
    }
}

public struct Personalization: Codable, Equatable, Sendable {
    public private(set) var rules: [LearnedRule] = []
    public init() {}

    mutating func accept(_ rule: LearnedRule) {
        guard rule.valid, !rules.contains(rule) else { return }
        if case let .pronunciation(heard, _, topic) = rule {
            rules.removeAll {
                guard case let .pronunciation(old, _, scope) = $0 else { return false }
                return old == heard && scope == topic
            }
        }
        rules.append(rule)
    }

    mutating func remove(_ rule: LearnedRule) { rules.removeAll { $0 == rule } }

    func instructions(addingTo style: String, rewrite: Rewrite) -> String {
        guard rewrite == Rewrite() else { return style }
        let preferences = rules.compactMap { rule -> String? in
            // The final period is a local decision over the entire result. Giving this
            // instruction to the cleaner can remove punctuation from multi-sentence text.
            guard case let .writing(pref) = rule, pref != .noPeriod else { return nil }
            return pref.instruction
        }
        return ([style] + preferences).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func needsCleanup(_ raw: String) -> Bool {
        guard !rules.isEmpty else { return false }
        let words = " " + Self.normalized(raw) + " "
        func includes(_ phrase: String) -> Bool { words.contains(" " + phrase + " ") }
        return (rules.contains(.writing(.contractions)) && WritingPreference.contractionPairs.keys.contains(where: includes))
            || (rules.contains(.writing(.casual)) && WritingPreference.informal.keys.contains(where: includes))
            || (rules.contains(.writing(.noDash)) && raw.contains("—"))
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    func corrected(_ raw: String) -> String { correction(raw).text }

    static func restoring(_ matched: [String: String], in text: String) -> String {
        applying(matched, to: text).text
    }

    private typealias Correction = (text: String, matched: [String: String])

    /// A topic-specific correction wins over a general correction.
    private func correction(_ raw: String) -> Correction {
        guard !rules.isEmpty else { return (raw, [:]) }
        let topic = Topic.infer(raw)
        var aliases: [String: String] = [:]
        for rule in rules {
            guard case let .pronunciation(heard, spelling, scope) = rule,
                  scope == topic || scope == .general else { continue }
            if scope == topic || aliases[heard] == nil { aliases[heard] = spelling }
        }
        return Self.applying(aliases, to: raw)
    }

    /// Apply once at word boundaries. Don't rewrite parts of identifiers, paths or addresses.
    private static func applying(_ aliases: [String: String], to raw: String) -> Correction {
        guard !aliases.isEmpty else { return (raw, [:]) }
        // Skip mixed spellings and avoid expanding a name twice (e.g. Luminar → Luminar AI).
        let spoken = " " + Self.normalized(raw) + " "
        let eligible = aliases.filter { !spoken.contains(" " + $0.value.lowercased() + " ") }
        guard !eligible.isEmpty else { return (raw, [:]) }
        var matched: [String: String] = [:]
        let words = raw.matches(of: /[\p{L}\p{N}_'’-]+/)
        var result = "", start = raw.startIndex
        for i in words.indices where words[i].range.lowerBound >= start {
            let lower = words[i].range.lowerBound
            if lower != raw.startIndex {
                let prev = raw[raw.index(before: lower)]
                guard prev.isWhitespace || "([,".contains(prev) else { continue }
            }
            for end in stride(from: min(i + 2, words.count - 1), through: i, by: -1) {
                let upper = words[end].range.upperBound
                let heard = raw[lower..<upper].lowercased()
                guard let spelling = eligible[heard] else { continue }
                if upper != raw.endIndex {
                    let next = raw[upper]
                    guard next.isWhitespace || ").,!?;:]”\"".contains(next) else { continue }
                    if next == ".", let following = raw[raw.index(after: upper)...].first, !following.isWhitespace { continue }
                }
                result += raw[start..<lower] + spelling
                matched[heard] = spelling
                start = upper
                break
            }
        }
        guard !matched.isEmpty else { return (raw, [:]) }
        result += raw[start...]
        guard AgentEdits.literals(raw) == AgentEdits.literals(result),
              DictationQuality.risk(raw: raw, reply: result) == nil else { return (raw, [:]) }
        return (result, matched)
    }

    func finish(_ text: String, context: CursorContext? = nil) -> String {
        var output = text
        // Only contract simple prose openings. Leave quotes, code, emphasized capitals,
        // sentence-final auxiliaries and less predictable constructions to the cleaner.
        if rules.contains(.writing(.contractions)),
           !text.contains(where: { "`\"“”/\\<>={}[]".contains($0) }),
           let match = text.firstMatch(of: /^(?:(?:I think|I guess|Maybe) )?(I am|[Ww]e are|[Yy]ou are|[Ii]t is|[Tt]hat is) (?=\p{Ll})/),
           let contracted = WritingPreference.contractionPairs[match.1.lowercased()] {
            let replacement = match.1.first?.isUppercase == true ? contracted.prefix(1).uppercased() + contracted.dropFirst() : contracted
            output.replaceSubrange(match.1.startIndex..<match.1.endIndex, with: replacement)
        }
        let standalone = context.map { $0.before.allSatisfy(\.isWhitespace) && $0.after.allSatisfy(\.isWhitespace) } ?? true
        if standalone, rules.contains(.writing(.noPeriod)), Self.simplePeriod(output) { output.removeLast() }
        return AgentEdits.literals(output) == AgentEdits.literals(text) ? output : text
    }

    static func simplePeriod(_ text: String) -> Bool {
        text.last == "." && !text.dropLast().contains(where: { ".!?\n".contains($0) }) &&
            text.dropLast().last?.isLetter == true && text.split(separator: " ").count >= 3
    }

    /// Headless checks, History and the live pipeline share the exact same opt-in rules.
    @MainActor public func clean(_ raw: String, style: DictationStyle, context: CursorContext?,
                                cleaner: any TranscriptCleaner, prompt: CleanupPrompt, dictionary: [String],
                                instructions: String, rewrite: Rewrite) async -> CleanupResult {
        let source: Correction = style == .agent ? correction(raw) : (raw, [:])
        // An approved spelling supersedes conflicting hints only for this request.
        var vocabulary = dictionary
        if !source.matched.isEmpty {
            let spellings = Set(source.matched.values)
            let replaced = Set(source.matched.keys).union(spellings.map { $0.lowercased() })
            vocabulary.removeAll { replaced.contains($0.lowercased()) }
            vocabulary += spellings.sorted()
        }
        let styleText = style == .agent ? self.instructions(addingTo: instructions, rewrite: rewrite) : instructions
        let result = await PassageCleanup.run(source.text, style: style, context: context, cleaner: cleaner,
                                              split: rewrite == Rewrite(), dictionary: vocabulary, aliases: source.matched,
                                              casual: rewrite == Rewrite() && rules.contains(.writing(.casual))) { part in
            prompt.assemble(transcript: part, dictionary: vocabulary, style: styleText, rewrite: rewrite, context: context)
        }
        let text = result.fallback ? raw : result.text
        let applyWriting = style == .agent && rewrite == Rewrite() && !result.fallback
        if applyWriting {
            for rule in rules {
                guard case let .writing(pref) = rule, let phrase = pref.phrase?.lowercased() else { continue }
                let token = " " + phrase + " "
                if (" " + Self.normalized(raw) + " ").contains(token),
                   !(" " + Self.normalized(text) + " ").contains(token) {
                    var trace = result.trace
                    trace.partial = false
                    trace.issues.append(.preference)
                    return CleanupResult(text: raw, milliseconds: result.milliseconds, fallback: true,
                        firstTokenMs: result.firstTokenMs, reason: CleanupFallback(.rejected, AgentIssue.preference.rawValue),
                        trace: trace)
                }
            }
        }
        let output = applyWriting ? finish(text, context: context) : text
        if style == .agent, !result.fallback, let context,
           let reason = Cleanup.rejection(of: AgentEdits.finish(output), raw: AgentEdits.finish(source.text), context: context) {
            var trace = result.trace
            trace.issues.append(.structure)
            trace.partial = false
            return CleanupResult(text: raw, milliseconds: result.milliseconds, fallback: true,
                                 firstTokenMs: result.firstTokenMs, reason: CleanupFallback(.rejected, reason), trace: trace)
        }
        return CleanupResult(text: output, milliseconds: result.milliseconds,
                             fallback: result.fallback, firstTokenMs: result.firstTokenMs,
                             reason: result.reason, trimmed: result.trimmed, trace: result.trace)
    }
}

extension DictateStorage {
    private var learningURL: URL { directory.appending(path: "personalization.json") }

    public func personalization() throws -> Personalization {
        guard FileManager.default.fileExists(atPath: learningURL.path) else { return Personalization() }
        let data = try Data(contentsOf: learningURL)
        let value = try JSONDecoder().decode(Personalization.self, from: data)
        guard value.rules.allSatisfy(\.valid) else { throw DictateError.message("Invalid learned correction. Check personalization.json.") }
        return value
    }

    func savePersonalization(_ value: Personalization) throws {
        try JSONEncoder().encode(value).write(to: learningURL, options: .atomic)
    }
}
