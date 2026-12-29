import Foundation
import Testing
@testable import DictateCore

private func learned(_ paste: String, _ sent: String, raw: String? = nil,
                     dictionary: [String] = []) -> CorrectionSuggestions {
    var book = CorrectionSuggestions()
    for prefix in ["Please ", "Also "] {
        book.pasted(prefix + paste, raw: prefix + (raw ?? paste))
        book.received(prefix + sent, dictionary: dictionary)
    }
    return book
}

@Test func pronunciationLearnsTheRawAliasEvenForExistingTerms() {
    let book = learned("compare the Luminor results for these photos.",
                       "compare the Luminar results for these photos.", dictionary: ["Luminar"])
    #expect(book.suggestions.isEmpty)
    #expect(book.proposed == [.pronunciation(heard: "luminor", spelling: "Luminar", topic: .photography)])
    let introduced = learned("compare the Luminor results for these photos.",
                             "compare the Luminar results for these photos.",
                             raw: "compare the Luminar results for these photos.")
    #expect(introduced.proposed.isEmpty)
    #expect(introduced.suggestions.count == 1)
}

@Test func multiwordNamesAreScopedAndReversible() throws {
    let suggestions = learned("check the poster prepped settings in this app.",
                              "check the Poster Prep settings in this app.")
    let rule = try #require(suggestions.proposed.first)
    var profile = Personalization()
    let sample = "Check POSTER PREPPED in this app."
    #expect(profile.corrected(sample) == sample)
    profile.accept(rule)
    #expect(profile.corrected(sample) == "Check Poster Prep in this app.")
    #expect(profile.corrected("The poster prepped yesterday.") == "The poster prepped yesterday.")
    #expect(profile.corrected("Check the app in /poster prepped/log.") == "Check the app in /poster prepped/log.")
    profile.remove(rule)
    #expect(profile.corrected(sample) == sample)
}

@Test func learningNeverTurnsANameIntoPermission() {
    var profile = Personalization()
    for (from, to) in [("full scent", "Full Send"), ("fool stop", "Full Stop"), ("safari", "Safiri"),
                       ("shipp", "Ship"), ("ixcode", "Xcode 2"), ("yes", "Yess")] {
        profile.accept(.pronunciation(heard: from, spelling: to, topic: .general))
    }
    #expect(profile.rules.isEmpty)
}

@Test func writingPatternsComeFromRepeatedEdits() {
    let phrase = learned("send the new design for review.", "send the new design for review.")
    #expect(phrase.proposed.isEmpty)
    let hedge = learned("try a new layout for this menu.", "maybe try a new layout for this menu.",
                        raw: "maybe try a new layout for this menu.")
    #expect(hedge.proposed == [.writing(.maybe)])
    #expect(learned("try a new layout for this menu.", "maybe try a new layout for this menu.").proposed.isEmpty)
    #expect(learned("tell me if we are ready now.", "tell me if we're ready now.").proposed == [.writing(.contractions)])
    #expect(learned("utilize this new tool for the test.", "use this new tool for the test.").proposed == [.writing(.casual)])
    #expect(learned("show me the whole app.", "show me the whole app").proposed == [.writing(.noPeriod)])
    #expect(learned("try it again — just once.", "try it again, just once.").proposed == [.writing(.noDash)])
}

@Test func profilePersistsOnlyApprovedChanges() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let storage = try DictateStorage(directory: folder)
    var rules = try storage.personalization()
    #expect(rules.rules.isEmpty)
    rules.accept(.writing(.iThink))
    rules.accept(.writing(.noPeriod))
    try storage.savePersonalization(rules)
    let loaded = try storage.personalization()
    #expect(loaded == rules)
    #expect(loaded.instructions(addingTo: "Keep names.", rewrite: Rewrite()).contains("I think"))
    #expect(loaded.instructions(addingTo: "Keep names.", rewrite: Rewrite(tone: .professional)) == "Keep names.")
    #expect(loaded.finish("Try the small one.") == "Try the small one")
    #expect(loaded.finish("Try the small one. Then stop.") == "Try the small one. Then stop.")
    #expect(loaded.finish("Is this ready?") == "Is this ready?")
}

private actor PreferenceCleaner: TranscriptCleaner {
    let expected: String
    let reply: String
    private var first = true
    init(expected: String, reply: String) {
        self.expected = expected
        self.reply = reply
    }
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        if first { #expect(prompt == expected) }
        else { #expect(prompt.hasPrefix(expected + "\n\n")) }
        first = false
        return CleanerReply(text: reply)
    }
}

@Test @MainActor func approvedRulesReachAgentCleanupAndPreserveTheRawFallback() async {
    var profile = Personalization()
    profile.accept(.pronunciation(heard: "luminor", spelling: "Luminar", topic: .photography))
    profile.accept(.writing(.iThink))
    profile.accept(.writing(.noPeriod))
    let raw = "I think we should open Luminor for these photos."
    let cleaned = "I think we should open Luminar for these photos."
    let prompt = CleanupPrompt(template: "{{STYLE}}\n{{TRANSCRIPT}}")
    let expected = "Where this is going:\n" + WritingPreference.iThink.instruction + "\n\n" + cleaned
    func run(_ style: DictationStyle, _ reply: String) async -> CleanupResult {
        await profile.clean(raw, style: style, context: nil,
            cleaner: PreferenceCleaner(expected: style == .agent ? expected : raw, reply: reply),
            prompt: prompt, dictionary: [], instructions: "", rewrite: Rewrite())
    }
    let agent = await run(.agent, cleaned)
    #expect(agent.text == String(cleaned.dropLast()) && !agent.fallback)
    let rejected = await run(.agent, "We should open Luminar for these photos.")
    #expect(rejected.text == raw && rejected.fallback)
    let message = await run(.message, raw)
    #expect(message.text == raw && !message.fallback)
}

@Test func writingPreferencesHandleOnlySimpleProseLocally() {
    var profile = Personalization()
    profile.accept(.writing(.contractions))
    profile.accept(.writing(.noPeriod))
    #expect(profile.finish("I think we are ready to review the changes.") == "I think we're ready to review the changes")
    #expect(profile.finish("Do not publish this. Full Stop.") == "Do not publish this. Full Stop.")
    let ahead = CursorContext(before: "", after: "Next sentence.")
    #expect(profile.finish("Keep this sentence.", context: ahead) == "Keep this sentence.")
    let appended = CursorContext(before: "Previous sentence. ", after: "")
    #expect(profile.finish("Keep this sentence.", context: appended) == "Keep this sentence.")
    #expect(profile.finish("Where we are is important.") == "Where we are is important")
    #expect(profile.finish("We are `testing` now!") == "We are `testing` now!")
    #expect(profile.finish("We are.") == "We are.")
}

@Test func learningRequiresTwoDistinctMessagesAndIgnoresDismissals() {
    var book = CorrectionSuggestions()
    let text = "Please show me how to utilize this app."
    let sent = "Please show me how to use this app."
    for _ in 0..<2 {
        book.pasted(text)
        book.received(sent, dictionary: [])
    }
    #expect(book.proposed.isEmpty)
    book.pasted(text)
    book.received("Next. " + sent, dictionary: [])
    #expect(book.proposed == [.writing(.casual)])
    book.dismiss(.writing(.casual))
    book.pasted(text)
    book.received("Finally. " + sent, dictionary: [])
    #expect(book.proposed.isEmpty)
    var profile = Personalization()
    profile.accept(.writing(.casual))
    #expect(profile.needsCleanup("Utilize this app."))
    #expect(!profile.needsCleanup("Commit and push."))
}

@Test func malformedPreferencesNeverGetOverwrittenOnLoad() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let storage = try DictateStorage(directory: folder)
    let path = folder.appending(path: "personalization.json")
    let data = Data("invalid".utf8)
    try data.write(to: path)
    #expect(throws: (any Error).self) { try storage.personalization() }
    #expect(try Data(contentsOf: path) == data)
}

@Test func delayedScreenReadKeepsTheNextPasteSeparate() {
    var book = CorrectionSuggestions()
    let submit = Date(timeIntervalSince1970: 1000)
    book.pasted("Please try to utilize this layout.", now: submit.addingTimeInterval(-2))
    book.pasted("Please utilize this layout for now.", now: submit.addingTimeInterval(0.3))
    book.received("Please try to use this layout.", dictionary: [], now: submit)
    #expect(book.watching)
    book.received("Please use this layout for now.", dictionary: [], now: submit.addingTimeInterval(5))
    #expect(book.proposed == [.writing(.casual)])
    #expect(!book.watching)
}

@Test func capitalizationOnlySuggestsDictionaryAndWordingCanStartASentence() {
    let book = learned("compare the luminar results for these photos.",
                       "compare the Luminar results for these photos.")
    #expect(book.suggestions == [SpellingSuggestion(heard: "luminar", spelling: "Luminar")])
    #expect(book.proposed.isEmpty)
    var phrases = CorrectionSuggestions()
    for subject in ["toolbar", "sidebar"] {
        phrases.pasted("This \(subject) is too wide.", raw: "I think this \(subject) is too wide.")
        phrases.received("I think this \(subject) is too wide.", dictionary: [])
    }
    #expect(phrases.proposed == [.writing(.iThink)])
}

@Test @MainActor func matchedPronunciationOverridesConflictingHintsAndCleanerReversals() async {
    var profile = Personalization()
    profile.accept(.pronunciation(heard: "luminor", spelling: "Luminar", topic: .photography))
    profile.accept(.pronunciation(heard: "poster prepped", spelling: "Poster Prep", topic: .general))
    let dictionary = ["LUMINOR", "Notes", "luminar", "Poster Prepped"]
    let raw = "Please compare the Luminor results for these photos."
    let corrected = "Please compare the Luminar results for these photos."
    func run(_ input: String, _ expected: String, _ reply: String) async -> CleanupResult {
        await profile.clean(input, style: .agent, context: nil,
            cleaner: PreferenceCleaner(expected: expected, reply: reply),
            prompt: CleanupPrompt(template: "{{DICTIONARY}}\n{{TRANSCRIPT}}"),
            dictionary: dictionary, instructions: "", rewrite: Rewrite())
    }
    let prompt = "Notes, Poster Prepped, Luminar\n" + corrected
    let result = await run(raw, prompt, raw)
    #expect(result.text == corrected && !result.fallback)
    let missing = await run(raw, prompt, "Please compare the results for these photos.")
    #expect(missing.text == raw && missing.fallback)
    let rejected = await run(raw, prompt, "Do not compare the Luminor results for these photos.")
    #expect(rejected.text == raw && rejected.fallback)
    for other in ["Compare Luminor in this browser.", "Open /Luminor for these photos."] {
        let unchanged = await run(other, dictionary.joined(separator: ", ") + "\n" + other, other)
        #expect(unchanged.text == other && !unchanged.fallback)
    }
    profile.accept(.pronunciation(heard: "luminar", spelling: "Luminar AI", topic: .photography))
    let expanded = "Please compare the Luminar AI results for these photos."
    let once = await run(corrected, "LUMINOR, Notes, Poster Prepped, Luminar AI\n" + expanded, expanded)
    #expect(once.text == expanded && !once.fallback)
}
