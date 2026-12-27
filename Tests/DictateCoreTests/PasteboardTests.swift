import AppKit
import Testing
@testable import DictateCore

@Test @MainActor func selectionCopyRestoresTextAndNonTextClipboards() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let original = Data("{\\rtf1\\ansi User's clipboard}".utf8)
    for copiedType in [NSPasteboard.PasteboardType.string, .png] {
        board.clearContents()
        board.setString("User's clipboard", forType: .string)
        board.setData(original, forType: .rtf)
        let pasteboard = DictationPasteboard(pasteboard: board) { key in
            #expect(key == 8)
            board.clearContents()
            if copiedType == .string { board.setString("Selection", forType: .string) }
            else { board.setData(Data([4, 5, 6]), forType: copiedType) }
            return true
        }
        let text = await pasteboard.copiedText()
        #expect(text == (copiedType == .string ? "Selection" : nil))
        #expect(board.string(forType: .string) == "User's clipboard")
        #expect(board.data(forType: .rtf) == original)
    }
}

@Test @MainActor func selectionCopyDoesNotRestoreAfterNewUserInput() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.setString("Original", forType: .string)
    var inputCount = 0
    let originalCount = inputCount
    let pasteboard = DictationPasteboard(pasteboard: board) { _ in
        inputCount += 1
        board.clearContents()
        board.setString("New user copy", forType: .string)
        return true
    }
    #expect(await pasteboard.copiedText(while: { inputCount == originalCount }) == nil)
    #expect(board.string(forType: .string) == "New user copy")
}
