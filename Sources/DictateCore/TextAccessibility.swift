import ApplicationServices
import Foundation

/// AX IPC can block once per attribute. Keep it off the main run loop and Fn event tap.
actor TextAccessibility {
    static let shared = TextAccessibility()

    struct Selection: Sendable {
        let id = UUID()
        let text: String?
        let secure: Bool
        let checkable: Bool
    }
    private struct SelectedElement {
        let id: UUID
        let pid: pid_t
        let element: AXUIElement
        let range: NSRange?
        let editable: Bool
    }
    private var selectedElement: SelectedElement?

    func prepare(pid: pid_t, bundleURL: URL?) {
        let element = application(pid)
        let electron = bundleURL.map {
            FileManager.default.fileExists(atPath: $0.appending(path: "Contents/Frameworks/Electron Framework.framework").path)
        } ?? false
        if electron {
            AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        } else {
            _ = value(element, kAXRoleAttribute)
        }
    }

    func pageTitle(pid: pid_t) -> String? {
        guard let window = value(application(pid), kAXFocusedWindowAttribute),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let element = window as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.1)
        return value(element, kAXTitleAttribute) as? String
    }

    func context(pid: pid_t, limit: Int) -> CursorContext? {
        guard let element = focused(pid), !isSecure(element), isEditable(element),
              let range = selectedRange(element), let text = value(element, kAXValueAttribute) as? String else { return nil }
        let string = text as NSString
        guard string.length <= 200_000 else { return nil }
        return CursorContext.slice(string, selection: range, limit: limit)
    }

    func selection(pid: pid_t) -> Selection? {
        selectedElement = nil
        guard let element = focused(pid) else { return nil }
        let secure = isSecure(element)
        let range = secure ? nil : selectedRange(element), editable = !secure && isEditable(element)
        let text = secure ? nil : value(element, kAXSelectedTextAttribute) as? String ?? (range?.length == 0 ? "" : nil)
        let selection = Selection(text: text, secure: secure, checkable: text != nil && range != nil && editable)
        selectedElement = SelectedElement(id: selection.id, pid: pid, element: element,
            range: range, editable: editable)
        return selection
    }

    /// The focused editable field's text from the caret to the end, for reading aloud.
    func textFromCursor(pid: pid_t) -> String? {
        guard let element = focused(pid), !isSecure(element), isEditable(element),
              let range = selectedRange(element), let text = value(element, kAXValueAttribute) as? String else { return nil }
        let string = text as NSString
        guard string.length <= 200_000, range.location <= string.length else { return nil }
        return string.substring(from: range.location)
    }

    func stillSelected(_ selection: Selection, text: String) -> Bool {
        guard let original = selectedElement, original.id == selection.id, original.editable,
              let range = original.range, let element = focused(original.pid), CFEqual(element, original.element),
              !isSecure(element), isEditable(element), selectedRange(element) == range else { return false }
        let selectedText = value(element, kAXSelectedTextAttribute) as? String ?? (range.length == 0 ? "" : nil)
        return selectedText == text
    }

    private func application(_ pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.1)
        return element
    }
    private func focused(_ pid: pid_t) -> AXUIElement? {
        guard let focused = value(application(pid), kAXFocusedUIElementAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.1)
        return element
    }
    private func isSecure(_ element: AXUIElement) -> Bool {
        var subrole: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        // A text area may have no subrole. An IPC failure cannot establish that it is safe to read.
        if error == .attributeUnsupported || error == .noValue { return false }
        guard error == .success, let subrole = subrole as? String else { return true }
        return subrole == kAXSecureTextFieldSubrole
    }
    private func isEditable(_ element: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success
            && settable.boolValue
    }
    private func selectedRange(_ element: AXUIElement) -> NSRange? {
        guard let rangeValue = value(element, kAXSelectedTextRangeAttribute), CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
    private func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }
}
