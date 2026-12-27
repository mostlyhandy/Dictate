import ApplicationServices
import Foundation

/// Everything specific to T3 Code lives here, so a T3 plugin API can replace it later.
/// Observed on T3 Code Beta (server 0.1.10), November 2026.
public enum T3Code {
    public static let bundleID = "com.t3tools.t3code"
    /// Screen-reader-only headings that start each message in the thread.
    static let userAuthor = "You"
    static let agentAuthor = "T3 Code"

    /// A plain copy of the part of T3's accessibility tree the extractor needs. Codable for test fixtures.
    public struct Node: Codable, Equatable, Sendable {
        public var role: String
        public var subrole: String?
        /// Only for `AXStaticText`.
        public var text: String?
        public var children: [Node]
        public init(role: String, subrole: String? = nil, text: String? = nil, children: [Node] = []) {
            self.role = role; self.subrole = subrole; self.text = text; self.children = children
        }
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            role = try values.decode(String.self, forKey: .role)
            subrole = try values.decodeIfPresent(String.self, forKey: .subrole)
            text = try values.decodeIfPresent(String.self, forKey: .text)
            children = try values.decodeIfPresent([Node].self, forKey: .children) ?? []
        }
    }

    public enum Reply: Equatable, Sendable {
        case text(String)
        /// The thread is there, but the agent hasn't said anything since your last message.
        /// (Not `none`: inside `Reply?` that would read as nil.)
        case noReply
    }

    /// The agent's last message after your last message, as lines for listening.
    /// Nil when the tree doesn't look like a T3 thread at all.
    public static func latestReply(in root: Node) -> Reply? {
        var messages: [(author: String, container: Node, heading: Int)] = []
        collectMessages(root, into: &messages)
        guard !messages.isEmpty else { return nil }
        let lastUser = messages.lastIndex { $0.author == userAuthor }
        // Your message may have scrolled out of the rendered list during a long turn: then the last
        // agent message on screen is the reply.
        let candidates = messages[(lastUser.map { $0 + 1 } ?? 0)...].filter { $0.author == agentAuthor }
        guard let reply = candidates.last else { return .noReply }
        // A finished response ends with a footer: Copy, Fork and Reply buttons, then its time.
        let body = reply.container.children[(reply.heading + 1)...].prefix { $0.role != "AXButton" }
        let lines = body.flatMap(blockLines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.wholeMatch(of: timestamp) == nil }
        return lines.isEmpty ? .noReply : .text(lines.joined(separator: "\n"))
    }

    static func latestUserText(in root: Node) -> String? {
        var messages: [(author: String, container: Node, heading: Int)] = []
        collectMessages(root, into: &messages)
        guard let last = messages.last(where: { $0.author == userAuthor }) else { return nil }
        return last.container.children[(last.heading + 1)...].prefix { $0.role != "AXButton" }
            .flatMap(blockLines).joined(separator: "\n")
    }

    public struct Capture: Sendable {
        public let tree: Node
        public let reply: Reply?
        public let elements: Int
        public let milliseconds: Double
    }

    /// Reads the front T3 window. Chromium builds its accessibility tree only after being asked
    /// (`AXManualAccessibility`, set by `prepare`), so a first attempt may find nothing; retry briefly.
    public static func capture(pid: pid_t, bundleURL: URL?, attempts: Int = 4) async -> Capture? {
        await TextAccessibility.shared.prepare(pid: pid, bundleURL: bundleURL)
        let clock = ContinuousClock()
        for attempt in 0..<attempts {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(250)) }
            let start = clock.now
            guard let (tree, count) = await TextAccessibility.shared.t3Tree(pid: pid) else { continue }
            let elapsed = clock.now - start
            let milliseconds = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
            let reply = latestReply(in: tree)
            if reply == nil, attempt < attempts - 1 { continue }
            return Capture(tree: tree, reply: reply, elements: count, milliseconds: milliseconds)
        }
        return nil
    }

    private static func text(_ node: Node) -> String {
        node.role == "AXStaticText" ? node.text ?? "" : node.children.map(text).joined()
    }

    /// Anchored on roles and author headings only; T3's CSS class names change between builds.
    private static func collectMessages(_ node: Node, into messages: inout [(author: String, container: Node, heading: Int)]) {
        if let index = node.children.firstIndex(where: { $0.role == "AXHeading" }),
           node.children[..<index].allSatisfy({ text($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            let author = text(node.children[index]).trimmingCharacters(in: .whitespacesAndNewlines)
            if author == userAuthor || author == agentAuthor {
                messages.append((author, node, index))
                return
            }
        }
        for child in node.children { collectMessages(child, into: &messages) }
    }

    private static var timestamp: Regex<Substring> { /(?:[A-Z][a-z]+,? )?\d{1,2}:\d{2}(?:\s?[AP]M)?/ }

    private static func isInline(_ node: Node) -> Bool {
        switch node.role {
        case "AXStaticText", "AXLink": true
        // Bold, italic, inline code and the like: part of the sentence around them.
        case "AXGroup": node.subrole?.hasSuffix("StyleGroup") == true
        default: false
        }
    }

    /// Paragraphs, list items and headings become lines; inline runs inside them join as written.
    private static func blockLines(_ node: Node) -> [String] {
        if isInline(node) { return [inlineText(node)] }
        switch node.role {
        case "AXButton", "AXListMarker", "AXImage": return []
        default: break
        }
        var lines: [String] = [], current = ""
        for child in node.children {
            if isInline(child) {
                let piece = inlineText(child)
                if piece.contains("\n") {
                    // A multi-line code block: say what it is rather than reading it out.
                    if !current.isEmpty { lines.append(current); current = "" }
                    let count = piece.split(separator: "\n", omittingEmptySubsequences: true).count
                    lines.append("code block, \(count) \(count == 1 ? "line" : "lines").")
                } else {
                    current += piece
                }
            } else {
                if !current.isEmpty { lines.append(current); current = "" }
                lines += blockLines(child)
            }
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    private static func inlineText(_ node: Node) -> String {
        node.role == "AXStaticText" ? node.text ?? "" : node.children.map(inlineText).joined()
    }
}

extension TextAccessibility {
    /// A bounded copy of the focused T3 window's web content, or nil if there isn't one yet.
    func t3Tree(pid: pid_t, limit: Int = 5_000) -> (node: T3Code.Node, count: Int)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window = copy(app, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        // The thread lives in the window's web area; find it breadth-first, close to the top.
        var queue = [window as! AXUIElement], visited = 0
        var webArea: AXUIElement?
        while !queue.isEmpty, visited < 200 {
            let element = queue.removeFirst(); visited += 1
            if copy(element, kAXRoleAttribute) as? String == "AXWebArea" { webArea = element; break }
            queue += children(element)
        }
        guard let webArea else { return nil }
        var count = 0
        // One IPC round trip per element instead of four.
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXChildrenAttribute] as CFArray
        func build(_ element: AXUIElement, depth: Int) -> T3Code.Node? {
            guard count < limit, depth < 80 else { return nil }
            count += 1
            // Children don't inherit the app's timeout; a hung renderer must not hold up dictation's AX calls.
            AXUIElementSetMessagingTimeout(element, 0.25)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
                  let list = values as? [Any], list.count == 4 else { return nil }
            let role = list[0] as? String ?? ""
            let subrole = list[1] as? String
            let text = role == "AXStaticText" ? list[2] as? String : nil
            let kids = role == "AXStaticText" ? [] : (list[3] as? [AXUIElement] ?? []).compactMap { build($0, depth: depth + 1) }
            return T3Code.Node(role: role, subrole: subrole, text: text, children: kids)
        }
        guard let node = build(webArea, depth: 0) else { return nil }
        return (node, count)
    }

    private func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }

    private func children(_ element: AXUIElement) -> [AXUIElement] {
        copy(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
}
