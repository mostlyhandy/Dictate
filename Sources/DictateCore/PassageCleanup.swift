import Foundation

/// Split only standalone agent dictations at sentence boundaries. Never send cancelled
/// recordings to the service. A partial failure restores the entire original dictation.
public enum PassageCleanup {
    static func passages(_ raw: String) -> [String] {
        let words = raw.split(whereSeparator: \.isWhitespace)
        guard words.count >= 300 else { return [raw] }
        let count = words.count >= 650 ? 3 : 2
        var parts: [String] = [], start = raw.startIndex
        for i in 1..<count {
            let target = words.count * i / count
            let candidates = (target - 60)...(target + 60)
            guard let cut = candidates.filter({ n in
                guard let last = words[n - 1].last, ".?!".contains(last), words[n].first?.isUppercase == true,
                      words[n - 1].count > 2 else { return false }
                return !["actually", "sorry", "wait", "no", "instead", "rather", "i mean"].contains {
                    raw[words[n].startIndex...].prefix(12).lowercased().hasPrefix($0)
                }
            }).min(by: { abs($0 - target) < abs($1 - target) }) else { return [raw] }
            let end = words[cut].startIndex
            parts.append(raw[start..<end].trimmingCharacters(in: .whitespacesAndNewlines))
            start = end
        }
        parts.append(String(raw[start...]))
        return parts
    }

    @MainActor public static func run(_ raw: String, style: DictationStyle, context: CursorContext?,
                           cleaner: any TranscriptCleaner, split: Bool = true, dictionary: [String] = [],
                           aliases: [String: String] = [:],
                           assemble: (String) -> String) async -> CleanupResult {
        let agent = style == .agent
        let standalone = context.map { $0.before.allSatisfy(\.isWhitespace) && $0.after.allSatisfy(\.isWhitespace) } ?? true
        let parts = split && agent && standalone ? passages(raw) : [raw]
        let start = ContinuousClock.now
        let prompts = parts.map { assemble(agent ? DictationQuality.contextual($0, dictionary: dictionary) : $0) }
        if parts.count == 1 {
            return await Cleanup.run(raw: raw, prompt: prompts[0], cleaner: cleaner,
                                     check: .dictation(context: context, agent: agent, dictionary: dictionary, aliases: aliases))
        }
        let results = await withTaskGroup(of: (Int, CleanupResult).self) { group in
            for index in parts.indices {
                group.addTask {
                    let result = await Cleanup.run(raw: parts[index], prompt: prompts[index], cleaner: cleaner,
                        hedgeAfter: nil, check: .dictation(context: context, dictionary: dictionary, aliases: aliases))
                    return (index, result)
                }
            }
            var values: [(Int, CleanupResult)] = []
            for await pair in group { values.append(pair) }
            return values.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let text = results.map(\.text).joined(separator: "\n\n")
        let failure = results.compactMap(\.reason).first
        let risk = Cleanup.rejection(of: text, raw: raw, context: context) ?? DictationQuality.risk(raw: raw, reply: text, dictionary: dictionary)
        let reason = failure ?? risk.map { CleanupFallback(.rejected, $0) }
        return CleanupResult(text: reason == nil ? text : raw, milliseconds: elapsedMs(since: start),
                             fallback: reason != nil, firstTokenMs: results.compactMap(\.firstTokenMs).min(),
                             reason: reason, trimmed: results.compactMap(\.trimmed).first)
    }
}
