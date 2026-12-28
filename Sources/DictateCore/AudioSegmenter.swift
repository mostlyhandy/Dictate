import Foundation

enum AudioLevel {
    static func rms<S: Collection>(_ samples: S) -> Float where S.Element == Float {
        guard !samples.isEmpty else { return 0 }
        return sqrt(samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count))
    }

    static func normalized(rms: Float) -> Float {
        min(1, max(0, (20 * log10(max(rms, 0.000_01)) + 60) / 60))
    }
}

/// 16 kHz mono PCM, analyzed in 10 ms windows regardless of incoming chunk sizes.
public struct AudioSegmenter: Sendable {
    public static let sampleRate = 16_000
    public static let recordingChunkSize = 1_024
    static let minimumSamples = 8 * sampleRate
    static let silenceSamples = 5_600 // 350 ms
    static let windowSamples = 160
    static let encoderFrameSamples = 1_280 // Parakeet v3's 80 ms encoder grid
    static let speechLevel: Float = 0.25 // -45 dBFS in the capture meter's scale
    private var samples: [Float] = []
    private var windowEnergy: Float = 0
    private var windowCount = 0
    private var silenceCount = 0

    public init() {}

    public mutating func append(_ chunk: [Float]) -> [[Float]] {
        var finished: [[Float]] = []
        for sample in chunk {
            samples.append(sample)
            windowEnergy += sample * sample
            windowCount += 1
            guard windowCount == Self.windowSamples else { continue }
            let rms = sqrt(windowEnergy / Float(windowCount))
            windowEnergy = 0; windowCount = 0
            // Begin looking for a complete pause only after eight seconds have accumulated.
            if samples.count > Self.minimumSamples && AudioLevel.normalized(rms: rms) < Self.speechLevel {
                silenceCount += Self.windowSamples
            } else { silenceCount = 0 }
            if silenceCount >= Self.silenceSamples {
                // Split the observed silence on the encoder grid. This keeps silence on
                // both sides without shifting the next segment's acoustic frame origin.
                let midpoint = samples.count - Self.silenceSamples / 2
                let cut = midpoint / Self.encoderFrameSamples * Self.encoderFrameSamples
                finished.append(Array(samples[..<cut]))
                samples = Array(samples[cut...])
                silenceCount = 0
            }
        }
        return finished
    }

    public mutating func finish() -> [Float] {
        let tail = samples
        self = Self()
        return tail
    }

    public static func join(_ texts: [String]) -> String {
        texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

public struct TranscribedSegment: Codable, Sendable {
    public let text: String
    public let audioSeconds: Double
    public let milliseconds: Double
}

public struct SegmentedTranscript: Codable, Sendable {
    public let text: String
    /// Wall time still owed when release arrives, including any queued segment work.
    public let milliseconds: Double
    public let segments: [TranscribedSegment]
    public var totalMilliseconds: Double { segments.reduce(0) { $0 + $1.milliseconds } }
}

/// One recording owns its segmenter and jobs. Cancellation cannot leak text into the next recording.
@MainActor
public final class RecordingTranscription {
    private let transcriber: ParakeetTranscriber
    private var segmenter = AudioSegmenter()
    private var jobs: [Task<TranscribedSegment, any Error>] = []
    private var tailStarted: ContinuousClock.Instant?
    private var lastCompletion: ContinuousClock.Instant?
    private var closed = false
    public private(set) var sampleCount = 0

    public init(transcriber: ParakeetTranscriber) {
        self.transcriber = transcriber
    }

    public func append(_ samples: [Float]) {
        guard !closed else { return }
        sampleCount += samples.count
        for segment in segmenter.append(samples) { enqueue(segment) }
    }

    private func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let transcriber = transcriber
        jobs.append(Task { [weak self] in
            defer { self?.lastCompletion = .now }
            try Task.checkCancellation()
            // Silence-only tails need no inference. Keep short spoken tails by padding to Parakeet's minimum.
            guard AudioLevel.rms(samples) >= 0.000_5 else {
                return TranscribedSegment(text: "", audioSeconds: Double(samples.count) / 16_000, milliseconds: 0)
            }
            let padded = samples.count < 4_800 ? samples + [Float](repeating: 0, count: 4_800 - samples.count) : samples
            let result = try await transcriber.transcribe(padded)
            try Task.checkCancellation()
            return TranscribedSegment(text: result.text, audioSeconds: Double(samples.count) / 16_000,
                                      milliseconds: result.milliseconds)
        })
    }

    // Start recognizing the last phrase while the caller checks the insertion
    // target. finish() still waits for every segment in recording order.
    func flushTail() {
        guard !closed, tailStarted == nil else { return }
        tailStarted = .now
        enqueue(segmenter.finish())
    }

    public func finish() async throws -> SegmentedTranscript {
        guard !closed else { throw CancellationError() }
        closed = true
        let start = tailStarted ?? ContinuousClock.now
        enqueue(segmenter.finish())
        var results: [TranscribedSegment] = []
        do {
            for job in jobs {
                try Task.checkCancellation()
                results.append(try await job.value)
            }
            jobs = []
            return SegmentedTranscript(text: AudioSegmenter.join(results.map(\.text)),
                                       milliseconds: max(0, Double(start.duration(to: lastCompletion ?? start) / .seconds(1)) * 1000),
                                       segments: results)
        } catch { cancel(); throw error }
    }

    public func cancel() {
        closed = true
        for job in jobs { job.cancel() }
        jobs = []
        segmenter = AudioSegmenter()
    }
}
