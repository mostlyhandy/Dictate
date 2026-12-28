import AVFoundation
import Foundation
import ScreenCaptureKit
import Testing
@testable import DictateCore

private func syntheticRecording(in folder: URL, seconds: Int = 1, level: Float = 0.2) throws -> Conversation {
    let id = UUID()
    let url = folder.appending(path: id.uuidString + ".caf")
    let file = try AVAudioFile(forWriting: url, settings: Conversation.format)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
    buffer.frameLength = buffer.frameCapacity
    let samples = try #require(buffer.floatChannelData?[0])
    samples.update(repeating: level, count: Int(buffer.frameLength))
    for _ in 0..<seconds { try file.write(from: buffer) }
    file.close()
    return Conversation(id: id, date: Date(), audio: url)
}

private struct SummaryFixture: TranscriptCleaner {
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        #expect(prompt.contains("[00:00] We will meet on Monday."))
        return CleanerReply(text: #"[{"category":"Decisions","line":1,"text":"Meet Monday."}]"#)
    }
}

@Test func conversationRecoverySurvivesInterruptedTranscriptionAndKeepsExistingNotes() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try syntheticRecording(in: directory, seconds: 49)
    let before = try Data(contentsOf: item.audio)
    await #expect(throws: CancellationError.self) {
        _ = try await item.transcribe { _ in throw CancellationError() }
    }
    #expect(!FileManager.default.fileExists(atPath: item.transcriptFile.path))
    let recovered = try #require(Conversation.load(from: directory).first)
    #expect(recovered.id == item.id)
    let lines = try await recovered.transcribe { samples in
        #expect(samples.count <= 24 * AudioSegmenter.sampleRate)
        return .init(text: "We will meet on Monday.", milliseconds: 0, tokens: [])
    }
    let text = ConversationDocument(passages: lines).transcript
    #expect(text == "[00:00] We will meet on Monday.\n\n[00:24] We will meet on Monday.\n\n[00:48] We will meet on Monday.")
    #expect(try String(contentsOf: item.transcriptFile, encoding: .utf8) == text)
    #expect(!FileManager.default.fileExists(atPath: item.summaryFile.path))
    let notes = try await ConversationNote.request(lines, using: SummaryFixture())
    #expect(notes.first?.text == "Meet Monday.")
    #expect(notes.first?.source == lines[0].id)
    await #expect(throws: (any Error).self) {
        _ = try await recovered.transcribe { _ in .init(text: "Changed", milliseconds: 0, tokens: []) }
    }
    #expect(try String(contentsOf: item.transcriptFile, encoding: .utf8) == text)
    #expect(try Data(contentsOf: item.audio) == before)
}

@Test func conversationSilenceRetainsAudioWithoutInventingText() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let item = try syntheticRecording(in: directory, level: 0)
    await #expect(throws: DictateError.self) {
        _ = try await item.transcribe { _ in
            Issue.record("Digital silence reached the speech model")
            return .init(text: "Unexpected", milliseconds: 0, tokens: [])
        }
    }
    #expect(try Conversation.load(from: directory).map(\.id) == [item.id])
    #expect(!FileManager.default.fileExists(atPath: item.transcriptFile.path))
}

@Test @MainActor func conversationLibraryKeepsEachTranscriptAndSummaryWithItsOwnRecording() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Conversations(directory: directory, transcriber: ParakeetTranscriber())
    library.load()
    #expect(library.error == nil)
    let folder = directory.appending(path: "Conversations")
    let first = try syntheticRecording(in: folder)
    let second = try syntheticRecording(in: folder)
    try Data("First transcript".utf8).write(to: first.transcriptFile)
    try Data("First summary".utf8).write(to: first.summaryFile)
    try Data("Unrelated".utf8).write(to: folder.appending(path: "unrelated.caf"))
    library.load()
    #expect(library.items.count == 2)
    library.select(first)
    #expect(library.transcript == "First transcript")
    #expect(library.summary == "First summary")
    library.select(second)
    #expect(library.transcript.isEmpty)
    #expect(library.summary.isEmpty)
    #expect(!library.busy)
    library.load()
    #expect(library.selected?.id == second.id)
}

@Test func conversationProgressAllowsBriefPausesButDetectsSustainedStalls() {
    var progress = RecordingProgress()
    let running = [1.5, 1.5, 1.5, 2.2, 2.2, 2.2, 2.2].map { progress.observe($0) }
    #expect(running == [true, true, true, true, true, true, false])
    #expect(progress.seconds == 2.2)
}

private struct CancelledSummary: TranscriptCleaner {
    func clean(prompt: String, onText: @escaping @Sendable () -> Void) async throws -> CleanerReply {
        // Simulate a request cancelled by URLSession after it received the transcript.
        withUnsafeCurrentTask { $0?.cancel() }
        throw URLError(.cancelled)
    }
}

@Test @MainActor func cancelledConversationSummaryWarnsAboutPossibleTransmission() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = Conversations(directory: directory, transcriber: ParakeetTranscriber())
    library.load()
    let item = try syntheticRecording(in: directory.appending(path: "Conversations"))
    try Data("Consider the deadline.".utf8).write(to: item.transcriptFile)
    library.load()
    library.summarize(using: CancelledSummary())
    while library.busy { await Task.yield() }
    #expect(library.error == "Stopped waiting. The transcript may already have been sent.")
    #expect(library.transcript == "Consider the deadline.")
    #expect(!FileManager.default.fileExists(atPath: item.summaryFile.path))
}

@Test @MainActor func conversationEditingKeepsOriginalAndReopensWithHistory() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = Conversations(directory: root, transcriber: ParakeetTranscriber())
    library.load()
    let item = try syntheticRecording(in: root.appending(path: "Conversations"), seconds: 4)
    let original = "[00:00] Let's go on Friday.\n\n[00:02] Did you ask?"
    try Data(original.utf8).write(to: item.transcriptFile)
    library.load()
    let lines = try #require(library.selected?.document.passages)
    #expect(lines.count == 2)
    library.rename(item.id, to: "Planning")
    library.favorite(item.id)
    library.bookmark(item.id, at: 2)
    library.localNotes()
    library.edit(item.id, passage: lines[0].id, text: "Go Saturday.", speaker: "Sam", all: false)
    #expect(library.error == nil)
    library.load()
    let saved = try #require(library.selected)
    #expect(saved.title == "Planning")
    #expect(saved.matches("sam") && saved.matches("SATURDAY") && saved.matches("plann"))
    #expect(saved.document.favorite && saved.document.bookmarks == [2])
    #expect(saved.document.notes.count == 2)
    #expect(saved.document.stale)
    for format in ConversationExport.allCases {
        let output = String(decoding: try saved.export(format), as: UTF8.self)
        #expect(output.contains("Go Saturday."))
        #expect(!output.contains("Friday"))
        if format == .srt { #expect(output.hasPrefix("1\n00:00:00,000 --> 00:00:02,000")) }
        if format == .vtt { #expect(output.hasPrefix("WEBVTT\n\n00:00:00.000 --> 00:00:02.000")) }
    }
    library.undo(item.id, through: try #require(saved.document.revisions.first?.id))
    library.load()
    #expect(library.transcript == original)
    #expect(library.selected?.document.stale == false)
    #expect(try String(contentsOf: item.transcriptFile, encoding: .utf8) == original)
}

@Test func conversationMixAlignsSourcesAcrossPause() throws {
    var mixer = ConversationMix()
    let a = [Float](repeating: 0.3, count: 8_000)
    let b = [Float](repeating: 0.4, count: 4_000)
    var output = try mixer.append(a, at: 1)
    output += try mixer.append(b, at: 1.25)
    output += mixer.finish()
    #expect(output.count == 8_000)
    #expect(output[0] == 0.3)
    #expect(abs(output[4_001] - 0.7) < 0.001)
    _ = try mixer.append(b, at: 100)
    #expect(mixer.finish() == b)
    #expect(throws: DictateError.self) { _ = try mixer.append(a, at: .infinity) }
}

@Test func conversationImportAndWaveformAreNonDestructive() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try syntheticRecording(in: root, seconds: 3)
    let before = try Data(contentsOf: source.audio)
    let id = UUID()
    let copy = Conversation(id: id, date: Date(), audio: root.appending(path: id.uuidString + ".caf"))
    try await copy.importMedia(source.audio)
    #expect(try AVAudioFile(forReading: copy.audio).length == 48_000)
    let peaks = try await copy.waveform()
    #expect(peaks.count == 240 && peaks.allSatisfy { $0 > 0 })
    #expect(try Data(contentsOf: source.audio) == before)
    let other = root.appending(path: "bad.mov")
    try Data("invalid".utf8).write(to: other)
    await #expect(throws: (any Error).self) { try await copy.importMedia(other) }
    #expect(try AVAudioFile(forReading: copy.audio).length == 48_000)
}

@Test @MainActor func conversationNotesFollowRecordingWhenSelectionChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = Conversations(directory: root, transcriber: ParakeetTranscriber())
    library.load()
    let first = try syntheticRecording(in: root.appending(path: "Conversations"))
    let second = try syntheticRecording(in: root.appending(path: "Conversations"))
    try Data("[00:00] We will meet on Monday.".utf8).write(to: first.transcriptFile)
    library.load()
    library.select(first)
    library.summarize(using: SummaryFixture())
    library.select(second)
    while library.busy { await Task.yield() }
    #expect(library.selected?.id == second.id && library.selected?.document.notes.isEmpty == true)
    library.load()
    library.select(first)
    #expect(library.selected?.document.notes.first?.text == "Meet Monday.")
    #expect(library.selected?.document.notes.first?.source == library.selected?.document.passages.first?.id)
}

@Test func conversationDiarizationAndUndo() throws {
    var doc = ConversationDocument(passages: Passage.legacy("[00:00] One\n[00:03] Two\n[00:05] Three", duration: 7))
    doc.assign([SpeakerTurn(id: "a", start: 0, end: 3.1), SpeakerTurn(id: "b", start: 3, end: 4.8),
                SpeakerTurn(id: "a", start: 5, end: 7)])
    #expect(doc.passages.map(\.speaker) == ["Speaker 1", "Speaker 2", "Speaker 1"])
    doc.undo(through: try #require(doc.revisions.first?.id))
    #expect(doc.speakers.isEmpty)
}

@Test @MainActor func conversationDamagedMetadataIsNeverOverwritten() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = Conversations(directory: root, transcriber: ParakeetTranscriber())
    library.load()
    let item = try syntheticRecording(in: root.appending(path: "Conversations"))
    let bytes = Data("unexpected version".utf8)
    try bytes.write(to: item.documentFile)
    library.load()
    #expect(library.selected?.problem != nil)
    library.rename(item.id, to: "New")
    #expect(library.error != nil)
    #expect(try Data(contentsOf: item.documentFile) == bytes)
}

@Test @MainActor func conversationCaptureWritesOnlyUnpausedSamples() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try syntheticRecording(in: root, seconds: 3)
    let asset = AVURLAsset(url: source.audio)
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: try #require(tracks.first), outputSettings: Conversation.format)
    reader.add(output)
    try #require(reader.startReading())
    defer { reader.cancelReading() }
    let sample = try #require(output.copyNextSampleBuffer())
    let url = root.appending(path: "result.caf")
    let capture = try ConversationCapture(audio: url)
    func deliver() { capture.receive(sample, mixed: false, microphone: true) }
    deliver()
    let first = capture.snapshot()
    #expect(first.time > 0 && first.level > 0 && first.fault == nil)
    capture.pause(true)
    deliver()
    #expect(capture.snapshot().time == first.time)
    capture.pause(false)
    deliver()
    capture.stop()
    deliver()
    #expect(capture.snapshot().time == first.time * 2)
    #expect(try AVAudioFile(forReading: url).length == Int64(sample.numSamples * 2))
}

@Test func conversationExportsProtectLibraryAndValidateSources() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let folder = root.appending(path: "Conversations")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var item = try syntheticRecording(in: folder)
    item.document.passages = [Passage(start: 0, end: 1, text: "We agreed.")]
    let outside = root.appending(path: "share.txt")
    try item.writeExport(.txt, to: outside)
    #expect(try String(contentsOf: outside, encoding: .utf8).contains("We agreed."))
    #expect(throws: (any Error).self) { try item.writeExport(.txt, to: item.audio) }
    #expect(try AVAudioFile(forReading: item.audio).length == 16_000)
    #expect(throws: DictateError.self) {
        _ = try ConversationNote.parse(#"[{"category":"Takeaways","line":2,"text":"Unsupported"}]"#, lines: item.document.passages)
    }
}

@Test func conversationNotesRepairAdjacentQuoteAndRemoveRepeats() throws {
    let lines = [
        Passage(start: 0, end: 2, text: "If it rains, use the gym."),
        Passage(start: 2, end: 4, text: "I will contact the office."),
        Passage(start: 4, end: 6, text: "If it rains use the gym.")
    ]
    let response = """
    [{"category":"Takeaways","line":1,"text":"If it rains, use the gym."},
     {"category":"Action items","line":3,"text":"I will contact the office."},
     {"category":"Takeaways","line":3,"text":"If it rains use the gym."}]
    """
    let notes = try ConversationNote.parse(response, lines: lines)
    #expect(notes.map(\.source) == [lines[0].id, lines[1].id])
    #expect(ConversationNote.local(lines).count == 2)
}

@Test @MainActor func conversationStopBeforeStartDoesNotTouchCaptureDevices() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for system in [false, true] {
        let capture = try ConversationCapture(audio: root.appending(path: UUID().uuidString + ".caf"))
        // A nonexistent device keeps even a regression away from real hardware.
        let start = Task { try await capture.start(device: "no-such-input", system: system) }
        start.cancel()
        await #expect(throws: CancellationError.self) { try await start.value }
        capture.stop()
        await #expect(throws: CancellationError.self) {
            try await capture.start(device: "no-such-input", system: system)
        }
        #expect(capture.snapshot().time == 0)
    }
}

@Test @MainActor func missingSystemAccessLeavesLibraryAndSelectionAlone() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = Conversations(directory: root, transcriber: ParakeetTranscriber())
    library.load()
    let folder = root.appending(path: "Conversations")
    let item = try syntheticRecording(in: folder)
    library.load()
    library.record(device: "no-such-input", system: true, hasSystemAccess: { false })
    #expect(!library.isRecording && !library.busy)
    #expect(library.selected?.id == item.id)
    #expect(library.error == ConversationCapture.permissionMessage)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [item.audio.lastPathComponent])
}

@Test func screenCapturePermissionFailureExplainsRecovery() {
    let denied = NSError(domain: SCStreamError.errorDomain, code: SCStreamError.Code.userDeclined.rawValue,
                         userInfo: [NSLocalizedDescriptionKey: "The user declined TCCs"])
    let message = ConversationCapture.failureMessage(denied)
    #expect(!message.contains("TCC"))
    #expect(message.contains("System Settings") && message.contains("microphone"))
    let other = NSError(domain: "Audio", code: denied.code, userInfo: [NSLocalizedDescriptionKey: "Input disconnected"])
    #expect(ConversationCapture.failureMessage(other) == "Input disconnected")
}
