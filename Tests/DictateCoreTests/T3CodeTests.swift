import Foundation
import Testing
@testable import DictateCore

private typealias Node = T3Code.Node

private func text(_ value: String) -> Node { Node(role: "AXStaticText", text: value) }
private func heading(_ author: String) -> Node { Node(role: "AXHeading", children: [text(author)]) }
private func paragraph(_ children: Node...) -> Node { Node(role: "AXGroup", children: children) }
private func strong(_ value: String) -> Node { Node(role: "AXGroup", subrole: "AXStrongStyleGroup", children: [text(value)]) }
private func code(_ value: String) -> Node { Node(role: "AXGroup", subrole: "AXCodeStyleGroup", children: [text(value)]) }
private func message(_ author: String, _ blocks: Node...) -> Node {
    Node(role: "AXGroup", children: [Node(role: "AXGroup", children: [heading(author)] + blocks)])
}
private func toolRow(_ label: String) -> Node {
    Node(role: "AXGroup", children: [Node(role: "AXButton", children: [text(label)])])
}
private func thread(_ items: Node...) -> Node { Node(role: "AXWebArea", children: items) }
private let footer: [Node] = [Node(role: "AXButton"), Node(role: "AXButton"), Node(role: "AXButton"), paragraph(text("11:51 PM"))]

@Test func readsTheLastAgentMessageAfterYourLastMessage() {
    let tree = thread(
        message("You", paragraph(text("First question"))),
        message("T3 Code", paragraph(text("Old answer."))),
        message("You", paragraph(text("Second question"))),
        toolRow("Ran 2 commands"),
        message("T3 Code", paragraph(text("Looking into it."))),
        toolRow("Ran 1 command"),
        message("T3 Code", paragraph(text("Here is the "), strong("answer"), text(": it works.")))
    )
    #expect(T3Code.latestReply(in: tree) == .text("Here is the answer: it works."))
}

@Test func inlineRunsJoinAndBlocksBecomeLines() {
    let list = Node(role: "AXList", subrole: "AXContentList", children: [
        Node(role: "AXGroup", children: [Node(role: "AXListMarker"), strong("Fixed:"), text(" the "), code("Reader"), text(" pump.")]),
        Node(role: "AXGroup", children: [Node(role: "AXListMarker"), text("Tests pass.")]),
    ])
    let reply = Node(role: "AXGroup", children: [Node(role: "AXGroup", children:
        [heading("T3 Code"), paragraph(text("Done.")), list] + footer)])
    let tree = thread(message("You", paragraph(text("Go"))), reply)
    #expect(T3Code.latestReply(in: tree) == .text("Done.\nFixed: the Reader pump.\nTests pass."))
}

@Test func multiLineCodeIsSummarized() {
    let tree = thread(message("You", paragraph(text("Show me"))),
                      message("T3 Code", paragraph(text("Run:")), paragraph(code("swift build\nswift test\n"))))
    #expect(T3Code.latestReply(in: tree) == .text("Run:\ncode block, 2 lines."))
}

@Test func noAgentMessageSinceYoursMeansNoReplyYet() {
    let tree = thread(message("T3 Code", paragraph(text("Earlier."))), message("You", paragraph(text("Now?"))),
                      toolRow("Running lsof"))
    #expect(T3Code.latestReply(in: tree) == .noReply)
}

@Test func yourMessageScrolledAwayStillFindsTheReply() {
    let tree = thread(message("T3 Code", paragraph(text("Part one."))), message("T3 Code", paragraph(text("Part two."))))
    #expect(T3Code.latestReply(in: tree) == .text("Part two."))
}

@Test func treesThatArentAThreadReadNothing() {
    #expect(T3Code.latestReply(in: thread(paragraph(text("Settings")), Node(role: "AXHeading", children: [text("General")]))) == nil)
    // A Markdown heading inside a reply isn't mistaken for an author.
    let tree = thread(message("You", paragraph(text("Plan?"))),
                      message("T3 Code", Node(role: "AXHeading", children: [text("Plan")]), paragraph(text("Step one."))))
    #expect(T3Code.latestReply(in: tree) == .text("Plan\nStep one."))
}

@Test func recordedThreadFromT3CodeBeta() throws {
    // Structure recorded from T3 Code Beta (server 0.1.10) with every word replaced.
    let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/t3-thread.json")
    let tree = try JSONDecoder().decode(Node.self, from: Data(contentsOf: url))
    guard case .text(let reply) = T3Code.latestReply(in: tree) else { Issue.record("no reply"); return }
    let lines = reply.components(separatedBy: "\n")
    #expect(lines.first == "word18, word19 word20: word21 word22 word23 word24 word25 word26 word27. word28 word29 word30 word31 word32 word33 word34.")
    // List items are their own lines, with bold labels joined into them.
    #expect(lines[1].hasPrefix("word35 word36: word37"))
    // The footer (buttons and time) and the user's message are left out.
    #expect(!reply.contains("11:51 PM"))
    #expect(!reply.contains("word1 "))
    #expect(!reply.contains("Ran 2 commands"))
    // Six paragraphs and eleven list items, counted from the fixture.
    #expect(lines.count == 17)
}

@Test func correctionInputExcludesRepliesAndToolRows() {
    let tree = thread(message("You", paragraph(text("Old draft"))),
                      message("You", paragraph(text("Please check "), strong("Evoto"), text(" today."))),
                      toolRow("Sent"), message("T3 Code", paragraph(text("Answer"))))
    #expect(T3Code.latestUserText(in: tree) == "Please check Evoto today.")
    #expect(T3Code.latestUserText(in: thread(message("T3 Code", paragraph(text("Answer"))))) == nil)
}
