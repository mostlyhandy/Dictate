import Foundation
import Testing
@testable import DictateCore

// Offline experiment only. Give each policy the SAME proposed text, including on a retry.
// The fixture labels are used only for scoring. None of these policies change the app.
private struct EditPair: Decodable {
    let id, raw, expect, unsafe: String
    var unsafeHybrid: String?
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

private func passes(_ source: String, _ proposed: String) -> Bool {
    Cleanup.rejection(of: proposed, raw: source, context: nil) == nil &&
        DictationQuality.risk(raw: source, reply: proposed, dictionary: vocabulary) == nil
}

// A deliberately small set of changes we can derive locally. Keep the exact source for
// potential literals. This is a hypothesis to measure, not a claim of semantic equivalence.
private func formatted(_ source: String) -> String {
    guard !source.contains(/["“”`\\\/_=]/) else { return source }
    let numbers = ["two", "three", "four", "five", "six", "seven", "eight", "nine"]
    return DictationQuality.contextual(source, dictionary: vocabulary)
        .replacing(/\b[a-z]+(?= [a-z]+s\b)/) { match in
            let word = String(match.output)
            return numbers.firstIndex(of: word).map { String($0 + 2) } ?? word
        }
        .replacing(/^Do not\b/, with: "Don't")
        .replacing(/\bread only(?=\.$)/, with: "read-only")
}

private func sentences(_ text: String) -> [String] {
    text.matches(of: /.+?(?:[.!?](?=\s|$)|$)/).map { String($0.output).trimmingCharacters(in: .whitespaces) }
}

// Controlled English examples only. Abstain if the number of sentences changes.
// Recheck the assembled text, since individually acceptable edits can interact.
private func assemble(_ raw: String, _ proposal: String, constrained: Bool) -> String {
    let originals = sentences(raw), edits = sentences(proposal)
    guard originals.count == edits.count, originals.joined(separator: " ") == raw,
          edits.joined(separator: " ") == proposal else { return raw }
    let joined = zip(originals, edits).map { source, edit in
        if source == edit { return source }
        if constrained && formatted(source) != edit { return source }
        return passes(source, edit) ? edit : source
    }.joined(separator: " ")
    return passes(raw, joined) ? joined : raw
}

private struct Score {
    var exact = 0
    var original = 0
    var preserved = 0
    var unsafe: [String] = []
    var other: [String] = []

    mutating func record(_ text: String, for row: EditPair) {
        if text == pasted(row.raw) {
            if text == row.expect { preserved += 1 } else { original += 1 }
        }
        else if text == row.expect { exact += 1 }
        else if text == row.unsafe || text == row.unsafeHybrid { unsafe.append(row.id) }
        else { other.append("\(row.id) → \(text)") }
    }
}

@Test @MainActor func agentEditPolicyComparison() async throws {
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    func load(_ path: String) throws -> [EditPair] {
        try JSONDecoder().decode([EditPair].self, from: Data(contentsOf: folder.appending(path: path)))
    }
    let reference = try load("../../eval/quality.json")
    let fixtures = try load("Fixtures/agent-edits.json")
    let prose = try load("Fixtures/agent-prose.json")
    let prompt = try CleanupPrompt()
    for (label, rows) in [("reference", reference), ("mixed", fixtures), ("prose", prose)] {
        #expect(!rows.isEmpty && Set(rows.map(\.id)).count == rows.count)
        for flawed in [false, true] {
            var current = Score(), guarded = Score(), constrained = Score(), local = Score()
            for row in rows {
                #expect(row.unsafe != row.expect && row.unsafe != pasted(row.raw))
                let proposal = flawed ? row.unsafe : row.expect
                let result = await Personalization().clean(row.raw, style: .agent, context: nil,
                    cleaner: FixedProposal(text: proposal), prompt: prompt, dictionary: vocabulary,
                    instructions: "", rewrite: Rewrite())
                current.record(pasted(result.text), for: row)
                guarded.record(pasted(assemble(row.raw, proposal, constrained: false)), for: row)
                let limited = pasted(assemble(row.raw, proposal, constrained: true))
                constrained.record(limited, for: row)
                let derived = sentences(row.raw).map(formatted).joined(separator: " ")
                local.record(pasted(assemble(row.raw, derived, constrained: false)), for: row)
                if label != "reference" {
                    #expect(row.expect != pasted(row.raw), "Needs a real cleanup opportunity: \(row.id)")
                }
                if label == "mixed" {
                    #expect(limited == row.expect || limited == pasted(row.raw), "Review unexpected edit: \(row.id)")
                    if ["negation", "version", "hedge"].contains(row.id) { #expect(limited == row.expect) }
                }
            }
            print("Agent eval \(label) \(flawed ? "flawed" : "faithful") n=\(rows.count)")
            for (name, score) in [("current", current), ("guarded", guarded), ("limited", constrained), ("local", local)] {
                #expect(score.exact + score.original + score.preserved + score.unsafe.count + score.other.count == rows.count)
                print("\(name) exact=\(score.exact) original=\(score.original) unsafe=\(score.unsafe.count) preserved=\(score.preserved) \(score.unsafe) review=\(score.other)")
            }
        }
    }
    auditAgentFinalization()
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
            #expect(current.fallback && current.text == raw)
            #expect(current.reason?.kind == (unavailable ? .failed : .rejected))

            // Model a missing reply by retaining the original passage. Never infer an
            // edit in a passage that did not return, even if local formatting is possible.
            var recovered: [String] = []
            for part in parts {
                let proposal = try? await cleaner.clean(prompt: part)
                recovered.append(proposal.map { assemble(part, $0.text, constrained: true) } ?? part)
            }
            let joined = recovered.joined(separator: "\n\n")
            let original = parts.joined(separator: "\n\n")
            let expected = unavailable && expectedParts == 1 ? original :
                original.replacingOccurrences(of: "two previews", with: "2 previews")
            #expect(passes(raw, joined) && pasted(joined) == pasted(expected))
        }
    }
}

// An unchanged reply and the raw fallback both pass through the local finalizer.
// Keep this probe separate from the edit matrix so an already damaged fallback
// cannot count as a safe original.
private func auditAgentFinalization() {
    let literals = [
        "Use /tmp/um/photo.png for the preview.",
        "Open uh.txt in the editor.",
        "Print the literal string \"um\".",
        "The answer is yeah.",
        "Keep the ER diagram.",
        "That was an uh-oh moment."
    ]
    let changes = literals.filter { pasted($0) != $0 }
    print("Agent finalization changed \(changes.count)/\(literals.count) literal probes")
    for sample in changes { print("Review: \(sample) -> \(pasted(sample))") }
}
