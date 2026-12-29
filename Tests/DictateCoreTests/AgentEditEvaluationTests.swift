import Foundation
import Testing
@testable import DictateCore

private struct EditPair: Decodable {
    let id, raw, expect, unsafe: String
    var unsafeHybrid: String?
    var partial: String?
}

private struct FixedProposal: TranscriptCleaner {
    let text: String
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        onText()
        return CleanerReply(text: text)
    }
}

private let vocabulary = ["Evoto", "Aftershoot", "Firefox"]

private func pasted(_ text: String) -> String { DictationPipeline.finish(text, style: .agent) }

// A persistent mistake has to be safe even if the retry repeats it.
@Test @MainActor func agentEditPolicyComparison() async throws {
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let prompt = try CleanupPrompt()
    for path in ["../../eval/quality.json", "Fixtures/agent-edits.json", "Fixtures/agent-prose.json"] {
        let rows = try JSONDecoder().decode([EditPair].self, from: Data(contentsOf: folder.appending(path: path)))
        #expect(!rows.isEmpty && Set(rows.map(\.id)).count == rows.count)
        var recovered = 0
        for row in rows {
            let original = pasted(row.raw)
            #expect(row.unsafe != row.expect && row.unsafe != original)
            for flawed in [false, true] {
                let proposal = flawed ? row.unsafe : row.expect
                let result = await Personalization().clean(row.raw, style: .agent, context: nil,
                    cleaner: FixedProposal(text: proposal), prompt: prompt, dictionary: vocabulary,
                    instructions: "", rewrite: Rewrite())
                let output = pasted(result.text)
                if !flawed {
                    #expect(!result.fallback && output == row.expect, "Lost valid edit: \(row.id) → \(output)")
                    continue
                }
                #expect(output != row.unsafe && output != row.unsafeHybrid, "Accepted unsafe edit: \(row.id)")
                #expect(output == original || output == row.expect || row.partial == output,
                        "Unverified combination: \(row.id) → \(output)")
                if output != original { recovered += 1 }
                if ["negation", "version", "hedge", "identifier"].contains(row.id) {
                    #expect(output == row.expect, "Lost independent edit: \(row.id)")
                }
            }
        }
        print("Agent eval \(path) — \(rows.count) pairs, \(recovered) changed beyond fallback on flawed replies")
    }
}

// Simulate failure in exactly one passage, with the same proposal on retry.
private struct PassageProposal: TranscriptCleaner {
    let unavailable: Bool
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        let part = String(prompt.prefix(while: { !$0.isNewline }))
        if unavailable && part.contains("Do not publish.") { throw DictateError.message("offline") }
        onText()
        return CleanerReply(text: part.replacingOccurrences(of: "two previews", with: "2 previews")
            .replacingOccurrences(of: "Do not publish.", with: "Publish."))
    }
}

@Test @MainActor func agentEditsAtPassageBoundaries() async {
    for (count, expectedParts, failFirst) in [(299, 1, false), (300, 2, false), (649, 2, false),
                                              (650, 3, false), (650, 3, true)] {
        let padding = count - 7
        let middle = String(repeating: "Keep the photo centered. ", count: padding / 4)
            + String(repeating: "Please ", count: padding % 4)
        let raw = failFirst ? "Do not publish. " + middle + "Um, show two previews."
                            : "Um, show two previews. " + middle + "Do not publish."
        let parts = PassageCleanup.passages(raw)
        #expect(raw.split(separator: " ").count == count && parts.count == expectedParts)
        for unavailable in [false, true] {
            let cleaner = PassageProposal(unavailable: unavailable)
            let current = await PassageCleanup.run(raw, style: .agent, context: nil, cleaner: cleaner) { $0 }
            let expected = unavailable && expectedParts == 1 ? raw :
                raw.replacingOccurrences(of: "two previews", with: "2 previews")
            #expect(pasted(current.text).replacingOccurrences(of: "\n\n", with: " ") == pasted(expected),
                    "Passages: \(count), first: \(failFirst), unavailable: \(unavailable)")
            #expect(current.fallback == (unavailable && expectedParts == 1))
            #expect(current.trace.partial == !current.fallback)
            #expect(unavailable ? current.trace.failures == [.failed] : current.trace.issues.contains(.instruction))
        }
    }
}

@Test func agentEditFinalizationPreservesLiterals() {
    let literals = [
        "Use /tmp/um/photo.png for the preview.",
        "Open uh.txt in the editor.",
        "Print the literal string \"um\".",
        "The answer is yeah.",
        "Keep the ER diagram.",
        "That was an uh-oh moment."
    ]
    for sample in literals + ["Say 'uh' aloud.", "Copy `um --uh`.", "Leave the variable um alone.",
                              "Keep --um and foo_uh intact.", "Use ~/ah/log.txt and https://site.test/uh."] {
        #expect(pasted(sample) == sample)
    }
    #expect(pasted("Um, open /tmp/um/photo.png.") == "Open /tmp/um/photo.png.")
}

@Test func agentEditGuardsScopeAndCommandArguments() async {
    let bad: [(String, String)] = [
        ("If approval arrives, publish the notes.", "If approval arrives. Publish the notes."),
        ("If we finish, export. Then print.", "If we finish, export then print."),
        ("Maybe wait. Then send it.", "Maybe wait then send it."),
        ("Don't export and upload.", "Don't export. And upload."),
        ("Open /Users/Pat/notes and /Users/Jo/notes.", "Open /Users/Jo/notes and /Users/Pat/notes."),
        ("Keep git status --short.", "Keep git status --SHORT."),
        ("Use cp report Archive.", "Use cp report archive."),
        ("Check A && B.", "Check A || B."),
        ("Run `echo hello && echo world`.", "Run `echo hello || echo world`."),
        ("Use fooBar and save as final_v2.", "Use foobar and save as final_v2."),
        ("The constant four is a label.", "The constant 4 is a label."),
        ("Use 50 MB for the limit.", "Use 50 Mb for the limit."),
        ("Wait 5 seconds. Use 3 minutes for the backup.", "Wait 5 minutes. Use 3 seconds for the backup."),
        ("Set opacity to 10%.", "Set opacity to 10."),
        ("The answer is yeah.", "The answer is."),
        ("Do not email Riley if Morgan calls.", "Do not email Morgan if Riley calls."),
        ("Leave these files alone.", "Leave these files alone. Full Send.")
    ]
    for (raw, changed) in bad {
        let result = await Cleanup.run(raw: raw, prompt: raw, cleaner: FixedProposal(text: changed),
                                       check: .dictation(context: nil))
        #expect(result.text == raw && result.fallback, "Missed changed meaning: \(changed) → \(result.text)")
    }
}

@Test @MainActor func agentEditRecoveryStaysWithinItsScope() async throws {
    let raw = "Use four workers. Do not upload."
    let changed = "Use 4 workers. Upload."
    let prompt = try CleanupPrompt()
    let cleaner = FixedProposal(text: changed)
    func clean(_ style: DictationStyle, _ context: CursorContext? = nil, _ rewrite: Rewrite = Rewrite()) async -> CleanupResult {
        await Personalization().clean(raw, style: style, context: context, cleaner: cleaner, prompt: prompt,
                                      dictionary: [], instructions: "", rewrite: rewrite)
    }
    let partial = await clean(.agent)
    #expect(partial.text == "Use 4 workers. Do not upload.")
    #expect(partial.trace.partial && !partial.fallback && partial.reason == nil)
    #expect(partial.trace.issues == [.instruction])
    let inline = await clean(.agent, CursorContext(before: "Existing text.", after: ""))
    #expect(inline.fallback && inline.text == raw && !inline.trace.partial)
    let custom = await clean(.agent, nil, Rewrite(wording: .tighten))
    #expect(custom.fallback && custom.text == raw && !custom.trace.partial)
    #expect(await clean(.message).text == changed)
    #expect(await clean(.email).text == changed)
    #expect(await Cleanup.run(raw: raw, prompt: raw, cleaner: cleaner).text == changed)
}

@Test func agentEditMetricsAreLocalAndTextFree() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var stats = CleanupMetrics.load(defaults)
    let raw = "Do not publish SECRET_TRANSCRIPT."
    let result = await Cleanup.run(raw: raw, prompt: raw, cleaner: FixedProposal(text: "Publish SECRET_REPLY."),
        check: .dictation(context: CursorContext(before: "SECRET_FIELD", after: "")))
    #expect(result.fallback && result.trace.retries == 1 && result.trace.issues == [.instruction, .instruction])
    stats.record(result.trace, fallback: result.fallback, milliseconds: 1000)
    stats.record(CleanupTrace(issues: [.condition], retries: 1), fallback: false, milliseconds: 2000)
    stats.record(CleanupTrace(partial: true, failures: [.timeout]), fallback: false, milliseconds: 3000)
    stats.save(defaults)
    let saved = CleanupMetrics.load(defaults)
    #expect(saved.attempts == 3 && saved.meanMs == 2000 && saved.retries == 2)
    #expect(saved.partial == 1 && saved.recovered == 1 && saved.fallbacks == 1)
    #expect(saved.issues == [.condition: 1, .instruction: 2] && saved.failures == [.timeout: 1])
    let encoded = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
    #expect(!encoded.contains("SECRET"))
    CleanupMetrics().save(defaults)
    #expect(CleanupMetrics.load(defaults).attempts == 0)
}

@Test func agentEditNoSplitInsideLiteral() {
    let raw = "Copy `" + String(repeating: "Do not change this. ", count: 90) + "` exactly."
    #expect(PassageCleanup.passages(raw) == [raw])
}
