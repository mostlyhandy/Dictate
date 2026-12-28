import AppKit
import Testing
@testable import DictateCore

@Test @MainActor func copyingHistoryKeepsRecordingUntilFnOrEscapeStopsIt() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let pasteboard = DictationPasteboard(pasteboard: board) { _ in false }
    let success = Result { try pasteboard.copy("Earlier dictation") }
    #expect(board.string(forType: .string) == "Earlier dictation")
    let failure = Result<Void, Error>.failure(DictateError.message("Clipboard unavailable"))
    for handsFree in [true, false] {
        let active = DictationState.recording(handsFree: handsFree)
        for message in ["Dictation copied", "Raw transcript copied", nil] {
            #expect(active.afterCopy(success, message: message) == active)
            #expect(active.afterCopy(failure, message: message) == active)
        }
    }
    #expect(DictationState.idle.afterCopy(success, message: "Copied") == .copied("Copied"))
    #expect(DictationState.idle.afterCopy(success, message: nil) == .idle)
    #expect(DictationState.idle.afterCopy(failure, message: nil) == .failed("Clipboard unavailable"))
}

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
