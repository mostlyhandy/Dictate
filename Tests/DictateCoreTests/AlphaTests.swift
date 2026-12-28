import Foundation
import Testing
@testable import DictateCore

@Test func datesAndConversationDoNotExcuseOtherChanges() {
    #expect(DictationQuality.risk(raw: "Try Photo Tool twenty thirteen.", reply: "Try PhotoTool 2013.") == nil)
    for (raw, reply) in [
        ("Use twenty thirteen.", "Use 2013."),
        ("In twenty thirteen, use six.", "In 2013, use sixty."),
        ("In twenty thirteen.", "In 2013.1."),
        ("Yeah, no, I think we should proceed.", "I think we should proceed."),
        ("Yeah, no, I guess it works.", "It works."),
        ("Yeah, no, I guess it works.", "I think it works."),
        ("Maybe review this.", "Review this."),
        ("No. I think it is fine.", "I think it is fine."),
        ("Do this. Full scent.", "Do this. Full Send."),
        ("If it's ready, Full Stop.", "If it's ready, Full Send.")
    ] { #expect(DictationQuality.risk(raw: raw, reply: reply) != nil) }
}

@Test func longerShortcutIsConservative() {
    #expect(Cleanup.shouldSkip("Please show me the results of the review."))
    for text in ["Can you show the the new graph?", "Could you uh read this to me?",
                 "Will you use two different fonts for this?",
                 "Can you show the new graph full scent.",
                 "I want to review this before we publish it tomorrow.",
                 "Please use this top row for Photo Disk."] {
        #expect(!Cleanup.shouldSkip(text, dictionary: ["Photo Desk"]))
    }
}

@Test func historyPreferencesDefaultToPreservingExistingFiles() throws {
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    var settings = DictateSettings(defaults: defaults)
    #expect(settings.saveHistory)
    #expect(settings.retention.cutoff(now: Date()) == nil)
    settings.saveHistory = false
    settings.retention = .week
    settings.save(defaults: defaults)
    #expect(DictateSettings(defaults: defaults) == settings)
    let now = Date(timeIntervalSince1970: 2_000_000)
    #expect(HistoryRetention.week.cutoff(now: now) == now.addingTimeInterval(-604_800))
}

@Test func historyRemovalPreservesNewerAndUnknownFieldsAndAbortsOnCorruption() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = try DictateStorage(directory: root)
    let old = #"{"id":"6B4EF3A5-F761-4446-8E5E-73D959DA9FF7","date":"2025-01-01T00:00:00Z","audioSeconds":1,"raw":"a","text":"a","asrMs":1,"cleanupMs":0,"fallback":true}"#
    let newer = #"{"id":"B0BEF20E-715B-47BB-886C-CF91ED0884D8","date":"2026-01-01T00:00:00Z","audioSeconds":1,"raw":"b","text":"b","asrMs":1,"cleanupMs":0,"fallback":false,"unknown":"retain"}"#
    let contents = old + "\n" + newer + "\n"
    try Data(contents.utf8).write(to: storage.historyURL)
    let history = try storage.history()
    #expect(history.first?.pasteMs == nil)
    let removed = try storage.removeHistory { $0.date < history[1].date }
    #expect(removed == [history[0].id])
    #expect(try String(contentsOf: storage.historyURL, encoding: .utf8) == newer + "\n")
    var entry = DictationResult(audioSeconds: 3, raw: "test", text: "test", asrMs: 60, cleanupMs: 0, fallback: false)
    entry.pasteMs = 312.5
    try storage.append(entry)
    _ = try storage.removeHistory { $0.id == history[1].id }
    #expect(try storage.history().first?.pasteMs == 312.5)
    let broken = Data((contents + "broken\n").utf8)
    try broken.write(to: storage.historyURL)
    #expect(throws: (any Error).self) { _ = try storage.removeHistory { _ in true } }
    #expect(try Data(contentsOf: storage.historyURL) == broken)
}

@Test @MainActor func updaterWaitsForPassageEditor() {
    let model = DictationModel()
    #expect(model.readyToRestart)
    model.editingConversation = true
    #expect(!model.readyToRestart)
    model.editingConversation = false
    #expect(model.readyToRestart)
}

@Test func mixingRebasesEarlyAudioAndReportsLateAudio() throws {
    var mix = ConversationMix()
    _ = try mix.append([0.5, 0.5], at: 1)
    _ = try mix.append([0.25, 0.25], at: 1 - 1.0 / 16_000)
    #expect(mix.finish() == [0.25, 0.75, 0.5])
    let block = [Float](repeating: 0.125, count: 3_200)
    var written = [Float]()
    for i in 0..<6 { written += try mix.append(block, at: 1 + Double(i) / 5) }
    #expect(throws: DictateError.self) { _ = try mix.append(block, at: 1) }
    #expect(written + mix.finish() == Array(repeating: 0.125, count: 19_200))
}

@Test @MainActor func flushingTheTailNeverDuplicatesOrLosesSamples() async throws {
    let recording = RecordingTranscription(transcriber: ParakeetTranscriber())
    recording.append(Array(repeating: 0, count: 16_000 * 25))
    recording.flushTail()
    recording.flushTail()
    let result = try await recording.finish()
    #expect(result.text.isEmpty)
    #expect(abs(result.segments.reduce(0) { $0 + $1.audioSeconds } - 25) < 0.001)
    #expect(result.milliseconds >= 0)
}

@Test func oldHistoryHidesRejectedRepliesAndEchoesOnRead() throws {
    let line = #"{"id":"6B4EF3A5-F761-4446-8E5E-73D959DA9FF7","date":"2026-11-12T14:40:35Z","audioSeconds":1,"raw":"a","text":"a","asrMs":1,"cleanupMs":0,"fallback":true,"fallbackReason":{"kind":"rejected","detail":"reply repeats the text around the cursor (\"private\"); reply: private"},"trimmedEcho":"private"}"#
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let result = try decoder.decode(DictationResult.self, from: Data(line.utf8))
    #expect(result.removedEcho)
    #expect(result.fallbackReason?.detail == "reply repeats the text around the cursor")
    #expect(try !String(decoding: JSONEncoder().encode(result), as: UTF8.self).contains("private"))
}

@Test func overlappingSpeakersDoNotReplaceANameOnATie() {
    var doc = ConversationDocument(passages: [Passage(start: 1, end: 2, text: "All right.", speaker: "Sam")])
    doc.assign([SpeakerTurn(id: "a", start: 0, end: 2), SpeakerTurn(id: "b", start: 1, end: 3)])
    #expect(doc.passages.first?.speaker == "Sam")
    #expect(doc.revisions.isEmpty)
}

@Test func catchingUpSourceKeepsContiguousBuffers() throws {
    let leading = [Float](repeating: 0.25, count: 3_200)
    let trailing = [Float](repeating: 0.5, count: 320)
    for gap in [2_000, 6_400, 16_000] {
        var mix = ConversationMix()
        var output = try mix.append(leading, at: 1)
        for frame in stride(from: -gap, to: 3_200, by: 320) {
            output += try mix.append(Array(trailing.prefix(min(320, 3_200 - frame))),
                                     at: 1 + Double(frame) / 16_000)
        }
        output += mix.finish()
        #expect(output == Array(repeating: 0.5, count: gap) + Array(repeating: 0.75, count: 3_200))
    }
}
