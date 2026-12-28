import Foundation

/// A local, one-time review. Only the approved fields of DeviceProfile cross the boundary.
public struct PreviewTransfer: Identifiable, Sendable {
    public let id = UUID()
    public enum Direction: Sendable { case intoPreview, intoDictate }

    public struct Change: Identifiable, Sendable {
        fileprivate let field: ProfileField
        public var id: String { field.key }
        public var label: String { field.label }
        public let replacing: String?
    }

    public let direction: Direction
    public let changes: [Change]
    public let conflicts: Int
    private let source: DeviceProfile
    private let destination: DeviceProfile

    init(direction: Direction, source: DeviceProfile, destination: DeviceProfile) throws {
        self.direction = direction
        self.source = try source.checked()
        self.destination = try destination.checked()
        let existing = Dictionary(uniqueKeysWithValues: destination.fields.map { ($0.key, $0) })
        var skipped = 0
        var changes: [Change] = []
        for field in source.fields {
            let current = existing[field.key]
            if let current, current.same(as: field) { continue }
            if direction == .intoDictate {
                // The return path can only add terms and explicitly saved rules.
                switch field {
                case .term, .learned: break
                default: continue
                }
                if current != nil { skipped += 1; continue }
            }
            changes.append(Change(field: field, replacing: current?.label))
        }
        self.changes = changes
        conflicts = skipped
    }

    private func applying(_ selection: Set<String>) throws -> DeviceProfile {
        guard !selection.isEmpty, selection.isSubset(of: changes.map(\.id)) else { throw DeviceProfile.invalid }
        var result = destination
        for change in changes where selection.contains(change.id) {
            switch change.field {
            case .term(let term): result.dictionary.append(term)
            case .learned(let rule): result.learned.accept(rule)
            case .targets(let value): result.styles.rules = value
            case .instructions(let style, let value): result.styles.instructions[style.rawValue] = value
            case .wording(let style, let value): result.styles.wording[style.rawValue] = value
            case .tone(let style, let value): result.styles.tone[style.rawValue] = value
            }
        }
        return try result.checked()
    }

    private static let regular = Installation(id: Installation.standardID, personal: false)
    private static let changed = DictateError.message("The profile changed. Review the changes again.")

    // Don't start recovery on another installation's behalf or follow links into another profile.
    static func read(_ store: DictateStorage) throws -> DeviceProfile {
        let files = FileManager.default
        let root = store.directory
        guard !files.fileExists(atPath: store.devicesDirectory.appending(path: "pending.json").path) else {
            throw DictateError.message("Finish recovering the profile in its own app first.")
        }
        for path in ["", "dictionary.txt", "personalization.json", "styles.json", "Devices",
                     "Devices/revisions.json", "Devices/previous-profile.json", "Devices/pending.json"] {
            let url = path.isEmpty ? root : root.appending(path: path)
            do {
                let type = try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
                let expected: FileAttributeType = path.isEmpty || path == "Devices" ? .typeDirectory : .typeRegular
                guard type == expected else { throw DeviceProfile.invalid }
            } catch CocoaError.fileReadNoSuchFile where !path.isEmpty && path != "dictionary.txt" {
                continue
            }
        }
        return try store.profile()
    }

    static func review(_ direction: Direction, from: DictateStorage, to: DictateStorage) throws -> Self {
        try Self(direction: direction, source: read(from), destination: read(to))
    }

    func commit(_ selected: Set<String>, from: DictateStorage, to: DictateStorage,
                mayWrite: () -> Bool) throws {
        let next = try applying(selected)
        guard try Self.read(from) == source, try Self.read(to) == destination else {
            throw Self.changed
        }
        try to.restore(next, expecting: destination, mayWrite: mayWrite)
    }

    /// Provision an empty Preview once. Build the three files privately, then publish together.
    static func seed(from: DictateStorage, into destination: URL) throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else {
            throw DictateError.message("Preview already has a profile. Use Settings to review changes.")
        }
        let source = try read(from)
        let temporary = destination.deletingLastPathComponent().appending(path: UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: temporary) }
        let stage = DictateStorage(existing: temporary)
        try stage.saveDictionary(source.dictionary)
        try stage.savePersonalization(source.learned)
        try stage.saveStyles(source.styles)
        guard try stage.profile() == source, try read(from) == source else { throw changed }
        try files.moveItem(at: temporary, to: destination)
    }

    public static func seed() throws {
        guard Installation.current.isPreview else { throw DeviceProfile.invalid }
        try seed(from: DictateStorage(existing: regular.directory), into: Installation.current.directory)
    }

    @MainActor static func stores(_ direction: Direction, preview: DictateStorage) throws -> (DictateStorage, DictateStorage) {
        guard Installation.current.isPreview, !Installation.regularIsRunning else {
            throw DictateError.message("Quit Dictate before transferring changes.")
        }
        let other = DictateStorage(existing: regular.directory)
        guard FileManager.default.fileExists(atPath: other.dictionaryURL.path) else {
            throw DictateError.message("Open Dictate once to set up its profile, then quit it and try again.")
        }
        return direction == .intoPreview ? (other, preview) : (preview, other)
    }
}
