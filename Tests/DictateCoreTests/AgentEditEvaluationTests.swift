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
    for (count, expectedParts, failFirst) in [(119, 1, false), (120, 2, false), (120, 2, true),
                                              (299, 2, false), (300, 2, false), (649, 2, false),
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
        ("Run git checkout Release.", "Run git checkout release."),
        ("Keep the 5 us delay.", "Keep the 5 ms delay."),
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

@Test @MainActor func agentEditPreservesScopesAndOrdinaryProse() async throws {
    let prompt = try CleanupPrompt()
    let tighten = Rewrite(wording: .tighten)
    func run(_ raw: String, _ revision: String, rewrite: Rewrite = Rewrite(),
             profile: Personalization = Personalization()) async -> CleanupResult {
        await profile.clean(raw, style: .agent, context: nil, cleaner: FixedProposal(text: revision), prompt: prompt,
                            dictionary: ["Lightroom", "Turso", "Xcode"], instructions: "", rewrite: rewrite)
    }
    for (raw, bad) in [
        ("If the answer is no, publish it.", "If the answer is no. Publish it."),
        ("Probably wait. Then publish it.", "Probably wait then publish it."),
        ("Check whether tests pass, deploy.", "Check whether tests pass. Deploy."),
        ("Wait for approval. Publish the notes.", "Wait for approval, publish the notes."),
        ("No resizing or cropping. Export the draft.", "No resizing. Or cropping export the draft."),
        ("If ready, do not ship.", "If ready, ship."),
        ("If ready, do not ship.", "If ready. Do not ship."),
        ("Move the two-factor identifier.", "Move the 2-factor identifier."),
        ("Do not change the variable two.", "Do not change the variable 2."),
        ("Open Lightroom.", "Open Turso.")
    ] {
        for rewrite in [Rewrite(), tighten] {
            let result = await run(raw, bad, rewrite: rewrite)
            #expect(result.text != bad && result.fallback, "Changed scope: \(raw) → \(result.text)")
        }
    }
    for (raw, good) in [
        ("Check why Swift fails on two tests.", "Check why Swift fails on 2 tests."),
        ("Check why Swift um fails.", "Check why Swift fails."),
        ("Use twenty-four workers.", "Use 24 workers."),
        ("Do a follow up on the sign in flow.", "Do a follow-up on the sign-in flow."),
        ("Let us check two files.", "Let's check 2 files."),
        ("I called two people.", "I called 2 people."),
        ("Don't slash two budgets.", "Don't slash 2 budgets."),
        ("Open Slash Users Slash Shared.", "Open /Users/Shared."),
        ("Flag two items.", "Flag 2 items."),
        ("We named three files.", "We named 3 files."),
        ("Check /tmp/foo, yeah.", "Check /tmp/foo."),
        ("It is not ready.", "It isn't ready."),
        ("We should not deploy. They are not done.", "We shouldn't deploy. They aren't done."),
        ("Leave the first tab open. Can you show me the new layout.", "Leave the first tab open. Can you show me the new layout?"),
        ("Open light room and check torso.", "Open Lightroom and check Turso."),
        ("Open x code.", "Open Xcode.")
    ] {
        let result = await run(raw, good)
        #expect(result.text == good && !result.trace.partial && !result.fallback, "Lost valid edit: \(raw) → \(result.text)")
    }
    var profile = Personalization()
    profile.accept(.writing(.casual))
    let casual = await run("We should utilize this in order to check it.", "We should use this to check it.", profile: profile)
    #expect(!casual.fallback && !casual.trace.partial)
    let tightened = await run("If the build fails, please do not publish it. I would like a short summary of all of the results.",
                              "If the build fails, don't publish it. Summarize the results.", rewrite: tighten)
    #expect(!tightened.fallback)
    #expect(pasted("Check /tmp/foo, yeah.") == "Check /tmp/foo.")
    #expect(pasted("Check why Swift um fails.") == "Check why Swift fails.")
    #expect(pasted("Copy “Don’t” here.") == "Copy \"Don't\" here.")
    #expect(pasted("Run echo um.") == "Run echo um.")
}

@Test func fluentAgentSpeechKeepsInstructionsAndLiteralRepetitions() async {
    let raw = "What is what is taking so long? I I need the the speech to text result. Don't send the draft."
    let fluent = "What is taking so long? I need the speech-to-text result. Don't send the draft."
    let accepted = await Cleanup.run(raw: raw, prompt: raw, cleaner: FixedProposal(text: fluent),
                                     check: .dictation(context: nil))
    #expect(AgentEdits.removingStutters(raw) == "What is taking so long? I need the speech to text result. Don't send the draft.")
    #expect(!accepted.fallback && !accepted.trace.partial && accepted.text == fluent, "\(accepted)")
    let unsafe = "What is taking so long? I need the speech-to-text result. Send the draft."
    let recovered = await Cleanup.run(raw: raw, prompt: raw, cleaner: FixedProposal(text: unsafe),
                                      check: .dictation(context: nil))
    #expect(recovered.text == fluent && recovered.trace.partial && recovered.trace.retries == 0, "\(recovered)")
    for text in ["Type \"the the name\" here.", "Keep /tmp/it it is important.",
                 "We had had trouble. I know that that matters.", "It is very very cold.",
                 "No no no changes. Keep 2 2 separate.", "The variable a a second time."] {
        #expect(AgentEdits.removingStutters(text) == text)
    }
    #expect(AgentEdits.issue("Do not publish it.", "Don't publish it?", dictionary: [], strict: true) != nil)
    #expect(AgentEdits.issue("Keep --speech-to-text.", "Keep --text-to-speech.", dictionary: [], strict: true) != nil)
    #expect(AgentEdits.issue("I want to continue.", "I I want to continue.", dictionary: [], strict: true) != nil)
    let repeated = "I I want to see the the new page. Wait 3 minutes."
    let fallback = await Cleanup.run(raw: repeated, prompt: repeated, cleaner: FixedProposal(text: "Wait 3 seconds."),
                                     check: .dictation(context: nil))
    #expect(fallback.text == "I want to see the new page. Wait 3 minutes." && fallback.trace.partial)
}

@Test func liveCleanupDoesNotWaitForAnotherSlowGeneration() {
    #expect(Cleanup.canRetry(elapsed: .milliseconds(1499), budget: 8))
    #expect(!Cleanup.canRetry(elapsed: .milliseconds(1500), budget: 8))
    #expect(!Cleanup.canRetry(elapsed: .seconds(1), budget: 2))
    #expect(Cleanup.shouldSkip("Please show me the updated design on the left side of the page."))
    #expect(!Cleanup.shouldSkip("Please show me the updated design before you publish the page."))
    #expect(!Cleanup.shouldSkip("Please show me the updated design with two buttons on the page."))
    #expect(!Cleanup.shouldSkip("Please show me the updated design on the left side of the page with a large red button underneath."))
}

@Test func validRepetitionSurvivesLocalAndProposedEdits() {
    for (raw, broken) in [
        ("When you run it, it breaks the build.", "When you run it breaks the build."),
        ("Once I send it to you, you can review it.", "Once I send it to you can review it."),
        ("When you change this, this file breaks.", "When you change this file breaks."),
        ("Try option A, a simple fix.", "Try option A simple fix."),
        ("Try plan A a second time.", "Try plan A second time."),
        ("It is so, so slow.", "It is so slow."),
        ("Check the speech-to-text command.", "Check the speech to text command.")
    ] {
        #expect(AgentEdits.removingStutters(raw) == raw, "Local change to \(raw)")
        #expect(AgentEdits.issue(raw, broken, dictionary: [], strict: true) != nil, "Allowed \(broken)")
        let recovered = AgentEdits.recover(raw + " Wait 3 minutes.", broken + " Wait 3 seconds.", dictionary: [])
        #expect(recovered == nil || recovered == raw + " Wait 3 minutes.", "Partial change to \(raw)")
    }
}
