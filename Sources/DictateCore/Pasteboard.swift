import AppKit
import ApplicationServices

@MainActor
public final class DictationPasteboard {
    // Our own Copy/Paste must not look like a new user action to the event monitor.
    static let syntheticEventTag: Int64 = 0x44494354415445
    private let pasteboard: NSPasteboard
    private let sendCommand: (CGKeyCode) -> Bool
    private var snapshot: [[NSPasteboard.PasteboardType: Data]]?
    private var writtenChangeCount: Int?
    private var restoreTask: Task<Void, Never>?
    public convenience init() { self.init(pasteboard: .general, sendCommand: Self.pressCommand) }
    init(pasteboard: NSPasteboard, sendCommand: @escaping (CGKeyCode) -> Bool) {
        self.pasteboard = pasteboard; self.sendCommand = sendCommand
    }

    public func paste(_ text: String) throws {
        guard AXIsProcessTrusted() else { throw DictateError.message("Accessibility is required to paste. Use Copy last dictation to keep your text.") }
        restore()
        try takeSnapshot()
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            restore(force: true)
            throw DictateError.message("Could not write to the clipboard. Use Copy last dictation.")
        }
        writtenChangeCount = pasteboard.changeCount
        guard sendCommand(9) else {
            restore()
            throw DictateError.message("Could not send Paste. Use Copy last dictation.")
        }
        restoreTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)); self?.restore() } catch {}
        }
    }
    /// The focused app's selected text: Accessibility first, then a synthetic Copy with the clipboard put back.
    struct Selection: Sendable {
        let text: String
        let pid: pid_t
        let accessibility: TextAccessibility.Selection?
    }
    /// A caret or selection whose exact location can be checked again, without sending Copy.
    func insertionTarget(pid: pid_t?) async -> Selection? {
        guard let pid, Self.isFrontmost(pid), let selection = await TextAccessibility.shared.selection(pid: pid),
              selection.checkable, let text = selection.text, Self.isFrontmost(pid) else { return nil }
        return Selection(text: text, pid: pid, accessibility: selection)
    }
    func copySelection(pid: pid_t?, userInputCount: () -> UInt?) async -> Selection? {
        guard let pid, Self.isFrontmost(pid) else { return nil }
        let selection = await TextAccessibility.shared.selection(pid: pid)
        guard !Task.isCancelled, Self.isFrontmost(pid), selection?.secure != true else { return nil }
        if let text = selection?.text, !text.isEmpty { return Selection(text: text, pid: pid, accessibility: selection) }
        // Held Shift would turn Copy into Cmd-Shift-C, which opens the inspector in browsers.
        guard await Self.waitForModifiers(), Self.isFrontmost(pid), !Task.isCancelled else { return nil }
        guard let inputCount = userInputCount() else { return nil }
        guard let text = await copiedText(while: { Self.isFrontmost(pid) && userInputCount() == inputCount }),
              Self.isFrontmost(pid) else { return nil }
        return Selection(text: text, pid: pid, accessibility: selection)
    }

    func stillSelected(_ selection: Selection) async -> Bool {
        guard Self.isFrontmost(selection.pid), let anchor = selection.accessibility else { return false }
        let matches = await TextAccessibility.shared.stillSelected(anchor, text: selection.text)
        return matches && Self.isFrontmost(selection.pid)
    }

    static func isFrontmost(_ pid: pid_t) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    static func waitForModifiers() async -> Bool {
        let held: CGEventFlags = [.maskShift, .maskAlternate, .maskControl, .maskSecondaryFn, .maskCommand]
        for _ in 0..<50 {
            // Combined session state also includes modifiers on our own synthetic Copy/Paste.
            if CGEventSource.flagsState(.hidSystemState).intersection(held).isEmpty { return !Task.isCancelled }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
        }
        return false
    }

    /// Kept separate so the clipboard transaction can be tested without sending keys to an app.
    func copiedText(while isTarget: () -> Bool = { true }) async -> String? {
        restore()
        do { try takeSnapshot() } catch { return nil }
        let before = pasteboard.changeCount
        // A dead key sends no Copy; snapshot is cleared so the clipboard stays as it was.
        guard sendCommand(8) else { snapshot = nil; return nil }
        var waits = 0
        while waits < 25, pasteboard.changeCount == before, !Task.isCancelled {
            waits += 1; try? await Task.sleep(for: .milliseconds(20))
        }
        let copiedCount = pasteboard.changeCount
        guard copiedCount != before else { snapshot = nil; return nil }
        // If focus moved, this may be a new user Copy in the other app. Never restore over it.
        guard isTarget() else { snapshot = nil; writtenChangeCount = nil; return nil }
        // Even a non-text Copy must put the previous clipboard back. Respect later clipboard writes.
        writtenChangeCount = copiedCount
        let copied = pasteboard.string(forType: .string)
        restore()
        return Task.isCancelled ? nil : copied
    }
    private func takeSnapshot() throws {
        let count = pasteboard.changeCount
        let saved = try pasteboard.pasteboardItems?.map { item in
            try Dictionary(uniqueKeysWithValues: item.types.map { type in
                guard let data = item.data(forType: type) else {
                    throw DictateError.message("Could not preserve the clipboard. Use Copy last dictation.")
                }
                return (type, data)
            })
        } ?? []
        guard pasteboard.changeCount == count else {
            throw DictateError.message("Clipboard changed while it was being preserved. Try again.")
        }
        snapshot = saved
    }
    private static func pressCommand(_ key: CGKeyCode) -> Bool {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return false }
        // The key-up carries no Command: the system reports the last posted event's flags as held,
        // so a Command key-up made the next modifier check think Command was still down.
        down.flags = .maskCommand; up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        return true
    }
    public func copy(_ text: String) throws {
        restore()
        try takeSnapshot()
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            restore(force: true)
            throw DictateError.message("Could not write the result to the clipboard.")
        }
        snapshot = nil; writtenChangeCount = nil
    }
    public func restore(force: Bool = false) {
        restoreTask?.cancel(); restoreTask = nil
        guard let snapshot else { return }
        defer { self.snapshot = nil; writtenChangeCount = nil }
        // Respect something the user copied while the paste was in flight.
        guard force || pasteboard.changeCount == writtenChangeCount else { return }
        let items = snapshot.map { values in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
}
