import Foundation

/// Keep the original local installation's storage and Keychain namespace only
/// when explicitly packaging for its existing, separately signed bundle ID.
struct Installation {
    static let standardID = "com.mostlyhandy.dictate"
    static let current = Installation(id: Bundle.main.bundleIdentifier,
        personal: Bundle.main.object(forInfoDictionaryKey: "DictatePersonalBuild") as? Bool == true)

    let service: String
    let supportPath: String

    init(id: String?, personal: Bool) {
        if personal, let id, id != Self.standardID, id.hasSuffix(".dictate") {
            service = id
            supportPath = "Dictate"
        } else {
            service = Self.standardID
            supportPath = "Mostly Handy/Dictate"
        }
    }
}
