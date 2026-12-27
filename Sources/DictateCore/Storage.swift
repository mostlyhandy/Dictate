import Foundation

public struct DictationResult: Codable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let audioSeconds: Double
    public let raw: String
    // Cleaning an entry again replaces these, keeping the rest.
    public internal(set) var text: String
    public let asrMs: Double
    public internal(set) var cleanupMs: Double
    public internal(set) var fallback: Bool
    public let skipped: Bool
    public internal(set) var firstTokenMs: Double?
    public let app: String?
    public let style: DictationStyle?
    public internal(set) var fallbackReason: CleanupFallback?
    /// Words cut from the edges of Luna's reply because the field already had them.
    public internal(set) var trimmedEcho: String?
    public init(audioSeconds: Double, raw: String, text: String, asrMs: Double, cleanupMs: Double, fallback: Bool,
                skipped: Bool = false, firstTokenMs: Double? = nil, app: String? = nil, style: DictationStyle? = nil,
                fallbackReason: CleanupFallback? = nil, trimmedEcho: String? = nil) {
        id = UUID(); date = Date(); self.audioSeconds = audioSeconds
        self.raw = raw; self.text = text; self.asrMs = asrMs
        self.cleanupMs = cleanupMs; self.fallback = fallback
        self.skipped = skipped; self.firstTokenMs = firstTokenMs
        self.app = app; self.style = style
        self.fallbackReason = fallbackReason; self.trimmedEcho = trimmedEcho
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, audioSeconds, raw, text, asrMs, cleanupMs, fallback, skipped, firstTokenMs, app, style,
             fallbackReason, trimmedEcho
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        date = try values.decode(Date.self, forKey: .date)
        audioSeconds = try values.decode(Double.self, forKey: .audioSeconds)
        raw = try values.decode(String.self, forKey: .raw)
        text = try values.decode(String.self, forKey: .text)
        asrMs = try values.decode(Double.self, forKey: .asrMs)
        cleanupMs = try values.decode(Double.self, forKey: .cleanupMs)
        fallback = try values.decode(Bool.self, forKey: .fallback)
        skipped = try values.decodeIfPresent(Bool.self, forKey: .skipped) ?? false
        firstTokenMs = try values.decodeIfPresent(Double.self, forKey: .firstTokenMs)
        app = try values.decodeIfPresent(String.self, forKey: .app)
        style = try? values.decodeIfPresent(DictationStyle.self, forKey: .style)
        // A reason this build doesn't know must not hide the whole history.
        fallbackReason = try? values.decodeIfPresent(CleanupFallback.self, forKey: .fallbackReason)
        trimmedEcho = try values.decodeIfPresent(String.self, forKey: .trimmedEcho)
    }
}

public struct DictateSettings: Equatable, Sendable {
    public var cleanupEnabled = true
    public var suggestSpellings = false
    public var readVoice: ReadVoice = .heart
    /// Kokoro's own speed, 0.8…2.0 in 0.1 steps.
    public var readSpeed: Float = 1.0
    /// Read the agent's reply aloud after a dictation into T3 Code.
    public var readT3Replies = false

    public static let readSpeeds: ClosedRange<Float> = 0.8...2.0

    public init(defaults: UserDefaults = .standard) {
        // Left behind by the removed Codex cleanup route and fast mode.
        for key in ["cleaner", "codexHome", "codexPath", "fastMode"] { defaults.removeObject(forKey: key) }
        cleanupEnabled = defaults.object(forKey: "cleanupEnabled") as? Bool ?? true
        suggestSpellings = defaults.bool(forKey: "suggestSpellings")
        readVoice = (defaults.string(forKey: "readVoice")).flatMap(ReadVoice.init(rawValue:)) ?? .heart
        readSpeed = Self.clampedSpeed(defaults.object(forKey: "readSpeed") as? Float ?? 1.0)
        readT3Replies = defaults.object(forKey: "readT3Replies") as? Bool ?? false
    }
    public func save(defaults: UserDefaults = .standard) {
        defaults.set(cleanupEnabled, forKey: "cleanupEnabled")
        defaults.set(suggestSpellings, forKey: "suggestSpellings")
        defaults.set(readVoice.rawValue, forKey: "readVoice")
        defaults.set(Self.clampedSpeed(readSpeed), forKey: "readSpeed")
        defaults.set(readT3Replies, forKey: "readT3Replies")
    }
    /// Rounds to the nearest 0.1 within the supported range.
    public static func clampedSpeed(_ speed: Float) -> Float {
        (min(readSpeeds.upperBound, max(readSpeeds.lowerBound, speed)) * 10).rounded() / 10
    }
}

public struct DictateStorage: Sendable {
    public let directory: URL
    public var dictionaryURL: URL { directory.appending(path: "dictionary.txt") }
    public var historyURL: URL { directory.appending(path: "history.jsonl") }
    public var stylesURL: URL { directory.appending(path: "styles.json") }
    public init() throws {
        try self.init(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: Installation.current.supportPath))
    }
    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: dictionaryURL.path) {
            try FileManager.default.copyItem(at: DictateResources.url("vocabulary", extension: "txt"), to: dictionaryURL)
        }
    }
    public func dictionary() throws -> [String] {
        try String(contentsOf: dictionaryURL, encoding: .utf8).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    public func saveDictionary(_ terms: [String]) throws {
        try (terms.joined(separator: "\n") + "\n").write(to: dictionaryURL, atomically: true, encoding: .utf8)
    }
    public func styles() throws -> StyleSettings {
        guard FileManager.default.fileExists(atPath: stylesURL.path) else { return .defaults }
        return try JSONDecoder().decode(StyleSettings.self, from: Data(contentsOf: stylesURL))
    }
    public func saveStyles(_ styles: StyleSettings) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(styles).write(to: stylesURL, options: .atomic)
    }
    public func history() throws -> [DictationResult] {
        guard FileManager.default.fileExists(atPath: historyURL.path) else { return [] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try Data(contentsOf: historyURL).split(separator: 0x0A).map { try decoder.decode(DictationResult.self, from: Data($0)) }
    }
    public func append(_ result: DictationResult) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(result); line.append(0x0A)
        if !FileManager.default.fileExists(atPath: historyURL.path) {
            try Data().write(to: historyURL)
        }
        let file = try FileHandle(forWritingTo: historyURL)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: line)
    }
    /// Rewrites the entry with the same id, in place.
    public func replace(_ result: DictationResult) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var lines = try Data(contentsOf: historyURL).split(separator: 0x0A).map { Data($0) }
        guard let index = lines.lastIndex(where: { (try? decoder.decode(DictationResult.self, from: $0))?.id == result.id }) else {
            throw DictateError.message("That dictation is no longer in history")
        }
        lines[index] = try encoder.encode(result)
        try Data(lines.map { $0 + [0x0A] }.joined()).write(to: historyURL, options: .atomic)
    }
    public func clearHistory() throws { try Data().write(to: historyURL, options: .atomic) }
}
