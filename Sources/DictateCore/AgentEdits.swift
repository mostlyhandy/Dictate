import Foundation

/// The transcript owns the words. A model reply is a proposed edit, never a source of
/// replacement instructions. All comparisons are local and only fixed reasons escape.
enum AgentEdits {
    // Match explicit literals before normalizing case, punctuation, numbers or fillers.
    // A leading quote in a contraction is not a quoted span.
    private static let literal = try! NSRegularExpression(pattern: #"""
        (?x)
        ```[\s\S]*?(?:```|\z) | `[^`\n]*(?:`|$)
        | "(?:\\.|[^"\\])*" | “[^”]*” | (?<![\p{L}\p{N}])'[^'\n]+' | ‘[^’\n]+’
        | (?i:\b(?:variable|var|identifier|literal|word|constant|function|parameter|property|filename|flag|key|branch|class|symbol|named|called)\s+)[\w.-]+(?<!\.)
        | (?i:\b(?:type|spell|write|enter)\s+[^.!?\n]+?\s+in\s+(?:lowercase|uppercase|all\s+caps)\b)
        | (?i:\b(?:git|bunx?|npm|cargo|swift|sudo|python3?|curl|ssh|rm|cp|mv|ls|chmod|rsync|mkdir|echo)\s+)[^\n.!?]*(?:\.(?=\S)[^\n.!?]*)*
        | (?:https?://|(?:[~.]?\.?/)|[A-Za-z]:\\|(?<!\w)--?[\p{L}_]) [^\s,;!?“”"]* (?<![.:])
        | (?<![\w.+-])[\w.+-]+@[\w.-]+\w
        | \|\||&&|!=|==|>=|<=|->|=>|[|&^~*]
        | (?:\b|(?<=\d))(?:[KMGT]i?[Bb]|[kMG]?Hz|[Mm]bps|[muµn]s|[mM]W|[mM]L)\b
        | \b(?![Rr]ead-only\b)[\p{L}\p{N}]+(?:[_.-][\p{L}\p{N}]+)+\b
        | \b[\p{Ll}]+[\p{Lu}][\p{L}\p{N}]*\b
        """#)

    static func spans(_ text: String) -> [Range<String.Index>] {
        literal.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }

    static func literals(_ text: String) -> [String] {
        spans(text).map { String(text[$0]) }
    }

    /// Keep strings that happen to sound like filler words intact, even on a skip or
    /// fallback. The local filter must not interpret user-supplied placeholder indices.
    static func finish(_ text: String) -> String {
        guard !text.contains(/[\u{E000}-\u{E003}]/) else { return text }
        let ranges = spans(text)
        var masked = "", start = text.startIndex
        for (index, range) in ranges.enumerated() {
            masked += text[start..<range.lowerBound] + "\u{E002}\(index)\u{E003}"
            start = range.upperBound
        }
        masked += text[start...]
        let filtered = Cleanup.straightenQuotes(Cleanup.stripFillers(masked))
        return filtered.replacing(/\u{E002}(\d+)\u{E003}/) { match in
            let value = String(text[ranges[Int(match.1)!]])
            if value.hasPrefix("“"), value.hasSuffix("”") { return "\"" + value.dropFirst().dropLast() + "\"" }
            if value.hasPrefix("‘"), value.hasSuffix("’") { return "'" + value.dropFirst().dropLast() + "'" }
            return value
        }
    }

    // Compare values in context and in order. The existing quantity check independently
    // validates numeric spellings, versions, signs, years and spoken self-corrections.
    private static func words(_ text: String, questions: Bool) -> [String] {
        var prose = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacing(/\bt (?:three|3)\b/, with: "t3")
        prose = prose.replacing(/\b(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?: pixels?)?[, ]+no wait[, ]+(?=\d|one\b|two\b|three\b|four\b|five\b|six\b|seven\b|eight\b|nine\b|ten\b)/, with: "")
        prose = prose.replacing(/\bgonna\b/, with: "going to")
            .replacing(/\bwanna\b/, with: "want to")
            .replacing(/\bthere's\b/, with: "there is")
            .replacing(/\bwe've\b/, with: "we have")
            .replacing(/\bi've\b/, with: "i have")
        prose = prose.replacing(/\bdo not\b/, with: "don't")
            .replacing(/\b(?:cannot|can not)\b/, with: "can't")
        prose = prose.replacing(/\b(?:i am|we are|you are|it is|that is|i will|we will|i would|does not)\b/) {
            WritingPreference.contractionPairs[String($0.output)] ?? String($0.output)
        }
        prose = prose.replacing(/\b(i think|we should|probably|maybe|i guess|we can|i want to)[, ]+\1\b/) { String($0.1) }
            .replacing(/\bi'm not sure[.,] (?=i\b)/, with: "i'm not sure ")
            .replacing(/\bno\s*[,;:.!?]/, with: "no-pause ")
            .replacing(/\b(?:px|pixels?)\b/, with: "px")
        let normalized = prose.replacing(/(\d)px\b/) { String($0.1) + " px" }
            .replacing(/(\d),(?=\d{3}\b)/) { String($0.1) }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .spellOut
        let spelled = normalized.replacing(/\b\d+\b/) { match in
            guard let n = Int(match.output), n < 1_000_000_000, String(n) == match.output else { return String(match.output) }
            if (2010...2019).contains(n), let year = formatter.string(from: NSNumber(value: n - 2000)) {
                return "twenty " + year
            }
            return formatter.string(from: NSNumber(value: n)) ?? String(match.output)
        }
        // Punctuation can turn a conditional action into a separate command without
        // changing a single word. Keep the end of each scoped instruction in order.
        var result: [String] = []
        var scoped = false
        for match in spelled.matches(of: /[\p{L}\p{N}_]+(?:'[\p{L}]+)?|[%?=<>+]|[.!;](?=\s)/) {
            let word = String(match.output)
            if [".", "!", ";", "?"].contains(word) {
                if word == "?" && questions { result.append("?") }
                else if scoped, match.range.upperBound < spelled.endIndex { result.append(".") }
                scoped = false
            } else {
                if ["if", "unless", "until", "except", "only", "before", "after", "never", "without",
                    "maybe", "must", "not", "permission", "approve"].contains(word) || word.hasSuffix("n't") {
                    scoped = true
                }
                result.append(word)
            }
        }
        return result
    }

    private static func spokenLiterals(_ text: String) -> String {
        text.replacing(/(?i)\bslash [\w-]+(?: slash [\w-]+)*/) { match in
            "/" + match.output.dropFirst(6).replacingOccurrences(of: " slash ", with: "/")
        }
    }

    static func issue(_ raw: String, _ reply: String, dictionary: [String], strict: Bool) -> AgentIssue? {
        guard raw != reply else { return nil }
        if let risk = DictationQuality.risk(raw: raw, reply: reply, dictionary: dictionary) { return risk }
        var source = spokenLiterals(finish(raw))
        let revised = finish(reply)
        if literals(source) != literals(spokenLiterals(revised)) { return .literal }
        // The existing permission check is the authority for the narrow "yeah, no" aside.
        if !revised.contains(/(?i)\bno\b/) {
            source = source.replacing(/(?i)\byeah,? no, (?=I (?:guess|think)\b)/, with: "")
        }
        let sensitive = /(?i)\b(?:no|not|never|without|if|unless|until|before|after|only|except|maybe|should|must|approve|allow|permission|full send|full stop|deploy|publish|push|merge|ship|delete|remove|move|copy|keep|run|send|wait|export|import)\b|n['’]t\b|\d|\?/
        if strict || source.contains(sensitive) || revised.contains(sensitive) {
            let questions = source.contains("?") || !source.contains(/(?i)^(?:can|could|would|will|do|does|is|are|how|why|when|what|where|who)\b/)
            let original = DictationQuality.contextual(source, dictionary: dictionary)
            if words(original, questions: questions) != words(spokenLiterals(revised), questions: questions) { return .wording }
        }
        return nil
    }

    /// Retain independent whole sentences. If the model changed the boundaries, only
    /// consider local formatting between matching words, never inserted/deleted clauses.
    static func recover(_ raw: String, _ reply: String, dictionary: [String]) -> String? {
        func sentences(_ text: String) -> [String] {
            text.matches(of: /.+?(?:[.!?](?=\s|$)|$)/).map { String($0.output).trimmingCharacters(in: .whitespaces) }
        }
        let source = sentences(raw), proposal = sentences(reply)
        if source.count > 1, source.count == proposal.count,
           source.joined(separator: " ") == raw, proposal.joined(separator: " ") == reply {
            let joined = zip(source, proposal).map { original, edit in
                guard original != edit, original.last == edit.last,
                      issue(original, edit, dictionary: dictionary, strict: true) == nil else { return original }
                return edit
            }.joined(separator: " ")
            if finish(joined) != finish(raw), issue(raw, joined, dictionary: dictionary, strict: true) == nil {
                return joined
            }
        }
        return formattingOnly(raw, reply, dictionary: dictionary)
    }

    private static func formattingOnly(_ raw: String, _ reply: String, dictionary: [String]) -> String? {
        let source = raw.split(whereSeparator: \.isWhitespace)
        let proposed = reply.split(whereSeparator: \.isWhitespace)
        guard source.count <= 1000, proposed.count <= 1000 else { return nil }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in proposed.difference(from: source) {
            switch change {
            case .remove(let index, _, _): removed.insert(index)
            case .insert(let index, _, _): inserted.insert(index)
            }
        }
        var i = 0, j = 0, result = "", start = raw.startIndex
        while i < source.count && j < proposed.count {
            let a = i, b = j
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }
            // Keep the original gap if either side is empty or ambiguous. A formatting
            // edit must have the same ordered words after expanding contractions and counts.
            if i > a, j > b, i - a <= 8, j - b <= 8 {
                let range = source[a].startIndex..<source[i - 1].endIndex
                let edit = String(reply[proposed[b].startIndex..<proposed[j - 1].endIndex])
                if words(String(raw[range]), questions: true) == words(edit, questions: true) {
                    result += raw[start..<range.lowerBound] + edit
                    start = range.upperBound
                }
            }
            i += 1
            j += 1
        }
        guard start != raw.startIndex else { return nil }
        result += raw[start...]
        guard finish(result) != finish(raw), issue(raw, result, dictionary: dictionary, strict: true) == nil else { return nil }
        return result
    }
}
