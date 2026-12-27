import Foundation

/// One unit the reader synthesizes and the pill shows: a sentence, or part of a long one.
public struct ReadClause: Equatable, Sendable {
    /// What Kokoro speaks: normalized for listening, words joined by single spaces.
    public let text: String
    public let words: [String]
    /// UTF-16 range in the original text, for highlighting it in place later.
    public let sourceRange: NSRange
}

/// Turns text written for the eye into clauses written for the ear. Pure; see ReadTextTests.
public enum ReadText {
    /// Sentences longer than this many characters are split at the clause mark nearest their middle,
    /// so the first audio starts quickly and every chunk stays on Kokoro's fast, clean path.
    public static let clauseLength = 70
    /// Unpunctuated runs (tables, log lines, JSON) longer than this are split at a word boundary
    /// near their middle so a single clause never produces a huge Core ML tensor or ticker row.
    public static let maxUnpunctuatedClauseLength = 200

    private struct Word {
        var text: String
        var range: NSRange
        /// The source ended a sentence or a block (line, list item, heading) after this word.
        var endsSentence = false
    }

    public static func clauses(from source: String, clauseLength: Int = clauseLength) -> [ReadClause] {
        sentences(words(in: source)).flatMap { split($0, clauseLength: clauseLength) }.map { words in
            let first = words[0].range, last = words[words.count - 1].range
            return ReadClause(text: words.map(\.text).joined(separator: " "), words: words.map(\.text),
                              sourceRange: NSRange(location: first.location, length: NSMaxRange(last) - first.location))
        }
    }

    // MARK: Words

    private static func words(in source: String) -> [Word] {
        let string = source as NSString
        var words: [Word] = []
        var location = 0
        var inFence = false, fenceStart = 0, fenceLines = 0
        while location < string.length {
            let lineRange = string.lineRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(lineRange)
            var content = lineRange
            // Drop the line terminator from the range we tokenize.
            while content.length > 0, let scalar = Unicode.Scalar(string.character(at: NSMaxRange(content) - 1)),
                  CharacterSet.newlines.contains(scalar) {
                content.length -= 1
            }
            let line = string.substring(with: content)
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if inFence {
                    let range = NSRange(location: fenceStart, length: NSMaxRange(content) - fenceStart)
                    words.append(contentsOf: spoken("code block, \(fenceLines) \(fenceLines == 1 ? "line" : "lines").",
                                                    range: range))
                    inFence = false
                } else {
                    inFence = true; fenceStart = content.location; fenceLines = 0
                }
                continue
            }
            if inFence { fenceLines += 1; continue }
            let lineWords = tokenize(line, offset: content.location)
            guard !lineWords.isEmpty else { continue }
            words.append(contentsOf: lineWords)
            // A line ends its sentence: list items, headings and paragraphs are read as separate thoughts.
            words[words.count - 1].endsSentence = true
        }
        if inFence {
            let range = NSRange(location: fenceStart, length: string.length - fenceStart)
            words.append(contentsOf: spoken("code block, \(fenceLines) \(fenceLines == 1 ? "line" : "lines").", range: range))
        }
        return words
    }

    /// Replacement text that stands for one source range: every word points at the whole range.
    private static func spoken(_ text: String, range: NSRange) -> [Word] {
        var words = text.split(separator: " ").map { Word(text: String($0), range: range) }
        if !words.isEmpty { words[words.count - 1].endsSentence = true }
        return words
    }

    // Computed: Regex isn't Sendable, so it can't be a static stored constant under Swift 6.
    private static var listMarker: Regex<Substring> { /^\s*(?:[-*+•]|\d{1,3}[.)])\s+/ }
    private static var headingMarker: Regex<Substring> { /^\s*#{1,6}\s+/ }
    private static var quoteMarker: Regex<Substring> { /^\s*(?:>\s*)+/ }

    private static func tokenize(_ line: String, offset: Int) -> [Word] {
        var skip = 0
        for marker in [listMarker, headingMarker, quoteMarker] {
            if let match = line.prefixMatch(of: marker) {
                skip = line.utf16.distance(from: line.startIndex, to: match.range.upperBound)
                break
            }
        }
        let nsLine = line as NSString
        var words: [Word] = []
        var index = skip
        while index < nsLine.length {
            // Find the next whitespace-delimited token.
            while index < nsLine.length, isSpace(nsLine.character(at: index)) { index += 1 }
            let start = index
            while index < nsLine.length, !isSpace(nsLine.character(at: index)) { index += 1 }
            guard index > start else { continue }
            let range = NSRange(location: start, length: index - start)
            let token = nsLine.substring(with: range)
            let sourceRange = NSRange(location: offset + start, length: range.length)
            let spoken = speak(token, range: sourceRange)
            // "good 🎉." leaves only "." once the emoji goes: keep it on the word before.
            let marks = token.filter { ".!?…,;:".contains($0) }
            if spoken.isEmpty, !marks.isEmpty, marks.count == token.filter({ $0.isPunctuation }).count, !words.isEmpty {
                words[words.count - 1].text += String(marks.prefix(1))
                words[words.count - 1].endsSentence = endsSentence(words[words.count - 1].text)
                continue
            }
            words.append(contentsOf: spoken)
        }
        return words
    }

    private static func isSpace(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.whitespaces.contains(scalar)
    }

    private static var url: Regex<(Substring, Substring)> { /^(?:https?:\/\/|www\.)([^\/\s?#]+)/ }

    /// One source token as zero or more spoken words.
    private static func speak(_ token: String, range: NSRange) -> [Word] {
        // Markdown marks go first, so brackets and quotes inside them are trimmed too:
        // "`{grid," was read as "{grid" and "**(a)**" as "(a".
        let token = String(token.unicodeScalars.filter { !"*`~".unicodeScalars.contains($0) })
        // Keep closing punctuation outside the URL so "see https://x.com." still ends a sentence.
        var core = Substring(token)
        var tail = ""
        while let last = core.last, ".,;:!?)]}\"'”’".contains(last) {
            tail = String(last) + tail; core = core.dropLast()
        }
        var lead = Substring(core)
        while let first = lead.first, "([{\"'“‘".contains(first) { lead = lead.dropFirst() }
        if let match = lead.firstMatch(of: url) {
            var host = String(match.output.1)
            if host.hasPrefix("www.") { host.removeFirst(4) }
            let marks = tail.filter { ".,;:!?".contains($0) }.prefix(1)
            return spoken("link to \(host)\(marks)", range: range).map { word in
                var word = word; word.endsSentence = endsSentence(word.text); return word
            }
        }
        // Emoji aren't words. Underscores at the edges are emphasis; inside a word
        // they're word breaks (snake_case), so they're handled with the other code-shaped words.
        let stripped = String(String(lead).unicodeScalars.filter { !isEmoji($0) })
        let text = stripped.trimmingCharacters(in: CharacterSet(charactersIn: "_").union(.whitespaces))
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else {
            if let word = symbolWords[text] { return word.isEmpty ? [] : [Word(text: word, range: range)] }
            // A dash or arrow between words marks a clause boundary; other lone punctuation isn't spoken.
            return ["—", "–", "-", "--", "→", "->", "=>"].contains(text) ? [Word(text: "—", range: range)] : []
        }
        // Clause and sentence marks stay on the last word; closing brackets and quotes aren't spoken.
        let marks = tail.filter { ".,;:!?…".contains($0) }
        let said = technical(text).split(separator: " ").map(String.init)
        guard !said.isEmpty else { return [] }
        return said.enumerated().map { index, word in
            let text = index == said.count - 1 ? word + marks : word
            return Word(text: text, range: range, endsSentence: endsSentence(text))
        }
    }

    /// Keys and symbols agents write in prose, as Kokoro should say them.
    private static let symbolWords: [String: String] = [
        "&": "and", "+": "plus", "⌥": "option", "⌘": "command", "⇧": "shift", "⌃": "control", "=": "equals",
    ]

    private static let codeExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "json", "md", "py", "rs", "go", "sh", "yml", "yaml", "toml",
        "html", "css", "txt", "wav", "sqlite", "plist", "rb", "java", "kt", "c", "h", "cpp", "m", "mm",
    ]

    /// Code-shaped words in plain English. Kokoro guesses at them otherwise: measured, `fn` came out
    /// as "effin effen", `T3` as "text", and a snake_case name as gibberish.
    static func technical(_ word: String) -> String {
        var text = word
        for (symbol, spoken) in symbolWords where symbol != "&" && symbol != "+" && symbol != "=" {
            text = text.replacingOccurrences(of: symbol, with: " \(spoken) ")
        }
        if text.contains("+"), text.count > 1 { text = text.replacingOccurrences(of: "+", with: " plus ") }
        // Percent-encoded IDs (command%3Amcp%3A…) and UUIDs: nothing a listener needs, read as letter salad.
        if text.contains("%"), let decoded = text.removingPercentEncoding { text = decoded }
        text = text.replacing(/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/, with: " ")
        // Template and generic brackets: thumbnail-grid:${id} and Readonly<Record<Mode> are words around them.
        for mark in ["${", "{", "}", "<", ">"] { text = text.replacingOccurrences(of: mark, with: " ") }
        // An id of colon-joined parts (thread:delegated-task:command) is read part by part.
        if text.filter({ $0 == ":" }).count > 1, text.firstMatch(of: /\d:\d/) == nil {
            text = text.replacingOccurrences(of: ":", with: " ")
        }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.contains(" ") { return text.split(separator: " ").map { technical(String($0)) }.joined(separator: " ") }
        switch text.lowercased() {
        case "fn": return "F N"
        case "esc": return "escape"
        default: break
        }
        // Commit hashes: nothing a listener needs.
        if (7...40).contains(text.count), text.allSatisfy(\.isHexDigit),
           text.contains(where: \.isNumber), text.contains(where: \.isLetter) {
            return ""
        }
        // Command-line flags: --t3-latest is "t 3 latest".
        if text.hasPrefix("-"), let first = text.drop(while: { $0 == "-" }).first, first.isLetter {
            text = text.drop(while: { $0 == "-" }).replacingOccurrences(of: "-", with: " ")
            return text.split(separator: " ").map { technical(String($0)) }.joined(separator: " ")
        }
        // Paths: the file is what matters.
        if text.contains("/"), let last = text.split(separator: "/").last { text = String(last) }
        var line = ""
        // file:line, file:12-20 or file:4,886-897 (the first line is enough), but never a time like 3:30.
        if let match = text.firstMatch(of: /^(.*[A-Za-z].*?):(\d+)(?:[-–]\d+)?(?:,\d+(?:[-–]\d+)?)*(?::\d+)?$/) {
            line = " line \(match.output.2)"; text = String(match.output.1)
        }
        // A bare line reference after a file named earlier: "(residency :845)".
        if let match = text.wholeMatch(of: /:(\d+)(?:[-–]\d+)?/) { return "line \(match.output.1)" }
        // A call: readAloud() (the closing bracket may already be gone with the trailing punctuation).
        while text.hasSuffix("(") || text.hasSuffix(")") { text.removeLast() }
        // A file name: Reader.swift is "Reader dot swift".
        if let dot = text.lastIndex(of: "."), codeExtensions.contains(text[text.index(after: dot)...].lowercased()),
           text[..<dot].contains(where: \.isLetter) {
            return words(in: String(text[..<dot])) + " dot " + text[text.index(after: dot)...].lowercased() + line
        }
        // Member access in code: DictationModel.readAloud.
        if text.contains("."), text.split(separator: ".").allSatisfy({ $0.first?.isLetter == true }),
           text.contains(where: \.isUppercase) {
            text = text.replacingOccurrences(of: ".", with: " ")
        }
        return text.split(separator: " ").map { words(in: String($0)) }.joined(separator: " ") + line
    }

    /// Splits snake_case and camelCase, and letters from the digits after them (T3 is "T 3").
    /// Digits before letters stay together, so ordinals like 14th read normally.
    private static func words(in identifier: String) -> String {
        let characters = Array(identifier.replacingOccurrences(of: "_", with: " "))
        var result = ""
        for (index, character) in characters.enumerated() {
            if index > 0, character != " ", characters[index - 1] != " " {
                let previous = characters[index - 1]
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                let lowerToUpper = previous.isLowercase && character.isUppercase
                let acronymEnd = previous.isUppercase && character.isUppercase && next?.isLowercase == true
                let letterToDigit = previous.isLetter && character.isNumber
                let digitToUpper = previous.isNumber && character.isUppercase
                if lowerToUpper || acronymEnd || letterToDigit || digitToUpper { result.append(" ") }
            }
            result.append(character)
        }
        return result.split(separator: " ").joined(separator: " ")
    }

    private static func isEmoji(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        if properties.isEmojiPresentation { return true }
        // Text-style emoji (©, ❤) count only above ASCII so digits, # and * stay readable.
        if properties.isEmoji, scalar.value > 0x7F, !properties.isAlphabetic { return true }
        // Variation selectors and joiners that glue emoji together.
        return scalar.value == 0xFE0F || scalar.value == 0x200D
    }

    private static func endsSentence(_ text: String) -> Bool {
        var text = Substring(text)
        while let last = text.last, ")]}\"'”’".contains(last) { text = text.dropLast() }
        guard let last = text.last else { return false }
        return ".!?…".contains(last)
    }

    // MARK: Sentences and clauses

    private static func sentences(_ words: [Word]) -> [[Word]] {
        var sentences: [[Word]] = [], current: [Word] = []
        for word in words {
            if word.text == "—" {
                // A dash marks a clause boundary; it isn't spoken on its own.
                if !current.isEmpty { current[current.count - 1].text += " —" }
                continue
            }
            current.append(word)
            if word.endsSentence { sentences.append(current); current = [] }
        }
        if !current.isEmpty { sentences.append(current) }
        return sentences
    }

    private static func length(_ words: ArraySlice<Word>) -> Int {
        words.reduce(0) { $0 + $1.text.count } + max(0, words.count - 1)
    }

    private static func split(_ sentence: [Word], clauseLength: Int) -> [[Word]] {
        var result: [[Word]] = []
        func recurse(_ words: ArraySlice<Word>) {
            guard length(words) > clauseLength else { result.append(Array(words)); return }
            let middle = length(words) / 2
            var best: Int?, bestDistance = Int.max, position = 0
            for index in words.indices.dropLast() {
                position += words[index].text.count + 1
                guard let last = words[index].text.last, ",;:—–".contains(last) else { continue }
                let distance = abs(position - middle)
                if distance < bestDistance { best = index; bestDistance = distance }
            }
            if let best {
                recurse(words[words.startIndex...best])
                recurse(words[(best + 1)...])
                return
            }
            // No clause mark: keep ordinary sentences whole, but split pathological unpunctuated runs
            // at the word boundary nearest their middle.
            guard length(words) > maxUnpunctuatedClauseLength, words.count > 1 else {
                result.append(Array(words)); return
            }
            var cut = words.startIndex, bestGap = Int.max, cursor = 0
            for index in words.indices.dropLast() {
                cursor += words[index].text.count + 1
                let gap = abs(cursor - middle)
                if gap < bestGap { cut = index; bestGap = gap }
            }
            recurse(words[words.startIndex...cut])
            recurse(words[(cut + 1)...])
        }
        recurse(sentence[...])
        // The dash was folded into the previous word for splitting; don't speak it.
        return result.map { clause in
            clause.map { word in
                var word = word
                if word.text.hasSuffix(" —") { word.text = String(word.text.dropLast(2)) + "," }
                return word
            }
        }
    }

    // MARK: Word timing

    /// Estimated start time of each word, in seconds, across `duration` of audio.
    /// Kokoro doesn't report word boundaries, so letters set the pace and punctuation adds pauses.
    public static func wordStarts(_ words: [String], duration: Double) -> [Double] {
        guard !words.isEmpty, duration > 0 else { return words.map { _ in 0 } }
        let weights = words.map { word -> Double in
            let letters = Double(word.filter { $0.isLetter || $0.isNumber }.count)
            var weight = max(1, letters) + 2
            if let last = word.last {
                if ".!?…".contains(last) { weight += 6 } else if ",;:".contains(last) { weight += 3 }
            }
            return weight
        }
        let total = weights.reduce(0, +)
        var starts: [Double] = [], elapsed = 0.0
        for weight in weights {
            starts.append(elapsed / total * duration)
            elapsed += weight
        }
        return starts
    }

    /// Word start times from Kokoro's own per-token frame durations: exact, unlike the estimate above.
    /// Tokens are BOS, one per phoneme scalar, EOS; spaces in the phonemes separate words.
    /// Nil when the tokens can't be lined up with the phonemes.
    static func spokenWordStarts(phonemes: String, tokens: Int, durations: [Int32], samples: Int) -> [Double]? {
        let scalars = Array(phonemes.unicodeScalars)
        guard tokens == scalars.count + 2, durations.count == tokens, samples > 0 else { return nil }
        let frames = durations.reduce(0) { $0 + Int($1) }
        guard frames > 0 else { return nil }
        let secondsPerFrame = Double(samples) / Double(frames) / 24_000
        var starts: [Double] = []
        var elapsed = Int(durations[0])  // BOS carries the leading silence
        var wordStart: Int?, hasSound = false
        for (index, scalar) in scalars.enumerated() {
            if scalar == " " {
                if let start = wordStart, hasSound { starts.append(Double(start) * secondsPerFrame) }
                wordStart = nil
            } else {
                if wordStart == nil { wordStart = elapsed; hasSound = false }
                // Punctuation alone isn't a word.
                if scalar.properties.isAlphabetic { hasSound = true }
            }
            elapsed += Int(durations[index + 1])
        }
        if let start = wordStart, hasSound { starts.append(Double(start) * secondsPerFrame) }
        return starts.isEmpty ? nil : starts
    }

    /// Spoken words don't always match written ones ("23" is two spoken words), so map in order.
    static func align(_ spoken: [Double], toWords count: Int) -> [Double] {
        guard !spoken.isEmpty, count > 0 else { return Array(repeating: 0, count: count) }
        if spoken.count == count { return spoken }
        return (0..<count).map { spoken[min(spoken.count - 1, $0 * spoken.count / count)] }
    }

    /// The word being spoken `time` seconds into a clause.
    public static func wordIndex(at time: Double, starts: [Double]) -> Int {
        guard !starts.isEmpty else { return 0 }
        return max(0, (starts.lastIndex { $0 <= time } ?? 0))
    }
}
