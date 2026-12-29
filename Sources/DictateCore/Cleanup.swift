import Foundation
import Synchronization

public protocol TranscriptCleaner: Sendable {
    /// `onText` runs once, when the reply's first text arrives, so a stalled request can be hedged.
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply
}

extension TranscriptCleaner {
    public func clean(prompt: String) async throws -> CleanerReply { try await clean(prompt: prompt, onText: {}) }
}

public struct CleanerReply: Sendable {
    public let text: String
    /// Request start to first streamed text: separates OpenAI queueing and reasoning from generation.
    public var firstTokenMs: Double?
}

public struct CleanupResult: Sendable {
    public let text: String
    public let milliseconds: Double
    public let fallback: Bool
    public var firstTokenMs: Double?
    /// Why the raw transcript was used instead, when it was.
    public var reason: CleanupFallback? = nil
    /// Words cut from the edges of Luna's reply because the field already had them.
    public var trimmed: String? = nil
    public internal(set) var trace = CleanupTrace()
}

/// Why cleanup fell back to the raw transcript. Kept in history, since a fallback is otherwise invisible.
public struct CleanupFallback: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case timeout, rejected, usageLimit, chatGPT, signedOut, failed }
    public let kind: Kind
    public let detail: String
    public init(_ kind: Kind, _ detail: String) { self.kind = kind; self.detail = detail }

    /// One line for the pill, which fits about 50 characters.
    public var notice: String {
        switch kind {
        case .timeout: "Cleanup timed out; pasted your raw words"
        case .rejected: "Cleanup reply was off; pasted your raw words"
        case .usageLimit: "ChatGPT limit reached; pasted your raw words"
        case .chatGPT: "ChatGPT error; pasted your raw words"
        case .signedOut: "Not signed in to ChatGPT; pasted raw words"
        case .failed: "Cleanup failed; pasted your raw words"
        }
    }

    static func from(_ error: any Error) -> CleanupFallback {
        switch error {
        case DictateError.timeout: CleanupFallback(.timeout, error.localizedDescription)
        case let rejection as Cleanup.Rejection: CleanupFallback(.rejected, rejection.reason)
        case let failure as ChatGPTCleaner.HTTPFailure:
            CleanupFallback(failure.status == 429 ? .usageLimit : .chatGPT, failure.localizedDescription)
        default: CleanupFallback(.failed, error.localizedDescription)
        }
    }
}

public enum Cleanup {
    /// Punctuation separates words; apostrophes within a word do not.
    /// Numbers and likely dictionary mishearings still need Luna, however short.
    public static func shouldSkip(_ transcript: String, dictionary: [String] = []) -> Bool {
        let pattern = /[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*/
        let spoken = transcript.matches(of: pattern).map { String($0.output).replacingOccurrences(of: "’", with: "'") }
        let words = spoken.map { $0.lowercased() }
        guard !words.isEmpty, words.count <= 18 else { return false }
        if words.count > 6 {
            // Only expand the shortcut for already punctuated, single-sentence English.
            guard transcript.contains(/^[A-Z][A-Za-z '’]*[.?!]$/),
                  !transcript.contains(/(?i)\b(?:you know|i guess|kind of|sort of|like|actually|wait|instead|well|so|yeah|no|okay|wanna|gonna|before|after|if|unless|until|only|maybe|full (?:send|stop))\b/),
                  !DictationQuality.ambiguous(transcript) else { return false }
        }
        let fillers: Set<String> = ["um", "uh", "er", "ah", "hmm", "sorry"]
        guard !words.contains(where: fillers.contains) else { return false }
        guard !words.contains(where: numberWords.contains) else { return false }
        for (left, right) in zip(words, words.dropFirst()) {
            if left == right || ["no wait", "actually no", "i mean"].contains(left + " " + right) { return false }
        }
        return !dictionary.contains { soundsMisheard($0, in: spoken) }
    }

    // "one" is left out: "this one" must stay a word.
    static let numberWords: Set<String> = ["two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion"]

    /// True when a span of words is spelled close to, but not exactly as, a dictionary term.
    static func soundsMisheard(_ term: String, in words: [String]) -> Bool {
        let target = letters(term)
        guard target.count >= 4 else { return false }
        let termWords = term.split(whereSeparator: \.isWhitespace).count
        // Spelled exactly anywhere means the recognizer already knew it.
        if (" " + words.joined(separator: " ") + " ").contains(" " + term + " ") { return false }
        for length in max(1, termWords - 1)...(termWords + 1) where length <= words.count {
            for start in 0...(words.count - length) {
                let candidate = letters(words[start..<(start + length)].joined())
                // Loose on purpose: a false match costs one cleanup, a miss pastes the wrong word.
                if editDistance(candidate, target) <= max(1, (target.count + 1) / 3) { return true }
                // "Evergr" for "Evergreen": the recognizer often stops partway into a rare word.
                if length == 1, termWords == 1, candidate.count >= 5, target.starts(with: candidate.prefix(5)),
                   abs(candidate.count - target.count) <= 3 { return true }
            }
        }
        return false
    }

    private static func letters(_ text: String) -> [Character] {
        Array(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var current = [i + 1]
            for (j, y) in b.enumerated() {
                current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (x == y ? 0 : 1)))
            }
            previous = current
        }
        return previous[b.count]
    }

    /// Removes um, uh, er, ah and hmm, and a "yeah" trailing off at the end, from text Luna didn't clean
    /// (timeouts, skips) and as a backstop on text she did. Lowercase or capitalized only, so "ER" survives.
    public static func stripFillers(_ text: String) -> String {
        guard !text.contains(/[\u{E000}\u{E001}]/) else { return text }
        // Hyphenated words ("Uh-huh", "Mm-hmm", "uh-oh") are words, not fillers: set them aside so the
        // patterns below can't cut them in half ("Mm-hmm." became "Mm-."). Swift Regex has no lookbehind.
        var compounds: [String] = []
        var text = text.replacing(/[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)+/) { match in
            compounds.append(String(match.output)); return "\u{E000}\(compounds.count - 1)\u{E001}"
        }
        // A capitalized filler opened a sentence, so the word after it takes the capital.
        text = text.replacing(/\b(?:Um+|Uh+|Erm|Er+|Ah+|Hm+)\b[,.…]*\s+(?:(?:[Uu]m+|[Uu]h+|[Ee]rm|[Ee]r+|[Aa]h+|[Hh]m+)\b[,.…]*\s+)*(?:(\p{Ll})|\x{E000}(\d+)\x{E001})/) { match in
            if let letter = match.output.1 { return letter.uppercased() }
            let index = Int(match.output.2!)!
            compounds[index] = compounds[index].prefix(1).uppercased() + compounds[index].dropFirst()
            return "\u{E000}\(index)\u{E001}"
        }
        // Before a sentence end, the filler takes its commas with it: "I think, um." becomes "I think."
        text = text.replacing(/,?\s*\b(?:[Uu]m+|[Uu]h+|[Ee]rm|[Ee]r+|[Aa]h+|[Hh]m+)\b,?(?=\s*[.!?])/, with: "")
        text = text.replacing(/\b(?:[Uu]m+|[Uu]h+|[Ee]rm|[Ee]r+|[Aa]h+|[Hh]m+)\b[,…]*\s*/, with: "")
        // A lone "Yeah." is an answer; one after other words is him trailing off.
        let trailing = text.replacing(/([\p{L}\p{N}.!?\x{E001}\x{E003}]),?\s+(?:(?:[Ss]o|[Aa]nd),?\s+)?[Yy]eah[.!]*\s*$/, with: { $0.output.1 })
        if trailing != text && !text.contains(/(?i)\b(?:answer|reply|response|said|say|word|means?|is|was|type|write)\s+(?:is\s+)?yeah[.!]*\s*$/) {
            text = trailing
            if let last = text.last, last.isLetter || last.isNumber || last == "\u{E001}" || last == "\u{E003}" { text += "." }
        }
        text = text.replacing(/\x{E000}(\d+)\x{E001}/) { compounds[Int($0.output.1)!] }
        return text.trimmingCharacters(in: .whitespaces)
    }

    public static func timeoutSeconds(for transcript: String) -> Double {
        6 + 0.020 * Double(transcript.split(whereSeparator: \.isWhitespace).count)
    }

    public static func normalize(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { line in
            String(line.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether a reply must be shown to be the dictation, cleaned. Edits are free to change everything.
    public enum ReplyCheck: Sendable {
        case unchecked
        case dictation(context: CursorContext?, agent: Bool = true, dictionary: [String] = [],
                       aliases: [String: String] = [:], strict: Bool = true, casual: Bool = false)
    }

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "er", "erm", "ah", "hmm", "hm"]
    /// Shortest copied run that counts as echoing the field. Shorter runs are common phrases.
    static let echoRun = 6
    /// Below this many spoken words, number formatting alone legitimately rewrites most of them.
    static let coverageMinimumWords = 20
    /// Share of his distinct words a cleanup keeps. Real long cleanups keep 64% or more;
    /// Luna echoing the field instead (Nov 16, 2026) kept 10%.
    static let coverageMinimum = 0.35

    private static func words(_ text: String) -> [String] { located(text).map(\.word) }

    /// Words with where they sit, so a reply's edges can be cut without disturbing the rest.
    private static func located(_ text: String) -> [(word: String, range: Range<String.Index>)] {
        text.matches(of: /[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*/)
            .map { (String($0.output).lowercased().replacingOccurrences(of: "’", with: "'"), $0.range) }
    }

    private static func contains(_ words: [String], run: ArraySlice<String>) -> Bool {
        guard !run.isEmpty, run.count <= words.count else { return false }
        return (0...(words.count - run.count)).contains { words[$0..<($0 + run.count)].elementsEqual(run) }
    }

    private static func runs(_ words: [String]) -> Set<String> {
        guard words.count >= echoRun else { return [] }
        return Set((0...(words.count - echoRun)).map { words[$0..<($0 + echoRun)].joined(separator: " ") })
    }

    /// Why a reply is not this dictation, cleaned, or nil when it is. Luna once answered a 200-second
    /// dictation with the text already in the field: pasting that loses what he said, so it's refused.
    public static func rejection(of reply: String, raw: String, context: CursorContext?) -> String? {
        let spoken = words(raw).filter { !fillers.contains($0) }
        let replied = words(reply)
        guard !spoken.isEmpty else { return nil }
        // Cleaning removes and condenses; it never triples what he said.
        if replied.count > 2 * spoken.count + 12 {
            return "reply has \(replied.count) words for \(spoken.count) spoken"
        }
        // Any run the field has and he didn't say came from the field, which is already on screen.
        if let context {
            let field = runs(words(context.before)).union(runs(words(context.after)))
            let said = runs(spoken)
            if runs(replied).contains(where: { field.contains($0) && !said.contains($0) }) {
                return "reply repeats the text around the cursor"
            }
        }
        if spoken.count >= coverageMinimumWords {
            let vocabulary = Set(spoken)
            let kept = Double(vocabulary.intersection(replied).count) / Double(vocabulary.count)
            if kept < coverageMinimum {
                return "reply keeps \(Int(kept * 100))% of the spoken words"
            }
        }
        return nil
    }

    struct Rejection: LocalizedError {
        let reason: String
        var retryable = false
        var errorDescription: String? { "Rejected cleanup: \(reason)" }
    }

    /// Shortest carried-over edge worth cutting. A single shared word is usually just a shared word.
    static let edgeEchoMinimum = 2

    /// Cuts words Luna carried over from the field onto either edge of the reply. Before a place his opening
    /// two words appear, or after a place his final two do, a run she wrote that the field already has and
    /// he didn't say came from the field: "…needs to keep up. I think" after a field ending "I think".
    /// She also writes his words and then the rest of the field after them, which can repeat his final
    /// words ("…isn't big enough. I don't think it's big enough for the year…", Dec 7, 2026), so the
    /// earliest such place wins, as long as nothing he said is cut away with it.
    public static func trimmingEchoedEdges(of reply: String, raw: String,
                                           context: CursorContext) -> (text: String, trimmed: String?) {
        let spoken = words(raw).filter { !fillers.contains($0) }
        let located = located(reply), replied = located.map(\.word)
        let fields = [words(context.before), words(context.after)]
        guard spoken.count >= 2, replied.count >= 2 + edgeEchoMinimum else { return (reply, nil) }
        func echoed(_ run: ArraySlice<String>) -> Bool {
            run.count >= edgeEchoMinimum && fields.contains { contains($0, run: run) } && !contains(spoken, run: run)
        }
        func pair(at index: Int, _ words: ArraySlice<String>) -> Bool {
            index + 2 <= replied.count && replied[index..<(index + 2)].elementsEqual(words)
        }
        let vocabulary = Set(spoken)
        /// No word he said is cut away unless the kept part has it too.
        func keepsHisWords(_ kept: ArraySlice<String>, cutting cut: ArraySlice<String>) -> Bool {
            vocabulary.subtracting(kept).isDisjoint(with: cut)
        }
        // The outermost place his words start or end needs no more proof; inner ones must keep his words.
        let openings = replied.indices.filter { pair(at: $0, spoken.prefix(2)) }
        var first = 0, last = replied.count
        if let index = openings.reversed().first(where: {
            echoed(replied[..<$0]) && ($0 == openings.first || keepsHisWords(replied[$0...], cutting: replied[..<$0]))
        }) { first = index }
        let endings = replied.indices.filter { $0 >= first && $0 + 2 < replied.count && pair(at: $0, spoken.suffix(2)) }
        if let index = endings.first(where: {
            echoed(replied[($0 + 2)...]) && ($0 == endings.last
                || keepsHisWords(replied[first..<($0 + 2)], cutting: replied[($0 + 2)...]))
        }) { last = index + 2 }
        let start = first > 0 ? located[first].range.lowerBound : reply.startIndex
        let end = last < replied.count ? located[last].range.lowerBound : reply.endIndex
        guard start != reply.startIndex || end != reply.endIndex else { return (reply, nil) }
        let cut = [reply[..<start], reply[end...]].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var text = String(reply[start..<end])
        if end != reply.endIndex {
            while let last = text.last, last.isWhitespace || ",;:—–-(\"“‘'".contains(last) { text.removeLast() }
            if let ending = reply.last, ".!?".contains(ending), let last = text.last, !".!?".contains(last) {
                text.append(ending)
            }
        }
        // A cut opening keeps the reply's capital, unless the dictation continues the field's sentence.
        // A cut that ended a sentence starts a new one: "and where we are. in the original?" (Dec 7, 2026).
        let cutEndedSentence = reply[..<start].trimmingCharacters(in: .whitespaces).last.map { ".!?".contains($0) } ?? false
        if start != reply.startIndex, !context.midSentence, reply.first?.isUppercase == true || cutEndedSentence,
           let head = text.first, head.isLowercase {
            text = head.uppercased() + text.dropFirst()
        }
        return (text, cut.filter { !$0.isEmpty }.joined(separator: " … "))
    }

    /// Luna continues the field's sentence even when it has ended: after "…hide the bookmarks bar." she wrote
    /// "regardless of whether…" in 9 of 10 replays (Dec 8, 2026), and once ", and then…". When the field
    /// ends a sentence (or is empty) and he began with a capital, his words start a sentence.
    public static func startingSentence(_ text: String, raw: String, context: CursorContext) -> String {
        guard !context.midSentence, raw.first(where: \.isLetter)?.isUppercase == true else { return text }
        var text = Substring(text)
        while let first = text.first, ",;".contains(first) || first.isWhitespace { text = text.dropFirst() }
        guard let head = text.first, head.isLowercase else { return String(text) }
        return head.uppercased() + text.dropFirst()
    }

    /// Agents read code, paths and commands: typographic quotes there are noise, and break pasted commands.
    public static func straightenQuotes(_ text: String) -> String {
        text.replacing(/[’‘]/, with: "'").replacing(/[“”]/, with: "\"")
    }

    /// Half of first replies start within 1.4 s and 95% within 3.2 s, but some wait 5 to 6 s and a few run
    /// past the deadline; replays of both December timeouts started in about 1 s. So a request with no
    /// text by now gets a twin, and whichever finishes first is used.
    public static let hedgeSeconds = 3.5

    // A second full generation was costing several seconds on long dictations,
    // often repeating the same rejection. Keep one quick retry for fast replies.
    static func canRetry(elapsed: Duration, budget: Double) -> Bool {
        elapsed < .seconds(min(1.5, budget / 2))
    }

    public static func run(raw: String, prompt: String, cleaner: any TranscriptCleaner, timeout: Double? = nil,
                           hedgeAfter: Double? = hedgeSeconds, check: ReplyCheck = .unchecked) async -> CleanupResult {
        let start = ContinuousClock.now
        let budget = timeout ?? timeoutSeconds(for: raw)
        // The deadline can win while a retry is still in flight.
        let trace = Mutex(CleanupTrace())
        @Sendable func validated(_ reply: CleanerReply) throws -> CleanupResult {
            var text = normalize(reply.text), trimmed: String?
            guard !text.isEmpty else { throw DictateError.message("Empty cleanup result") }
            if case .dictation(let context, let agent, let dictionary, let aliases, let strict, let casual) = check {
                // Trim first, then judge what would be pasted: a reply with the field echoed after his
                // words is his words once the echo is cut.
                if let context {
                    (text, trimmed) = trimmingEchoedEdges(of: text, raw: raw, context: context)
                    text = startingSentence(text, raw: raw, context: context)
                }
                // Judge the spelling that will be pasted, even if cleanup undid an approved correction.
                if agent { text = Personalization.restoring(aliases, in: text) }
                if let reason = rejection(of: text, raw: raw, context: context) {
                    trace.withLock { $0.issues.append(.structure) }
                    throw Rejection(reason: reason)
                }
                if agent, let issue = AgentEdits.issue(raw, text, dictionary: dictionary, strict: strict, casual: casual) {
                    trace.withLock { $0.issues.append(issue) }
                    let standalone = context.map { $0.before.isEmpty && $0.after.isEmpty } ?? true
                    guard strict, standalone, aliases.isEmpty,
                          let recovered = AgentEdits.recover(raw, text, dictionary: dictionary),
                          rejection(of: recovered, raw: raw, context: context) == nil else {
                        throw Rejection(reason: issue.rawValue, retryable: !DictationQuality.ambiguous(raw))
                    }
                    text = recovered
                    trace.withLock { $0.partial = true }
                }
            }
            return CleanupResult(text: text, milliseconds: elapsedMs(since: start), fallback: false,
                                 firstTokenMs: reply.firstTokenMs, trimmed: trimmed, trace: trace.withLock { $0 })
        }
        do {
            return try await withTimeout(seconds: budget) {
                let reply = try await hedged(prompt: prompt, cleaner: cleaner, after: hedgeAfter)
                do { return try validated(reply) }
                catch let rejection as Rejection {
                    // Allow one conservative pass only if another request of the same duration
                    // would fit. Share the original deadline and never feed back rejected text.
                    guard rejection.retryable, canRetry(elapsed: start.duration(to: .now), budget: budget) else { throw rejection }
                    try Task.checkCancellation()
                    let retry = prompt + """


                        A previous cleanup \(rejection.reason). Make a minimal edit of the original transcript. \
                        Keep the exact words in order, including negatives, qualifications, names and numbers. \
                        Only fix punctuation, capitalization and obvious filler sounds. Return only the cleaned text.
                        """
                    trace.withLock { $0.retries += 1 }
                    var revision = try await cleaner.clean(prompt: retry)
                    revision.firstTokenMs = reply.firstTokenMs
                    return try validated(revision)
                }
            }
        } catch {
            // Kept in history too; stderr is visible in headless runs.
            FileHandle.standardError.write(Data("cleanup fallback: \(CleanupFallback.from(error).kind.rawValue)\n".utf8))
            let failure = CleanupFallback.from(error)
            var report = trace.withLock { $0 }
            if failure.kind != .rejected { report.failures.append(failure.kind) }
            report.partial = false
            return CleanupResult(text: raw, milliseconds: elapsedMs(since: start), fallback: true,
                                 reason: failure, trace: report)
        }
    }
}

/// One request, plus a second identical one if the first has produced no text after `delay` seconds.
/// The first to finish wins and the other is cancelled. A failure of the first request ends it, since a
/// twin would only repeat a usage limit or a sign-in error.
func hedged(prompt: String, cleaner: any TranscriptCleaner, after delay: Double?) async throws -> CleanerReply {
    guard let delay else { return try await cleaner.clean(prompt: prompt) }
    let started = StartedFlag()
    return try await withThrowingTaskGroup(of: CleanerReply?.self) { group in
        group.addTask { try await cleaner.clean(prompt: prompt, onText: { started.value.withLock { $0 = true } }) }
        group.addTask {
            try await Task.sleep(for: .seconds(delay))
            guard !started.value.withLock({ $0 }) else { return nil }
            return try? await cleaner.clean(prompt: prompt)
        }
        defer { group.cancelAll() }
        while let reply = try await group.next() {
            if let reply { return reply }
        }
        throw CancellationError()
    }
}

private final class StartedFlag: Sendable { let value = Mutex(false) }

func elapsedMs(since start: ContinuousClock.Instant) -> Double {
    let parts = start.duration(to: .now).components
    return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
}

// An unstructured race returns on deadline even if cleanup ignores cancellation.
// The losing task is cancelled; late completion cannot resume the continuation twice.
private actor Deadline<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, any Error>?
    private var result: Result<Value, any Error>?
    func wait() async throws -> Value {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func resolve(_ value: Result<Value, any Error>) {
        guard result == nil else { return }
        result = value
        continuation?.resume(with: value)
        continuation = nil
    }
}

func withTimeout<Value: Sendable>(seconds: Double,
    operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let race = Deadline<Value>()
    let work = Task {
        do { await race.resolve(.success(try await operation())) }
        catch { await race.resolve(.failure(error)) }
    }
    let timer = Task {
        do {
            try await Task.sleep(for: .seconds(seconds))
            await race.resolve(.failure(DictateError.timeout))
            work.cancel()
        } catch {}
    }
    defer { work.cancel(); timer.cancel() }
    return try await withTaskCancellationHandler {
        try await race.wait()
    } onCancel: {
        work.cancel(); timer.cancel()
        Task { await race.resolve(.failure(CancellationError())) }
    }
}
