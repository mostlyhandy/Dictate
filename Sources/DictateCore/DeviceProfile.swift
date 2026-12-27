import CryptoKit
import Foundation

/// The entire allowlist for export and sync. History, credentials, per-device switches
/// and pending observations have no representation here.
struct DeviceProfile: Codable, Equatable, Sendable {
    var version = 1
    var dictionary: [String]
    var learned: Personalization
    var styles: StyleSettings

    static let limit = 1_048_576
    static let invalid = DictateError.message("Invalid, oversized or unsupported Dictate profile.")

    func checked() throws -> Self {
        let names = Set(DictationStyle.allCases.map(\.rawValue))
        guard version == 1, dictionary.count <= 4096, Set(dictionary).count == dictionary.count,
              dictionary.allSatisfy(Self.term), learned.rules.count <= 512,
              learned.rules.allSatisfy(\.valid),
              Set(styles.instructions.keys).isSubset(of: names),
              Set(styles.wording.keys).isSubset(of: names), Set(styles.tone.keys).isSubset(of: names),
              styles.instructions.values.allSatisfy({ $0.utf8.count <= 8192 }),
              styles.rules.count <= 128, Set(styles.rules.map(\.id)).count == styles.rules.count,
              styles.rules.allSatisfy({ $0.match.utf8.count <= 256 && !$0.match.contains(where: \.isNewline) }),
              Set(learned.rules.map { ProfileField.learned($0).key }).count == learned.rules.count,
              try JSONEncoder().encode(self).count <= Self.limit else { throw Self.invalid }
        return self
    }

    static func term(_ word: String) -> Bool {
        !word.isEmpty && !word.contains(where: \.isNewline) && word.utf8.count <= 128 && word == word.trimmingCharacters(in: .whitespacesAndNewlines)
            && !word.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || "<>{}".unicodeScalars.contains($0) }
    }

    var fields: [ProfileField] {
        var result = dictionary.map(ProfileField.term) + learned.rules.map(ProfileField.learned)
        result.append(.targets(styles.rules))
        for style in DictationStyle.allCases {
            result.append(.instructions(style, styles.instructions[style.rawValue] ?? ""))
            let rewrite = styles.rewrite(for: style)
            result.append(.wording(style, rewrite.wording))
            result.append(.tone(style, rewrite.tone))
        }
        return result
    }
}

enum ProfileField: Codable, Equatable, Sendable {
    case term(String), learned(LearnedRule), targets([StyleRule])
    case instructions(DictationStyle, String), wording(DictationStyle, Wording), tone(DictationStyle, Tone)

    // Keep the text of deleted terms out of tombstones.
    var key: String {
        let name = switch self {
        case .term(let term): "term/" + term
        case .learned(.writing(let preference)): "writing/" + preference.rawValue
        case .learned(.pronunciation(let heard, _, let topic)): "heard/" + topic.rawValue + "/" + heard
        case .targets: "targets"
        case .instructions(let style, _): "instructions/" + style.rawValue
        case .wording(let style, _): "wording/" + style.rawValue
        case .tone(let style, _): "tone/" + style.rawValue
        }
        return Data(SHA256.hash(data: Data(name.precomposedStringWithCanonicalMapping.utf8))).base64EncodedString()
    }

    func same(as other: Self) -> Bool {
        // The UI generates different IDs even for identical factory rules.
        if case .targets(let a) = self, case .targets(let b) = other {
            return a.elementsEqual(b) { $0.match == $1.match && $0.style == $1.style }
        }
        return self == other
    }

    var label: String {
        switch self {
        case .term(let term): term
        case .learned(let rule): rule.label + " (" + rule.scope + ")"
        case .targets(let targets): "App rules\n" + targets.map { $0.match + " → " + $0.style.rawValue }.joined(separator: "\n")
        case .instructions(let style, let value): style.rawValue + " instructions\n" + (value.isEmpty ? "(empty)" : value)
        case .wording(let style, let value): style.rawValue + " wording · " + value.rawValue
        case .tone(let style, let value): style.rawValue + " tone · " + value.rawValue
        }
    }
}

/// Each field carries a small version vector. No wall clock or online coordinator.
/// A deletion is a newer record with no value, so an old offline copy cannot revive it.
struct ProfileReplica: Codable, Equatable, Sendable {
    struct Record: Codable, Equatable, Sendable {
        var value: ProfileField?
        var clock: [String: UInt64] = [:]

        func covers(_ other: Record) -> Bool {
            other.clock.allSatisfy { clock[$0.key, default: 0] >= $0.value }
        }
        mutating func touch(_ device: String) throws {
            guard clock[device, default: 0] < UInt64.max - 1 else { throw DeviceProfile.invalid }
            clock[device, default: 0] += 1
        }
    }

    var version = 1
    var records: [String: Record] = [:]
    static let limit = 4_194_304
    private static let factory = DeviceProfile(dictionary: [], learned: Personalization(), styles: .defaults).fields

    mutating func capture(_ profile: DeviceProfile, device: String) throws {
        let fields = try profile.checked().fields
        let keys = Set(fields.map(\.key))
        for key in records.keys where !keys.contains(key) && records[key]?.value != nil {
            records[key]?.value = nil
            try records[key]?.touch(device)
        }
        for field in fields {
            let key = field.key
            if let previous = records[key]?.value, previous.same(as: field) { continue }
            var entry = records[key] ?? Record(value: nil)
            if records[key] != nil || !Self.factory.contains(where: { field.same(as: $0) }) {
                try entry.touch(device)
            }
            entry.value = field
            records[key] = entry
        }
    }

    func materialize(preserving original: DeviceProfile) throws -> DeviceProfile {
        guard version == 1, records.count <= 12_000, try JSONEncoder().encode(self).count <= Self.limit else {
            throw DeviceProfile.invalid
        }
        var profile = DeviceProfile(dictionary: [], learned: Personalization(), styles: original.styles)
        var required = Set(Self.factory.map(\.key))
        var remaining = records
        let existing = original.fields.map(\.key)
        for key in existing + records.keys.sorted() {
            guard let entry = remaining.removeValue(forKey: key) else { continue }
            guard key.utf8.count == 44, Data(base64Encoded: key)?.count == 32,
                  entry.clock.count <= 64, entry.clock.allSatisfy({ UUID(uuidString: $0.key) != nil && $0.value > 0 && $0.value < UInt64.max })
            else { throw DeviceProfile.invalid }
            guard let field = entry.value else {
                guard !entry.clock.isEmpty else { throw DeviceProfile.invalid }
                continue
            }
            guard key == field.key, !entry.clock.isEmpty || Self.factory.contains(where: { field.same(as: $0) })
            else { throw DeviceProfile.invalid }
            required.remove(key)
            switch field {
            case .term(let word): profile.dictionary.append(word)
            case .learned(let rule):
                guard rule.valid else { throw DeviceProfile.invalid }
                profile.learned.accept(rule)
            case .targets(let targets):
                if !field.same(as: .targets(original.styles.rules)) { profile.styles.rules = targets }
            case .instructions(let style, let text): profile.styles.instructions[style.rawValue] = text
            case .wording(let style, let value):
                if original.styles.rewrite(for: style).wording != value { profile.styles.wording[style.rawValue] = value }
            case .tone(let style, let value):
                if original.styles.rewrite(for: style).tone != value { profile.styles.tone[style.rawValue] = value }
            }
        }
        guard required.isEmpty else { throw DeviceProfile.invalid }
        return try profile.checked()
    }

    struct Review: Equatable, Sendable {
        let key: String
        let local: Record
        let incoming: Record
        var description: String {
            "On this Mac\n" + (local.value?.label ?? "Removed") + "\n\nFrom the other Mac\n" + (incoming.value?.label ?? "Removed")
        }
    }

    /// Leave disputed fields alone until the owner decides. Other fields still converge.
    mutating func merge(_ other: Self, device: String, choice: (Review, Bool)? = nil) throws -> [Review] {
        var reviews: [Review] = []
        for key in other.records.keys.sorted() {
            guard let incoming = other.records[key] else { continue }
            guard var current = records[key] else { records[key] = incoming; continue }
            if current == incoming { continue }
            let same: Bool
            if let lhs = current.value, let rhs = incoming.value { same = lhs.same(as: rhs) }
            else { same = current.value == incoming.value }
            if current.covers(incoming), !incoming.covers(current) { continue }
            var review = !same && current.covers(incoming) == incoming.covers(current)
            // A remote device can suggest custom instructions, never install them silently.
            if !same, case .instructions = incoming.value { review = true }
            var useIncoming = true
            if review {
                let item = Review(key: key, local: current, incoming: incoming)
                guard let choice, choice.0 == item else { reviews.append(item); continue }
                useIncoming = choice.1
            }
            current.clock.merge(incoming.clock, uniquingKeysWith: max)
            if review { try current.touch(device) }
            if !same && useIncoming { current.value = incoming.value }
            records[key] = current
        }
        return reviews
    }
}
