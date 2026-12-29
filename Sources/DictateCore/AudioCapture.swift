@preconcurrency import AVFoundation
import Foundation

/// Monitor frame delivery separately from volume. A delayed main-loop tick can
/// still deliver every sample, so only the final frame count establishes a gap.
struct CaptureProgress {
    private let started: TimeInterval
    private var lastFrame: TimeInterval
    private var heardAudio = false
    private static let tolerance: TimeInterval = 3

    init(at time: TimeInterval) {
        started = time
        lastFrame = time
    }

    mutating func warning(newSamples: [Float], at time: TimeInterval) -> String? {
        if !newSamples.isEmpty {
            lastFrame = time
            if !heardAudio { heardAudio = AudioLevel.rms(newSamples) >= 0.000_5 }
        }
        if time - lastFrame >= Self.tolerance { return "Microphone stopped sending audio" }
        if time - started >= Self.tolerance && !heardAudio { return "No sound detected" }
        return nil
    }

    func missingFrames(sampleCount: Int, at time: TimeInterval) -> Bool {
        time - started - Double(sampleCount) / Double(AudioSegmenter.sampleRate) >= Self.tolerance
    }
}

/// The tap owns conversion; the lock protects its buffer from stop and level reads.
final class CaptureBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private var samples: [Float] = []
    private var rms: Float = 0
    private var error: String?
    private var accepting = true

    init(inputFormat: AVAudioFormat, preserving samples: [Float] = []) throws {
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let converter = AVAudioConverter(from: inputFormat, to: format) else {
            throw DictateError.message("Cannot convert microphone audio to 16 kHz")
        }
        converter.downmix = inputFormat.channelCount > 1
        self.converter = converter
        self.samples = samples
    }
    func append(_ input: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard accepting else { return }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16_000 / input.format.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return input
        }
        if status == .error { error = conversionError?.localizedDescription ?? "Microphone conversion failed"; return }
        guard let data = output.floatChannelData?[0], output.frameLength > 0 else { return }
        let chunk = UnsafeBufferPointer(start: data, count: Int(output.frameLength))
        samples.append(contentsOf: chunk)
        rms = AudioLevel.rms(chunk)
    }
    func level() -> Float {
        lock.lock(); defer { lock.unlock() }
        return AudioLevel.normalized(rms: rms)
    }
    func samples(since offset: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return Array(samples.dropFirst(offset))
    }
    func finish() throws -> [Float] {
        lock.lock(); defer { lock.unlock() }
        accepting = false
        defer { samples = [] }
        if let error { throw DictateError.message(error) }
        return samples
    }
}

@MainActor
public final class AudioCapture {
    private var engine: AVAudioEngine?
    private var buffer: CaptureBuffer?
    private var configurationObserver: (any NSObjectProtocol)?
    var onFailure: ((String) -> Void)?
    public init() {}
    public var inputLevel: Float { buffer?.level() ?? 0 }
    public func samples(since offset: Int) -> [Float] { buffer?.samples(since: offset) ?? [] }

    public func start() throws {
        guard engine == nil else { return }
        let engine = AVAudioEngine()
        self.engine = engine
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            // AVAudioEngine posts on its own queue. Rebuild only after leaving it.
            Task { @MainActor [weak self, weak engine] in
                guard let engine else { return }
                self?.reconfigure(engine)
            }
        }
        do {
            try installTap(on: engine)
            try engine.start()
        } catch {
            _ = try? stop()
            throw error
        }
    }

    private func installTap(on engine: AVAudioEngine, preserving samples: [Float] = []) throws {
        let input = engine.inputNode
        // The input scope reflects the current hardware, not the old tap's format.
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictateError.message("No microphone input is available") }
        let buffer = try CaptureBuffer(inputFormat: format, preserving: samples)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tapBlock(appendingTo: buffer))
        self.buffer = buffer
    }

    /// AVAudioEngine calls the tap on its realtime thread. Built outside the main actor so
    /// Swift doesn't stamp main-actor isolation on it and trap when audio arrives.
    nonisolated private static func tapBlock(appendingTo buffer: CaptureBuffer) -> AVAudioNodeTapBlock {
        { audio, _ in buffer.append(audio) }
    }

    private func reconfigure(_ engine: AVAudioEngine) {
        // Ignore notifications queued before stop or from a previous recording.
        guard self.engine === engine else { return }
        let previousBuffer = buffer
        buffer = nil
        engine.stop()
        if previousBuffer != nil { engine.inputNode.removeTap(onBus: 0) }
        do {
            let samples = try previousBuffer?.finish() ?? []
            try installTap(on: engine, preserving: samples)
            try engine.start()
        } catch {
            _ = try? stop()
            onFailure?("Microphone changed, but recording could not resume: \(error.localizedDescription)")
        }
    }

    public func stop() throws -> [Float] {
        guard let engine else { return [] }
        let buffer = buffer
        self.engine = nil
        self.buffer = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.stop()
        if buffer != nil { engine.inputNode.removeTap(onBus: 0) }
        return try buffer?.finish() ?? []
    }
    nonisolated public static func hasAudio(_ samples: [Float]) -> Bool {
        guard samples.count >= 4_800 else { return false }
        // Ignore digital silence and very low-level input noise, roughly below -66 dBFS.
        return samples.reduce(Double(0)) { $0 + Double($1 * $1) } / Double(samples.count) >= 0.000_000_25
    }
}
