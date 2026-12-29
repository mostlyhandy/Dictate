import Foundation
import Testing
@testable import DictateCore

private struct QualityFixture: Decodable {
    let id: String
    let say: String
    let raw: String
    let expect: String
    let unsafe: String
}

@Test func intentBenchmark() throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "eval/quality.json")
    let cases = try JSONDecoder().decode([QualityFixture].self, from: Data(contentsOf: path))
    #expect(cases.count >= 12)
    for row in cases {
        #expect(DictationQuality.risk(raw: row.raw, reply: row.expect, dictionary: ["Evoto", "Aftershoot", "Firefox"]) == nil, "rejected intended revision \(row.id)")
        #expect(DictationQuality.risk(raw: row.raw, reply: row.unsafe, dictionary: ["Evoto", "Aftershoot", "Firefox"]) != nil, "missed intent change \(row.id)")
    }
}

@Test func vocabularyIsContextual() {
    #expect(DictationQuality.contextual("Compare a voto parity with after shoot for culling.", dictionary: ["Evoto", "Firefox", "Aftershoot"]) == "Compare Evoto parity with Aftershoot for culling.")
    #expect(DictationQuality.contextual("Debrief after shoots.", dictionary: ["Evoto", "Firefox", "Aftershoot"]) == "Debrief after shoots.")
    #expect(DictationQuality.contextual("Open the Fire Fox browser on Finder.", dictionary: ["Evoto", "Firefox", "Aftershoot"]) == "Open the Firefox browser on Finder.")
    #expect(DictationQuality.ambiguous("We'll send."))
    #expect(!DictationQuality.ambiguous("We'll send something tomorrow."))
    #expect(DictationQuality.contextual("Open the Fire Fox browser.", dictionary: []) == "Open the Fire Fox browser.")
    #expect(DictationQuality.contextual("Compare a voto parity.", dictionary: []) == "Compare a voto parity.")
}

@Test func suggestionsRequireIndependentEvidence() {
    var book = CorrectionSuggestions()
    let text = "Please compare the Ivoto results with this reference."
    let sent = "Yes. Please compare the Evoto results with this reference. Then stop."
    book.pasted(text)
    book.pasted(text)
    book.received(sent, dictionary: [])
    #expect(book.suggestions.isEmpty)
    book.pasted(text, now: Date(timeIntervalSince1970: 0))
    book.received(sent, dictionary: [])
    #expect(book.suggestions.isEmpty)
    book.pasted(text)
    book.received("Next. " + sent, dictionary: [])
    #expect(book.suggestions == [SpellingSuggestion(heard: "Ivoto", spelling: "Evoto")])
    book.dismiss(book.suggestions[0])
    #expect(book.suggestions.isEmpty)
    func candidates(_ original: String, sent: String) -> [SpellingSuggestion] {
        var evidence = CorrectionSuggestions()
        evidence.pasted(original)
        evidence.received(sent, dictionary: [])
        evidence.pasted(original)
        evidence.received("Also. " + sent, dictionary: [])
        return evidence.suggestions
    }
    #expect(candidates(text, sent: sent + sent).isEmpty)
    #expect(candidates(text, sent: text + " " + sent).isEmpty)
    #expect(candidates(text, sent: "Please compare the Evoto filters with this reference.").isEmpty)
    #expect(candidates(text, sent: sent.replacingOccurrences(of: "Evoto", with: "ABC123")).isEmpty)
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    #expect(!DictateSettings(defaults: defaults).suggestSpellings)
}

private actor EchoPassage: TranscriptCleaner {
    private(set) var concurrent = 0
    private var active = 0
    let fail: Bool
    init(fail: Bool = false) { self.fail = fail }
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        active += 1
        concurrent = max(active, concurrent)
        defer { active -= 1 }
        try await Task.sleep(for: .milliseconds(15))
        if fail && prompt.hasPrefix("First") { throw DictateError.message("fixture failed") }
        return CleanerReply(text: prompt)
    }
}

@Test @MainActor func orderedPassagesAreAtomicAndRespectCursorContext() async {
    let raw = "First. " + String(repeating: "Keep these words in the same order. ", count: 100) + "Last."
    let parts = PassageCleanup.passages(raw)
    #expect(parts.count == 3)
    #expect(parts.joined(separator: " ") == raw)
    let cleaner = EchoPassage()
    let result = await PassageCleanup.run(raw, style: .agent, context: nil, cleaner: cleaner) { $0 }
    #expect(await cleaner.concurrent == 3)
    #expect(result.text == parts.joined(separator: "\n\n"))
    let failed = await PassageCleanup.run(raw, style: .agent, context: nil, cleaner: EchoPassage(fail: true)) { $0 }
    #expect(failed.fallback && failed.text == raw)
    let inline = await PassageCleanup.run(raw, style: .agent, context: CursorContext(before: "Start", after: ""),
                                          cleaner: EchoPassage()) { $0 }
    #expect(inline.text == raw)
}

@Test func warmOnlyAfterAnIdleGap() {
    #expect(!ParakeetTranscriber.needsRefresh(idle: .seconds(1_799)))
    #expect(ParakeetTranscriber.needsRefresh(idle: .seconds(1_800)))
}

@Test @MainActor func ambiguousApprovalFallsBackEvenOnShortReplies() async {
    let result = await PassageCleanup.run("We'll send.", style: .agent, context: nil, cleaner: EchoPassage()) { _ in "Full Send." }
    #expect(result.fallback)
    #expect(result.reason?.kind == .rejected)
    #expect(result.text == "We'll send.")
}

private actor RevisionCleaner: TranscriptCleaner {
    let first: String, revision: String
    private(set) var prompts: [String] = []
    init(_ first: String, then revision: String) {
        self.first = first
        self.revision = revision
    }
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        prompts.append(prompt)
        onText()
        return CleanerReply(text: prompts.count == 1 ? first : revision)
    }
}

@Test func rejectedAgentCleanupCanRecoverWithoutChangingIntent() async {
    let raw = "Um, maybe don't ship version 2.1 until Friday."
    let safe = "Maybe don't ship version 2.1 until Friday."
    for rejected in ["Maybe ship version 2.1 until Friday.", "Don't ship version 2.1 until Friday.",
                     "Maybe don't ship version 2.2 until Friday."] {
        let cleaner = RevisionCleaner(rejected, then: safe)
        let result = await Cleanup.run(raw: raw, prompt: raw, cleaner: cleaner, check: .dictation(context: nil))
        #expect(!result.fallback && result.text == safe)
        #expect(result.trace.retries == 1 && !result.trace.partial && result.trace.issues.count == 1)
        let requests = await cleaner.prompts
        #expect(requests.count == 2)
        #expect(requests.last?.contains(raw) == true && requests.last?.contains(rejected) == false)
    }
}

@Test func recoveryRechecksTheOriginalAndStopsAfterOneRetry() async {
    let raw = "Maybe don't publish this until Friday."
    let field = "This text is already in the field."
    for unsafe in ["Maybe publish this until Friday.", "Maybe don't publish this " + field + " until Friday."] {
        let cleaner = RevisionCleaner("Publish this.", then: unsafe)
        let result = await Cleanup.run(raw: raw, prompt: raw, cleaner: cleaner,
            check: .dictation(context: CursorContext(before: field, after: "")))
        #expect(result.fallback && result.text == raw && result.reason?.kind == .rejected)
        #expect(await cleaner.prompts.count == 2)
    }
}

@Test func guardsPreserveActionsButAllowRestarts() {
    #expect(DictationQuality.risk(raw: "If I, if we can, then deploy.", reply: "If we can, then deploy.") == nil)
    #expect(DictationQuality.risk(raw: "Do not deploy. Review first.", reply: "Deploy. Do not review first.") != nil)
    #expect(DictationQuality.risk(raw: "Please hold.", reply: "Please proceed.") != nil)
    #expect(DictationQuality.risk(raw: "We'll send.", reply: "Yes.") != nil)
    #expect(DictationQuality.risk(raw: "Use 1,280 images.", reply: "Use 1280 images.") == nil)
}

@Test func personalTargetsComeFromTheActiveDictionary() {
    let terms = ["Pine", "Cedar", "Blue Lake"]
    #expect(DictationQuality.risk(raw: "Move Pine to Cedar.", reply: "Move Cedar to Pine.", dictionary: terms) != nil)
    #expect(DictationQuality.risk(raw: "Ask Blue Lake first.", reply: "Ask someone first.", dictionary: terms) != nil)
    #expect(DictationQuality.risk(raw: "Move Pine to Cedar.", reply: "Move Pine to Cedar.", dictionary: terms) == nil)
}
