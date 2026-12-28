import Foundation

extension DictateStorage {
    // Device ID and revision history are local. A portable backup contains neither.
    private struct State: Codable, Equatable {
        var device = UUID().uuidString
        var replica = ProfileReplica()
    }

    private struct Transaction: Codable {
        let before: DeviceProfile
        let after: DeviceProfile
        let state: State
    }

    var devicesDirectory: URL { directory.appending(path: "Devices", directoryHint: .isDirectory) }

    func privateWrite<T: Encodable>(_ value: T, name: String) throws {
        try FileManager.default.createDirectory(at: devicesDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: devicesDirectory.appending(path: name), options: .atomic)
    }

    func privateRead<T: Decodable>(_ type: T.Type, name: String) throws -> T? {
        let file = devicesDirectory.appending(path: name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(type, from: Data(contentsOf: file))
    }

    func profile() throws -> DeviceProfile {
        try DeviceProfile(dictionary: dictionary(), learned: personalization(), styles: styles()).checked()
    }

    private func captured(_ profile: DeviceProfile) throws -> State {
        var state = try privateRead(State.self, name: "revisions.json") ?? State()
        guard UUID(uuidString: state.device) != nil else { throw DeviceProfile.invalid }
        if !state.replica.records.isEmpty { _ = try state.replica.materialize(preserving: profile) }
        try state.replica.capture(profile, device: state.device)
        _ = try state.replica.materialize(preserving: profile)
        return state
    }

    func snapshot() throws -> ProfileReplica {
        try recoverProfile()
        let state = try captured(profile())
        if try privateRead(State.self, name: "revisions.json") != state {
            try privateWrite(state, name: "revisions.json")
        }
        return state.replica
    }

    func integrate(_ incoming: ProfileReplica, choice: (ProfileReplica.Review, Bool)? = nil)
        throws -> (ProfileReplica, [ProfileReplica.Review]) {
        try recoverProfile()
        let original = try profile()
        _ = try incoming.materialize(preserving: original)
        var state = try captured(original)
        let reviews = try state.replica.merge(incoming, device: state.device, choice: choice)
        let next = try state.replica.materialize(preserving: original)
        try commit(Transaction(before: original, after: next, state: state))
        return (state.replica, reviews)
    }

    func restore(_ backup: DeviceProfile, expecting expected: DeviceProfile? = nil,
                 mayWrite: () -> Bool = { true }) throws {
        if expected == nil { try recoverProfile() }
        let original = try profile()
        var state = try captured(original)
        try state.replica.capture(backup.checked(), device: state.device)
        _ = try state.replica.materialize(preserving: backup)
        if let expected {
            guard original == expected, !FileManager.default.fileExists(atPath: devicesDirectory.appending(path: "pending.json").path),
                  mayWrite() else {
                throw DictateError.message("The profile is in use or has changed. Review the changes again.")
            }
        }
        try commit(Transaction(before: original, after: backup, state: state))
    }

    private func commit(_ change: Transaction) throws {
        guard change.before != change.after else {
            if try privateRead(State.self, name: "revisions.json") != change.state {
                try privateWrite(change.state, name: "revisions.json")
            }
            return
        }
        // Keep a portable recovery copy before replacing any of the three user files.
        try privateWrite(change.before, name: "previous-profile.json")
        try privateWrite(change, name: "pending.json")
        try recoverProfile()
    }

    /// The existing files stay editable. A crash between atomic renames replays on
    /// startup. Never replace a file that was edited independently during recovery.
    func recoverProfile() throws {
        guard let change = try privateRead(Transaction.self, name: "pending.json") else { return }
        let current = try profile(), old = try change.before.checked(), next = try change.after.checked()
        func compatible<T: Equatable>(_ value: T, _ a: T, _ b: T) -> Bool { value == a || value == b }
        func targets(_ styles: StyleSettings) -> ProfileField { .targets(styles.rules) }
        func equalStyles(_ lhs: StyleSettings, _ rhs: StyleSettings) -> Bool {
            lhs.instructions == rhs.instructions && lhs.tone == rhs.tone && lhs.wording == rhs.wording &&
                targets(lhs).same(as: targets(rhs))
        }
        guard compatible(current.dictionary, old.dictionary, next.dictionary),
              compatible(current.learned, old.learned, next.learned),
              equalStyles(current.styles, old.styles) || equalStyles(current.styles, next.styles) else {
            throw DictateError.message("Profile recovery paused because a file changed. Your edits and recovery copy are intact.")
        }
        if current.dictionary != next.dictionary { try saveDictionary(next.dictionary) }
        if current.learned != next.learned { try savePersonalization(next.learned) }
        if !equalStyles(current.styles, next.styles) { try saveStyles(next.styles) }
        try privateWrite(change.state, name: "revisions.json")
        try FileManager.default.removeItem(at: devicesDirectory.appending(path: "pending.json"))
    }
}
