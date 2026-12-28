import AVFoundation
import FluidAudio
import Foundation

public struct Passage: Identifiable, Codable, Equatable, Sendable {
    public var id = UUID()
    public let start: Double
    public var end: Double
    public var text: String
    public var speaker = ""
    public var uncertain: [String] = []

    public var label: String { speaker.isEmpty ? text : "\(speaker): \(text)" }
    public var timestamp: String { Self.time(start) }
    public static func time(_ seconds: Double) -> String {
        let value = Int(max(0, min(seconds, 315_360_000)))
        return String(format: "%02d:%02d", value / 60, value % 60)
    }

    static func legacy(_ text: String, duration: Double) -> [Passage] {
        var result: [Passage] = []
        for line in text.split(separator: "\n") {
            if let match = line.prefixMatch(of: #/^\[([0-9]+):([0-9]{2})\] /#),
               let minutes = Double(match.1), let seconds = Double(match.2),
               minutes * 60 + seconds <= max(duration, 0) {
                let time = minutes * 60 + seconds
                if !result.isEmpty { result[result.count - 1].end = time }
                result.append(Passage(start: time, end: duration, text: String(line[match.range.upperBound...])))
            } else if !result.isEmpty {
                result[result.count - 1].text += "\n" + line
            } else {
                result.append(Passage(start: 0, end: duration, text: String(line)))
            }
        }
        return result
    }

    // Only align timings when they describe the actual display text. Normalization can
    // change token boundaries, in which case keep the whole, unmodified recognition.
    static func recognized(_ text: String, tokens: [TokenTiming], start: Double, end: Double) -> [Passage] {
        let words = buildWordTimings(from: tokens)
        let pieces = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words.map(\.word) == pieces.map(String.init) else {
            return text.isEmpty ? [] : [Passage(start: start, end: end, text: text)]
        }
        var lines: [Passage] = []
        var first = 0
        for (i, word) in words.enumerated() {
            let last = i == words.count - 1
            guard last || word.word.last.map({ ".?!".contains($0) }) == true ||
                words[i + 1].startTime - word.endTime > 0.65 || i - first >= 17 else { continue }
            let time = min(end, start + words[first].startTime)
            var line = Passage(start: time, end: min(end, max(time, start + word.endTime)),
                               text: pieces[first...i].joined(separator: " "))
            line.uncertain = words[first...i].compactMap { w in
                tokens.contains { $0.startTime >= w.startTime && $0.startTime < w.endTime && $0.confidence < 0.55 }
                    ? w.word : nil
            }
            lines.append(line)
            first = i + 1
        }
        return lines
    }
}

public struct ConversationRevision: Identifiable, Codable, Sendable {
    public var id = UUID()
    public var date = Date()
    public let action: String
    let previous: [Passage]
}

public struct ConversationDocument: Codable, Sendable {
    public var name = ""
    public var waveform: [Float]?
    public var favorite = false
    public var bookmarks: [Double] = []
    public var passages: [Passage] = []
    public var revisions: [ConversationRevision] = []
    public var notes: [ConversationNote] = []
    public var notesProvider: String?
    var notesRevision: UUID?
    public var stale: Bool { notesProvider != nil && notesRevision != revisions.last?.id }
    public var speakers: [String] { Set(passages.map(\.speaker).filter { !$0.isEmpty }).sorted() }
    public var transcript: String {
        passages.map { "[\($0.timestamp)] \($0.label)" }.joined(separator: "\n\n")
    }

    mutating func revise(_ action: String, change: (inout Passage) -> Void) {
        var previous: [Passage] = []
        for i in passages.indices {
            let original = passages[i]
            change(&passages[i])
            if original != passages[i] { previous.append(original) }
        }
        if !previous.isEmpty { revisions.append(.init(action: action, previous: previous)) }
    }

    mutating func undo(through id: UUID) {
        guard let index = revisions.firstIndex(where: { $0.id == id }) else { return }
        let indices = Dictionary(uniqueKeysWithValues: passages.enumerated().map { ($1.id, $0) })
        for revision in revisions[index...].reversed() {
            for old in revision.previous {
                if let i = indices[old.id] { passages[i] = old }
            }
        }
        revisions.removeSubrange(index...)
    }

    mutating func setNotes(_ notes: [ConversationNote], provider: String) {
        self.notes = notes
        notesProvider = provider
        notesRevision = revisions.last?.id
    }

    mutating func assign(_ turns: [SpeakerTurn]) {
        var names: [String: String] = [:]
        revise("Detect speakers") { passage in
            var durations: [String: Double] = [:]
            for turn in turns where turn.start < passage.end && turn.end > passage.start {
                durations[turn.id, default: 0] += min(passage.end, turn.end) - max(passage.start, turn.start)
            }
            // A tie gives no evidence for changing a name, especially over crosstalk.
            guard let longest = durations.values.max() else { return }
            let candidates = durations.filter { $0.value == longest }
            guard candidates.count == 1, let id = candidates.keys.first else { return }
            if names[id] == nil { names[id] = "Speaker \(names.count + 1)" }
            passage.speaker = names[id]!
        }
    }
}

struct SpeakerTurn: Sendable {
    let id: String
    let start: Double
    let end: Double

    @concurrent static func detect(_ url: URL) async throws -> [SpeakerTurn] {
        let manager = OfflineDiarizerManager()
        try await manager.prepareModels()
        try Task.checkCancellation()
        let result = try await manager.process(url)
        try Task.checkCancellation()
        guard !result.segments.isEmpty else { throw DictateError.message("No speakers detected.") }
        return result.segments.map {
            SpeakerTurn(id: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
        }
    }
}

extension Conversation {
    var documentFile: URL { audio.deletingPathExtension().appendingPathExtension("conversation.json") }
    public var title: String {
        if !document.name.isEmpty { return document.name }
        if let text = document.passages.first?.text, !text.isEmpty {
            return String(text.split(whereSeparator: \.isWhitespace).prefix(7).joined(separator: " ").prefix(72))
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    public func matches(_ query: String) -> Bool {
        query.isEmpty || title.localizedStandardContains(query) ||
            document.passages.contains { $0.label.localizedStandardContains(query) }
    }

    public func writeExport(_ format: ConversationExport, to url: URL) throws {
        let folder = audio.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        var relationship = FileManager.URLRelationship.other
        try FileManager.default.getRelationship(&relationship, ofDirectoryAt: folder, toItemAt: target.deletingLastPathComponent())
        guard relationship == .other else {
            throw DictateError.message("Export to a folder outside the conversation library.")
        }
        try export(format).write(to: url, options: .atomic)
    }

    mutating func read() throws {
        if let file = try? AVAudioFile(forReading: audio) {
            duration = Double(file.length) / file.processingFormat.sampleRate
        }
        if let data = try Self.readSidecar(documentFile) {
            document = try JSONDecoder().decode(ConversationDocument.self, from: data)
            guard Set(document.passages.map(\.id)).count == document.passages.count else {
                throw DictateError.message("Duplicate passages in the saved transcript.")
            }
            saved = data
        }
        if document.passages.isEmpty, let data = try Self.readSidecar(transcriptFile) {
            legacy = String(decoding: data, as: UTF8.self)
            document.passages = Passage.legacy(legacy, duration: duration)
        }
        if let data = try Self.readSidecar(summaryFile) { oldSummary = String(decoding: data, as: UTF8.self) }
    }

    private static func readSidecar(_ url: URL) throws -> Data? {
        do {
            let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard flags.isRegularFile == true, flags.isSymbolicLink != true else {
                throw DictateError.message("Cannot open a linked conversation file.")
            }
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    mutating func persist() throws {
        guard problem == nil, try Self.readSidecar(documentFile) == saved else {
            throw DictateError.message("This recording changed on disk. Reopen Conversations before editing.")
        }
        let data = try JSONEncoder().encode(document)
        try data.write(to: documentFile, options: .atomic)
        saved = data
    }
}
