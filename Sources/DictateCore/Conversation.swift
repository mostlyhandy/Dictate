import AVFoundation
import Foundation
import Observation

/// The audio file is the durable record. A missing transcript means processing can be retried,
/// including after quitting partway through. No conversation is entered into paste history.
public struct Conversation: Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let audio: URL
    public internal(set) var document = ConversationDocument()
    public internal(set) var duration: Double = 0
    public internal(set) var problem: String?
    public internal(set) var oldSummary = ""
    var legacy = ""
    var saved: Data?
    var transcriptFile: URL { audio.deletingPathExtension().appendingPathExtension("txt") }
    var summaryFile: URL { audio.deletingPathExtension().appendingPathExtension("summary.txt") }

    /// Publish the complete note without overwriting one that appeared during processing.
    private func save(_ text: String, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).partial")
        try Data(text.utf8).write(to: staging, options: .atomic)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.linkItem(at: staging, to: destination)
    }

    static func load(from directory: URL) throws -> [Conversation] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])
            .compactMap { url in
                guard url.pathExtension == "caf", let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
                else { return nil }
                let metadata = try url.resourceValues(forKeys: [.creationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { return nil }
                var item = Conversation(id: id, date: metadata.creationDate ?? .distantPast, audio: url)
                do { try item.read() }
                catch { item.problem = "Could not read this recording’s notes. Files were left untouched." }
                return item
            }
            .sorted { $0.date > $1.date }
    }

    static let format: [String: any Sendable] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
    ]

    /// Bound memory even for uninterrupted speech. Prefer pauses, limiting the final tail to 24s.
    @concurrent
    func transcribe(using recognize: @Sendable ([Float]) async throws -> ParakeetTranscriber.RecognitionResult) async throws -> [Passage] {
        let file = try AVAudioFile(forReading: audio)
        let rate = AudioSegmenter.sampleRate
        guard file.processingFormat.sampleRate == Double(rate), file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate))
        else { throw DictateError.message("The audio could not be read as a 16 kHz mono recording.") }
        var segmenter = AudioSegmenter()
        var lines: [Passage] = []
        var processed = 0
        func consume(_ samples: [Float]) async throws {
            guard !samples.isEmpty else { return }
            defer { processed += samples.count }
            guard AudioLevel.rms(samples) >= 0.000_5 else { return }
            let padded = samples.count < 4_800 ? samples + [Float](repeating: 0, count: 4_800 - samples.count) : samples
            let result = try await recognize(padded)
            lines += Passage.recognized(result.text, tokens: result.tokens, start: Double(processed) / Double(rate),
                                        end: Double(processed + samples.count) / Double(rate))
        }
        let length = file.length
        while file.framePosition < length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else {
                throw DictateError.message("The recording ended before all its samples could be read.")
            }
            for segment in segmenter.append(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))) {
                try await consume(segment)
            }
            if Int(file.framePosition) - processed >= 24 * rate { try await consume(segmenter.finish()) }
        }
        try await consume(segmenter.finish())
        try Task.checkCancellation()
        guard !lines.isEmpty else { throw DictateError.message("No speech was recognized. The audio is still on this Mac.") }
        let transcript = lines.map { "[\($0.timestamp)] \($0.text)" }.joined(separator: "\n\n")
        try save(transcript, to: transcriptFile)
        return lines
    }
}
/// Poll once a second. A live recorder can remain flagged as recording after a stalled input.
struct RecordingProgress {
    private(set) var seconds: TimeInterval = 0
    private var stalled = 0

    mutating func observe(_ current: TimeInterval) -> Bool {
        if current.isFinite && current > seconds {
            seconds = current
            stalled = 0
        } else {
            stalled += 1
        }
        return stalled < 3
    }
}
