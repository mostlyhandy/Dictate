import AppKit

/// Keep the original local installation's storage and Keychain namespace only
/// when explicitly packaging for its existing, separately signed bundle ID.
public struct Installation: Sendable {
    public static let standardID = "com.mostlyhandy.dictate"
    public static let previewID = standardID + ".preview"
    public static let current = Installation(id: Bundle.main.bundleIdentifier,
        personal: Bundle.main.object(forInfoDictionaryKey: "DictatePersonalBuild") as? Bool == true)

    let service: String
    let supportPath: String
    public var isPreview: Bool { service == Self.previewID }
    public var name: String { isPreview ? "Dictate Preview" : "Dictate" }

    @MainActor static var regularIsRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: standardID).contains { !$0.isTerminated }
    }

    var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: supportPath, directoryHint: .isDirectory)
    }

    init(id: String?, personal: Bool) {
        if id == Self.previewID {
            service = Self.previewID
            supportPath = "Mostly Handy/Dictate Preview"
        } else if personal, let id, id != Self.standardID, id.hasSuffix(".dictate") {
            service = id
            supportPath = "Dictate"
        } else {
            service = Self.standardID
            supportPath = "Mostly Handy/Dictate"
        }
    }
}
