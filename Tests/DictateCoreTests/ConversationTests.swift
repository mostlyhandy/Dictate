import AVFoundation
import Foundation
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
        return CleanerReply(text: "Meet Monday.")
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
    let text = try await recovered.transcribe { samples in
        #expect(samples.count <= 24 * AudioSegmenter.sampleRate)
        return "We will meet on Monday."
    }
    #expect(text == "[00:00] We will meet on Monday.\n\n[00:24] We will meet on Monday.\n\n[00:48] We will meet on Monday.")
    #expect(try String(contentsOf: item.transcriptFile, encoding: .utf8) == text)
    #expect(!FileManager.default.fileExists(atPath: item.summaryFile.path))
    let summary = try await recovered.summarize(text, using: SummaryFixture())
    #expect(summary == "Meet Monday.")
    #expect(try String(contentsOf: item.summaryFile, encoding: .utf8) == summary)
    await #expect(throws: (any Error).self) {
        _ = try await recovered.transcribe { _ in "Changed" }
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
            return "Unexpected"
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
