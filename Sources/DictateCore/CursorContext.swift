import AppKit

/// Text already in the focused field on either side of the cursor (or selection), so a dictation
/// dropped into the middle of a sentence joins it.
public struct CursorContext: Equatable, Sendable {
    public var before: String
    public var after: String
    public init(before: String, after: String) { self.before = before; self.after = after }

    /// The text before ends partway through a sentence, so the dictation continues it.
    public var midSentence: Bool {
        let line = before.reversed().drop { $0 == " " || $0 == "\t" }
        guard let last = line.first, !last.isNewline else { return false }
        return !".!?".contains(last)
    }

    /// Adds the spaces a paste needs to sit between its neighbours. Cleanup output is trimmed.
    public func joined(_ text: String) -> String {
        var text = text
        if let last = before.last, !last.isWhitespace, !"([{“‘\"'/-".contains(last),
           let first = text.first, !first.isWhitespace, !",.;:!?)]}”’%".contains(first) {
            text = " " + text
        }
        if let next = after.first, next.isLetter || next.isNumber, let end = text.last, !end.isWhitespace {
            text += " "
        }
        return text
    }

    /// Electron builds its accessibility tree only when asked, and forgets later, so ask at every Fn press
    /// while the app is in front. Chromium browsers wake a lighter mode when their role is read.
    @MainActor public static func prepare(_ target: DictationTarget) async {
        guard let pid = target.pid else { return }
        let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL
        await TextAccessibility.shared.prepare(pid: pid, bundleURL: bundleURL)
    }

    /// Nil means unknown, never an empty field: callers then paste without join corrections.
    @MainActor public static func read(pid: pid_t?, limit: Int = 256) async -> CursorContext? {
        // Focus moved to another app since Fn went down: its text says nothing about this dictation.
        // Asking the app itself avoids the system-wide query, which failed transiently (-25204) in testing.
        guard let pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        let context = await TextAccessibility.shared.context(pid: pid, limit: limit)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        return context
    }

    /// Up to `limit` UTF-16 units each side, trimmed inward to keep composed characters whole.
    static func slice(_ string: NSString, selection: NSRange, limit: Int) -> CursorContext? {
        guard selection.location >= 0, selection.length >= 0, selection.location <= string.length,
              selection.length <= string.length - selection.location else { return nil }
        let end = NSMaxRange(selection)
        for boundary in [selection.location, end] where boundary < string.length {
            guard string.rangeOfComposedCharacterSequence(at: boundary).location == boundary else { return nil }
        }
        let limit = min(256, max(0, limit))
        var start = max(0, selection.location - limit), stop = min(string.length, end + limit)
        if start < selection.location {
            let cluster = string.rangeOfComposedCharacterSequence(at: start)
            if cluster.location < start { start = NSMaxRange(cluster) }
        }
        if stop < string.length {
            stop = string.rangeOfComposedCharacterSequence(at: stop).location
        }
        return CursorContext(before: string.substring(with: NSRange(location: start, length: selection.location - start)),
                             after: string.substring(with: NSRange(location: end, length: stop - end)))
    }
}
