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
        | (?i:\b(?:variable|var|identifier|literal|word|constant|function|parameter|property|filename|key|branch|class|symbol|(?:the|a)\s+flag|(?:file|folder|branch|variable|function)\s+(?:named|called))\s+)[\w.-]+(?<!\.)
        | (?i:\b(?:type|spell|write|enter)\s+[^.!?\n]+?\s+in\s+(?:lowercase|uppercase|all\s+caps)\b)
        | \b(?:sudo|ssh|rm|cp|mv|chmod|rsync|mkdir|echo
          | (?:git|bunx?|npm|cargo|swift|python3?|curl|ls)
            (?=\s+(?:[-~./]|\w+\.\w+|(?:status|checkout|branch|commit|add|pull|push|switch|install|run|build|test|package|fetch|clone|diff|log)\b)))
          (?:[\x20\t]+(?!and\b|then\b|before\b|after\b)[\w./~=-]+(?<!\.))+
        | (?:https?://|(?:[~.]?\.?/)|[A-Za-z]:\\|(?<!\w)--?[\p{L}_]) [^\s,;!?“”"]* (?<![.:])
        | (?<![\w.+-])[\w.+-]+@[\w.-]+\w
        | \|\||&&|!=|==|>=|<=|->|=>|[|&^~*]
        | (?:\b|(?<=\d))(?:[KMGT]i?[Bb]|[kMG]?Hz|[Mm]bps|[mµn]s|[mM]W|[mM]L)\b | (?<=\d)\s*us\b
        | \b[\p{L}\p{N}]+(?:[_.][\p{L}\p{N}]+)+\b
        | \b(?=[\w-]*(?:\d|-\p{Lu}|-\w+-)|[\w-]+\s+(?:identifier|variable|key|flag|branch|command)\b)\w+(?:-\w+)+\b
        | \b[\p{Ll}]+[\p{Lu}][\p{L}\p{N}]*\b
        """#)

    static func spans(_ text: String) -> [Range<String.Index>] {
        literal.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }

    static func literals(_ text: String) -> [String] {
        spans(text).map { String(text[$0]) }
    }

    // Words such as "it" and "you" can end one clause and begin the next.
    // Keep those, emphasis, letter labels and repetitions inside literal text.
    private static let restart = try! NSRegularExpression(
        pattern: #"(?i)\b(what is|i think|i want to|i|we|the|a|an|and|but)(?:,? +\1\b)+(?= +\p{L})"#)

    static func removingStutters(_ text: String) -> String {
        let matches = restart.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        let protected = spans(text)
        var start = text.startIndex, result = ""
        for match in matches {
            guard let range = Range(match.range, in: text), let first = Range(match.range(at: 1), in: text),
                  !protected.contains(where: { $0.overlaps(range) }) else { continue }
            if text[first].first?.isUppercase == true, text[first] != "I" {
                let previous = text[..<first.lowerBound].last(where: { !$0.isWhitespace })
                if let previous, !".!?".contains(previous) { continue }
            }
            if text[first] != "I", text[first.upperBound..<range.upperBound].contains(where: \.isUppercase) { continue }
            result += text[start..<first.upperBound]
            start = range.upperBound
        }
        return result + text[start...]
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
            if value.hasPrefix("“") || value.hasPrefix("‘") { return Cleanup.straightenQuotes(value) }
            return value
        }
    }

    // Compare values in context and in order. The existing quantity check independently
    // validates numeric spellings, versions, signs, years and spoken self-corrections.
    private static let scope: Set<String> = [
        "if", "whether", "unless", "until", "except", "only", "before", "after", "never", "without", "no", "not",
        "maybe", "perhaps", "might", "possibly", "probably", "must", "should", "permission", "approve", "approved",
        "approves", "approval", "allow", "allowed", "forbidden", "authorize", "authorized", "authorization",
        "authorise", "authorised", "authorisation"
    ]
    private static let questions: Set<String> = [
        "can", "could", "would", "will", "should", "did", "do", "does", "have", "has", "had", "is", "are",
        "am", "was", "were", "how", "why", "when", "what", "where", "who", "which"
    ]

    private static func words(_ text: String, allowQuestion: Bool = false, casual: Bool = false,
                              strict: Bool = true) -> [String] {
        var prose = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacing(/\bt (?:three|3)\b/, with: "t3")
        prose = prose.replacing(/\b(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?: pixels?)?[, ]+no wait[, ]+(?=\d|one\b|two\b|three\b|four\b|five\b|six\b|seven\b|eight\b|nine\b|ten\b)/, with: "")
        if casual {
            prose = prose.replacing(/\b(?:utilize|assist|regarding|approximately|going to|want to|kind of|in order to)\b/) {
                WritingPreference.informal[String($0.output)] ?? String($0.output)
            }
        }
        prose = prose.replacing(/\bgonna\b/, with: "going to")
            .replacing(/\bwanna\b/, with: "want to")
            .replacing(/\bthere's\b/, with: "there is")
            .replacing(/\bwe've\b/, with: "we have")
            .replacing(/\bi've\b/, with: "i have")
        prose = prose.replacing(/\b(?:cannot|can't)\b/, with: "can not")
            .replacing(/\bwon't\b/, with: "will not")
            .replacing(/\b(\w+)n't\b/) { String($0.1) + " not" }
            .replacing(/\b(we|you|they)'re\b/) { String($0.1) + " are" }
            .replacing(/\b(it|that)'s\b/) { String($0.1) + " is" }
            .replacing(/\b(\w+)'ll\b/) { String($0.1) + " will" }
            .replacing(/\bi'm\b/, with: "i am")
            .replacing(/\bi'd\b/, with: "i would")
            .replacing(/\blet's\b/, with: "let us")
        prose = prose.replacing(/\b(i think|we should|probably|maybe|i guess|we can|i want to)[, ]+\1\b/) { String($0.1) }
            .replacing(/\bi am not sure[.,] (?=i\b)/, with: "i am not sure ")
            .replacing(/^yeah,? no, (?=i (?:think|guess)\b)/, with: "yeah no. ")
            .replacing(/\bno\s*[:,]/, with: "no-pause ")
            .replacing(/\bno\s*(?=[;.!?])/, with: "no-pause")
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
        var sentence: [String] = []
        func endSentence(_ mark: String, more: Bool) {
            let scoped = !scope.isDisjoint(with: sentence)
            let permitsQuestion = allowQuestion && questions.contains(sentence.first ?? "") &&
                !sentence.starts(with: ["do", "not"])
            let question = mark == "?" && !permitsQuestion
            // Custom styles may rephrase unrelated prose. Keep the words attached to
            // protected actions and quantities, allowing politeness to be trimmed.
            if strict {
                result += sentence
            } else if scoped || question || !protected.isDisjoint(with: sentence) {
                result += sentence.filter { $0 != "please" && $0 != "kindly" }
            }
            if question { result.append("?") }
            else if scoped && more { result.append(".") }
            sentence.removeAll(keepingCapacity: true)
        }
        for match in spelled.matches(of: /[\p{L}\p{N}_]+(?:'[\p{L}]+)?|[%?=<>+]|[.!;](?=\s)/) {
            let word = String(match.output)
            if [".", "!", ";", "?"].contains(word) {
                endSentence(word, more: match.range.upperBound < spelled.endIndex)
            } else {
                sentence.append(word)
            }
        }
        endSentence("", more: false)
        return result
    }

    private static func spokenLiterals(_ text: String) -> String {
        text.replacing(/(?i)\bslash [\w-]+(?: slash [\w-]+)+/) { match in
            "/" + match.output.dropFirst(6).replacing(/(?i)\s+slash\s+/, with: "/")
        }
    }

    // Only bridge common prose compounds. A quoted phrase, flag, named
    // identifier or command includes its own delimiter or prefix in the span.
    private static func checkedLiterals(_ text: String, strict: Bool) -> [String] {
        guard strict else { return literals(text) }
        return spans(text).compactMap { range in
            let value = String(text[range])
            if ["up-to-date", "speech-to-text", "text-to-speech"].contains(value.lowercased()),
               !text[range.upperBound...].starts(with: /(?i)\s+(?:identifier|variable|key|flag|branch|command)\b/) {
                return nil
            }
            return value
        }
    }

    private static let protected = Cleanup.numberWords.union([
        "full", "deploy", "publish", "push", "merge", "ship", "delete", "remove", "move", "copy", "keep",
        "run", "send", "wait", "export", "import", "zero", "one"
    ])

    // A dictionary hint may join a split name or correct a vowel in place. Never
    // let a fuzzy match consume a neighboring instruction, number or boundary.
    private static func matches(_ source: [String], _ edit: [String], dictionary: [String]) -> Bool {
        if source == edit { return true }
        let names = Set(dictionary.filter { $0.count >= 4 && $0.contains(where: \.isUppercase) &&
            $0.allSatisfy(\.isLetter) }.map { $0.lowercased() }).subtracting(scope).subtracting(protected)
        var i = 0
        for word in edit {
            guard i < source.count else { return false }
            let heard = source[i]
            i += 1
            if word == heard { continue }
            guard names.contains(word), !scope.contains(heard), !protected.contains(heard) else { return false }
            if i < source.count, !scope.contains(source[i]), !protected.contains(source[i]), heard + source[i] == word {
                i += 1
            } else {
                let changes = zip(heard, word).filter { $0 != $1 }
                guard heard.count == word.count, changes.count == 1, let (a, b) = changes.first,
                      "aeiou".contains(a), "aeiou".contains(b) else { return false }
            }
        }
        return i == source.count
    }

    static func issue(_ raw: String, _ reply: String, dictionary: [String], strict: Bool, casual: Bool = false) -> AgentIssue? {
        guard raw != reply else { return nil }
        if let risk = DictationQuality.risk(raw: raw, reply: reply, dictionary: dictionary) { return risk }
        var source = spokenLiterals(finish(raw))
        let revised = finish(reply)
        if checkedLiterals(source, strict: strict) != checkedLiterals(spokenLiterals(revised), strict: strict) { return .literal }
        // The existing permission check is the authority for the narrow "yeah, no" aside.
        if !revised.contains(/(?i)\bno\b/) {
            source = source.replacing(/(?i)\byeah,? no, (?=I (?:guess|think)\b)/, with: "")
        }
        let original = DictationQuality.contextual(source, dictionary: dictionary)
        let before = words(original, casual: casual, strict: strict)
        let proposal = spokenLiterals(revised)
        let after = words(proposal, allowQuestion: !source.contains("?"), casual: casual, strict: strict)
        if matches(before, after, dictionary: dictionary) { return nil }
        let fluent = removingStutters(original)
        guard fluent != original else { return .wording }
        return matches(words(fluent, casual: casual, strict: strict), after, dictionary: dictionary) ? nil : .wording
    }

    /// Retain independent whole sentences. If the model changed the boundaries, only
    /// consider local formatting between matching words, never inserted/deleted clauses.
    static func recover(_ raw: String, _ reply: String, dictionary: [String]) -> String? {
        let local = removingStutters(raw)
        if local != raw, issue(raw, local, dictionary: dictionary, strict: true) == nil {
            let merged = independentEdits(local, reply, dictionary: dictionary) ?? local
            return issue(raw, merged, dictionary: dictionary, strict: true) == nil ? merged : local
        }
        return independentEdits(raw, reply, dictionary: dictionary)
    }

    private static func independentEdits(_ raw: String, _ reply: String, dictionary: [String]) -> String? {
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
                if words(String(raw[range])) == words(edit) {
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
