import Foundation

/// Ambiguous sounds are hints in context, never authorization aliases.
public enum DictationQuality {

    static func contextual(_ text: String, dictionary: [String]) -> String {
        var value = text
        if dictionary.contains("Evoto"), text.contains(/(?i)\b(parity|retouching|culling|photos?|aftershoot)\b/) {
            value = value.replacing(/(?i)\b(i ?voto|ivado|a voto|e voto)\b/, with: "Evoto")
        }
        if dictionary.contains("Aftershoot"), value.contains(/(?i)\b(cull(?:ing)?|lightroom|evoto|aftershoot)\b/) {
            value = value.replacing(/(?i)\bafter shoot\b/, with: "Aftershoot")
        }
        if dictionary.contains("Firefox"), text.contains(/(?i)\b(browser|extensions?|cookies|tabs?)\b/) {
            value = value.replacing(/(?i)\bfire fox\b/, with: "Firefox")
        }
        return value
    }

    public static func ambiguous(_ text: String) -> Bool {
        text.contains(/(?i)\b(full (?:scent|sent|sand)|we['’]ll send|will send|fool send|red only)[.!?\s]*$/)
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'").replacing(/'s\b/, with: "")
            .matches(of: /[\p{L}\p{N}]+(?:'[\p{L}]+)?/).map { String($0.output) }
    }

    private static let names: Set<String> = ["safari", "firefox", "finder", "xcode", "opus", "claude", "codex",
        "evoto", "aftershoot", "mattermost", "lightroom", "t3", "haiku", "sonnet"]

    private static func markers(_ text: String) -> [String] {
        let value = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacing(/\bmerges\b/, with: "merge")
            .replacing(/\b(?:t three|t 3)\b/, with: "t3")
            .replacing(/\b(?:if|whether)\b/, with: "if")
            .replacing(/\b(?:do|does|did|can|could|should|would|must|will|is|was|are|have|has) not\b/, with: "not")
            .replacing(/\b(?:[a-z]+n't|cannot)\b/, with: "not")
        return value.matches(of: /\b(?:full[\s-]*(?:send|stop)|no(?! wait)|not|never|without|unless|except|only|until|if|before|after|approve(?:d|s)?|approval|permission|authori[sz](?:e|ed|ation)|allowed|forbidden|read[ -]only|must|maybe|perhaps|might|possibly|probably|deploy|publish|push|merge|delete|ship|sign off|go ahead|proceed)\b/)
            .map { match in
                let word = String(match.output).replacing(/[-\s]+/, with: " ")
                switch word {
                case "maybe", "perhaps", "might", "possibly": return "uncertain"
                case "fullsend": return "full send"
                case "fullstop": return "full stop"
                default: return word
                }
            }
    }

    // Canonicalize digit spellings in both directions. Comparing the ordered numeric words
    // also catches a quantity lost entirely, or "four" silently becoming "40".
    private static func quantities(_ text: String) -> [String] {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .spellOut
        let normalized = text.lowercased()
            .replacing(/\b([a-z]+)\s+the\s+\1\b/) { String($0.1) }
            .replacing(/\b(one|two|three|four|five|six|seven|eight|nine) (?=twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety)/) {
                String($0.1) + " hundred "
            }
            .replacing(/\b(?:a|one) hundred\b/, with: "one hundred")
            .replacing(/\bt (?:three|3)\b/, with: "t3")
            .replacing(/\b(?:t3|cr3)\b/, with: "")
            .replacing(/(\d),(?=\d{3}\b)/) { String($0.1) }
            .replacing(/\b(?:\d+|[a-z]+)[, ]+no wait[, ]+(?=\d|one\b|two\b|three\b|four\b|five\b|six\b|seven\b|eight\b|nine\b|ten\b)/, with: "")
            .replacing(/[+−-]?\d+(?:\.\d+)*/) { match in
                let value = String(match.output)
                guard let n = Int(value), n >= 0, String(n) == value,
                      let spelling = formatter.string(from: NSNumber(value: n)), n < 1_000_000_000 else {
                    return " " + value + " "
                }
                return " " + spelling + " "
            }
        return normalized.matches(of: /[+−-]?\d+(?:\.\d+)*|\b(?:zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion)\b/)
            .map { String($0.output) }
    }

    /// Called after echo trimming. On a mismatch retain the original, including its qualifications.
    static func risk(raw: String, reply: String, dictionary: [String] = []) -> String? {
        let source = contextual(raw, dictionary: dictionary)
        if ambiguous(source), !ambiguous(reply) { return "rewrote ambiguous approval language" }
        // "Yeah, no" can be a refusal. Only overlook it inside a hesitant
        // first-person aside, with no action or approval elsewhere in the text.
        let after = markers(reply)
        var before = markers(source)
        if before == ["no"], after.isEmpty,
           let aside = source.firstMatch(of: /(?i)\byeah,?\s+no,\s+(I\s+(?:guess|think))\b/),
           reply.localizedCaseInsensitiveContains(String(aside.1)),
           !source.contains(/(?i)\b(?:yes|okay|do it|let['’]s|should|can|please|go for it|send|allow|agree)\b/) {
            before = []
        }
        // Repeated false starts are common. Preserve the order of operational words and
        // negations while tolerating conversational restarts elsewhere in a long passage.
        let conversational: Set<String> = ["if", "uncertain", "probably", "before", "after", "only"]
        func operational(_ markers: [String]) -> [String] {
            var result: [String] = []
            for word in markers where !conversational.contains(word) {
                if word != result.last || word.hasPrefix("full ") { result.append(word) }
            }
            return result
        }
        if operational(before) != operational(after) { return "changed an instruction or approval" }
        if !Set(before).intersection(conversational).isSubset(of: after) ||
            (source.localizedCaseInsensitiveContains("definitely maybe") && !reply.localizedCaseInsensitiveContains("definitely maybe")) {
            return "removed a condition or qualification"
        }
        let original = tokens(source), revised = tokens(reply)
        let configured = dictionary.filter { !$0.contains(" ") && $0.contains(where: \.isUppercase) }.map { $0.lowercased() }
        let protected = Set(original).intersection(names.union(configured))
        func targets(_ words: [String]) -> [String] {
            words.filter(protected.contains).reduce(into: []) { result, name in
                if result.last != name { result.append(name) }
            }
        }
        if targets(original) != targets(revised) { return "changed a named target" }
        let phrases = dictionary.filter { $0.contains(" ") && $0.contains(where: \.isUppercase) }
        for name in ["mac mini", "macbook air", "visual studio", "agent context"] + phrases {
            if source.localizedCaseInsensitiveContains(name), !reply.localizedCaseInsensitiveContains(name) {
                return "removed a named target"
            }
        }
        if quantities(source) != quantities(reply) {
            // Accept a spoken year only in date/title context, never a bare pair
            // of quantities or a dotted version. Compare all remaining numbers.
            let expanded = reply.replacing(/\b((?i:in|since|from|year|during|until)|[A-Za-z]+[a-z][A-Z][a-zA-Z]*) (201[0-9])\b(?!\.\d)/) {
                let teens = ["ten", "eleven", "twelve", "thirteen", "fourteen",
                             "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"]
                guard let index = $0.2.last?.wholeNumberValue else { return String($0.0) }
                return "\($0.1) twenty " + teens[index]
            }
            if expanded == reply || !source.contains(/(?i)\btwenty (?:ten|eleven|twelve|\w+teen)\b/) ||
                quantities(source) != quantities(expanded) { return "changed a number or version" }
        }
        return nil
    }
}
