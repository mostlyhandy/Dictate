import Foundation

public struct SpellingSuggestion: Hashable, Sendable {
    public let heard: String
    public let spelling: String
}

private enum Observation: Hashable {
    case spelling(SpellingSuggestion)
    case rule(LearnedRule)
}

/// Keep recent raw / pasted pairs only in memory. A submitted message contributes at
/// most one vote per change, even when several dictations make up that message.
struct CorrectionSuggestions {
    private struct Paste {
        let raw: String
        let text: String
        let date: Date
    }
    private var pending: [Paste] = []
    private var votes: [Observation: Set<Int>] = [:]
    private var dismissed: Set<Observation> = []
    private(set) var suggestions: [SpellingSuggestion] = []
    private(set) var proposed: [LearnedRule] = []

    mutating func pasted(_ text: String, raw: String? = nil, now: Date = Date()) {
        pending = Array(pending.suffix(11)) + [Paste(raw: raw ?? text, text: text, date: now)]
    }

    var watching: Bool { !pending.isEmpty }

    private static func words(_ s: String) -> [String] {
        s.replacingOccurrences(of: "’", with: "'").matches(of: /[\p{L}\p{N}'_-]+/).map { String($0.output) }
    }

    /// Locate one small edit in a standalone message or between two matching words
    /// on each side of a pasted passage. Reject rewritten or ambiguous passages.
    private static func edit(_ a: [String], _ b: [String]) -> (String, String)? {
        guard a.count >= 5, b.count >= 4, b.count <= 5_000 else { return nil }
        let left = a.map { $0.lowercased() }, right = b.map { $0.lowercased() }
        var matches: [(String, String)] = []
        var starts = 0
        for start in 0...(b.count - 2) {
            let anchored = right[start] == left[0] && right[start + 1] == left[1]
            guard start == 0 || anchored else { continue }
            starts += 1
            guard starts <= 32 else { return nil }
            for length in (a.count - 3)...(a.count + 3) where start + length <= b.count {
                let end = start + length
                let standalone = start == 0 && end == b.count
                guard standalone || (anchored && right[(end - 2)..<end].elementsEqual(left.suffix(2))) else { continue }
                var prefix = 0, suffix = 0
                while prefix < min(length, a.count), a[prefix] == b[start + prefix] { prefix += 1 }
                while suffix < min(length, a.count) - prefix {
                    let i = a.count - suffix - 1, j = end - suffix - 1
                    guard a[i] == b[j] || (i == 0 && length > a.count && left[i] == right[j]) else { break }
                    suffix += 1
                }
                if prefix == a.count && length == a.count { return nil }
                guard prefix + suffix >= 4, max(length, a.count) - prefix - suffix <= 3,
                      standalone || (prefix >= 2 && suffix >= 2) else { continue }
                let heard = a[prefix..<(a.count - suffix)].joined(separator: " ")
                let replacement = b[(start + prefix)..<(end - suffix)].joined(separator: " ")
                if standalone { return (heard, replacement) }
                matches.append((heard, replacement))
                if matches.count > 1 { return nil }
            }
        }
        return matches.first
    }

    private static func observations(_ paste: Paste, sent: String, tokens: [String]) -> Set<Observation> {
        let a = words(paste.text)
        guard a.count >= 5 else { return [] }
        if Personalization.simplePeriod(paste.text), sent == String(paste.text.dropLast()) {
            return [.rule(.writing(.noPeriod))]
        }
        if paste.text.contains("—"), !sent.contains("—"), a == tokens, sent.contains(",") {
            return [.rule(.writing(.noDash))]
        }
        guard let (from, to) = edit(a, tokens) else { return [] }
        let source = from.lowercased(), target = to.lowercased()
        let spoken = " " + words(paste.raw).joined(separator: " ").lowercased() + " "
        if from.isEmpty, spoken.contains(" " + target + " "),
           let pref = WritingPreference.allCases.first(where: { $0.phrase?.lowercased() == target }) {
            return [.rule(.writing(pref))]
        }
        if WritingPreference.contractionPairs[source] == target { return [.rule(.writing(.contractions))] }
        if WritingPreference.informal[source] == target { return [.rule(.writing(.casual))] }
        guard a.count >= 7, LearnedRule.safePair(from, to) else { return [] }
        let rule = LearnedRule.pronunciation(heard: source, spelling: to, topic: Topic.infer(paste.text))
        guard (!source.contains(" ") && !target.contains(" ")) || rule.valid else { return [] }
        var found: Set<Observation> = [.spelling(SpellingSuggestion(heard: from, spelling: to))]
        // A spelling introduced by cleanup is not evidence about the recognizer.
        if spoken.contains(" " + source + " "), rule.valid {
            found.insert(.rule(rule))
        }
        return found
    }

    mutating func received(_ text: String, dictionary: [String], approved: [LearnedRule] = [], now: Date = Date()) {
        let valid = pending.filter { (0..<1_800).contains(now.timeIntervalSince($0.date)) }
        pending.removeAll { $0.date <= now }
        guard !valid.isEmpty, text.utf8.count <= 64_000 else { return }
        let tokens = Self.words(text)
        let changes = Set(valid.flatMap { Self.observations($0, sent: text, tokens: tokens) })
        for change in changes where !dismissed.contains(change) {
            guard votes.count < 128 || votes[change] != nil, (votes[change]?.count ?? 0) < 2,
                  votes[change, default: []].insert(text.hashValue).inserted, votes[change]?.count == 2 else { continue }
            switch change {
            case .spelling(let item):
                if !dictionary.contains(item.spelling) { suggestions.append(item) }
            case .rule(let rule):
                if !approved.contains(rule) { proposed.append(rule) }
            }
        }
    }

    mutating func dismiss(_ item: SpellingSuggestion) {
        suggestions.removeAll { $0 == item }
        dismissed.insert(.spelling(item))
    }

    mutating func dismiss(_ rule: LearnedRule) {
        proposed.removeAll { $0 == rule }
        dismissed.insert(.rule(rule))
    }
}
