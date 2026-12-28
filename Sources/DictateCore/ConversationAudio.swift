@preconcurrency import AVFoundation
import FluidAudio
import ScreenCaptureKit

extension Conversation {
    @concurrent func importMedia(_ source: URL) async throws {
        guard source.isFileURL else { throw DictateError.message("Choose a local recording.") }
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw DictateError.message("This file has no audio track.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: Self.format)
        guard reader.canAdd(output) else { throw DictateError.message("Unsupported audio format.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? DictateError.message("Cannot open recording.") }
        defer { reader.cancelReading() }
        let temporary = audio.deletingPathExtension().appendingPathExtension("importing.caf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = try AVAudioFile(forWriting: temporary, settings: Self.format)
        let converter = AudioConverter()
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try autoreleasepool { try file.append(converter.resampleSampleBuffer(sample)) }
        }
        guard reader.status == .completed, file.length > 0 else {
            throw reader.error ?? DictateError.message("Could not decode the complete recording.")
        }
        file.close()
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: audio)
    }

    @concurrent public func waveform() async throws -> [Float] {
        let file = try AVAudioFile(forReading: audio)
        let step = max(1, Int(ceil(Double(file.length) / 240)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000),
              let samples = buffer.floatChannelData?[0] else { return [] }
        var peaks = [Float](repeating: 0, count: 240)
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let offset = Int(file.framePosition)
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            for i in 0..<Int(buffer.frameLength) {
                let bin = min(239, (offset + i) / step)
                peaks[bin] = max(peaks[bin], abs(samples[i]))
            }
        }
        return peaks.map { AudioLevel.normalized(rms: $0) }
    }
}

extension AVAudioFile {
    func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let destination = buffer.floatChannelData?[0] else { throw DictateError.message("Cannot buffer audio.") }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { destination.update(from: $0.baseAddress!, count: samples.count) }
        try write(from: buffer)
    }
}

// Both ScreenCaptureKit outputs use presentation time. Allow callbacks to arrive
// out of order, mixing only a short window and writing the rest straight to disk.
struct ConversationMix {
    private static let bufferFrames = 16_000 // One second for out-of-order callbacks.
    private var origin: Double?
    private var offset = 0
    private var pending: [Float] = []

    mutating func append(_ samples: [Float], at seconds: Double) throws -> [Float] {
        guard seconds.isFinite else { throw DictateError.message("Invalid audio clock.") }
        if origin == nil { origin = seconds }
        let frame = ((seconds - origin!) * 16_000).rounded() - Double(offset)
        guard frame >= -Double(Self.bufferFrames), frame <= Double(pending.count + 32_000) else {
            throw DictateError.message("Audio sources lost synchronization.")
        }
        // The second source can start earlier even when its callback arrives later.
        // Rebase while everything is buffered. Once flushed, never silently drop late audio.
        if frame < 0 {
            guard offset == 0 else {
                throw DictateError.message("Audio arrived too late to mix. Review the saved recording.")
            }
            pending.insert(contentsOf: repeatElement(0, count: Int(-frame)), at: 0)
            origin = seconds
        }
        let start = max(0, Int(frame))
        let count = start + samples.count
        if count > pending.count { pending += repeatElement(0, count: count - pending.count) }
        for i in samples.indices {
            pending[start + i] = min(1, max(-1, pending[start + i] + samples[i]))
        }
        // Never advance beyond the next contiguous buffer of a source catching up.
        let ready = max(0, min(pending.count - Self.bufferFrames, count))
        offset += ready
        defer { pending.removeFirst(ready) }
        return Array(pending.prefix(ready))
    }

    mutating func finish() -> [Float] {
        defer { self = Self() }
        return pending
    }
}

// Only the serial sample queue touches the file, meter, draft buffer and mixer.
// Session and stream lifetime are owned by the main actor.
final class ConversationCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, SCStreamOutput,
                                 SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.mostlyhandy.dictate.conversation")
    private let converter = AudioConverter()
    private let file: AVAudioFile
    private var mix = ConversationMix()
    private var paused = false
    private var closed = false
    private var fault: String?
    private var meter: Float = 0
    private var recent: [Float] = []
    private var frames = 0
    private var micFrames = 0
    @MainActor private var session: AVCaptureSession?
    @MainActor private var stream: SCStream?

    init(audio: URL) throws { file = try AVAudioFile(forWriting: audio, settings: Conversation.format) }

    @MainActor func start(device: String?, system: Bool) async throws {
        // Stop may have run before the queued start got its first main-actor turn.
        try Task.checkCancellation()
        guard !queue.sync(execute: { closed }) else { throw CancellationError() }
        guard let microphone = device.map({ AVCaptureDevice(uniqueID: $0) }) ?? AVCaptureDevice.default(for: .audio) else {
            throw DictateError.message("The selected microphone is unavailable.")
        }
        if system {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            guard let display = content.displays.first else { throw DictateError.message("No display available for system audio.") }
            let config = SCStreamConfiguration()
            // We subscribe only to audio. Minimize unused screen work as well.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)
            config.capturesAudio = true
            config.excludesCurrentProcessAudio = true
            config.captureMicrophone = true
            config.microphoneCaptureDeviceID = microphone.uniqueID
            config.channelCount = 1
            config.sampleRate = 16_000
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
            self.stream = stream
            try await stream.startCapture()
            if Task.isCancelled { try? await stream.stopCapture(); throw CancellationError() }
        } else {
            let session = AVCaptureSession()
            let input = try AVCaptureDeviceInput(device: microphone)
            let output = AVCaptureAudioDataOutput()
            output.audioSettings = Conversation.format
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddInput(input) else { throw DictateError.message("Cannot use microphone.") }
            session.addInput(input)
            guard session.canAddOutput(output) else { throw DictateError.message("Cannot configure microphone.") }
            session.addOutput(output)
            self.session = session
            session.startRunning()
            guard session.isRunning else { throw DictateError.message("Microphone did not start.") }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        receive(sampleBuffer, mixed: false, microphone: true)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio || type == .microphone else { return }
        receive(sampleBuffer, mixed: true, microphone: type == .microphone)
    }

    static let permissionMessage = "Allow \(Installation.current.name) in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen \(Installation.current.name). You can also record with the microphone alone."

    static func failureMessage(_ error: any Error) -> String {
        if let streamError = error as? SCStreamError, streamError.code == .userDeclined {
            return permissionMessage
        }
        return error.localizedDescription
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { self.fault = Self.failureMessage(error) }
    }

    func receive(_ buffer: CMSampleBuffer, mixed: Bool, microphone: Bool) {
        guard !closed, !paused, fault == nil, buffer.numSamples > 0 else { return }
        do {
            let samples = try converter.resampleSampleBuffer(buffer)
            if microphone { micFrames += samples.count }
            try write(mixed ? mix.append(samples, at: buffer.presentationTimeStamp.seconds) : samples)
        } catch { fault = error.localizedDescription }
    }

    private func write(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        try file.append(samples)
        frames += samples.count
        meter = AudioLevel.normalized(rms: AudioLevel.rms(samples))
        recent += samples
        if recent.count > 192_000 { recent.removeFirst(64_000) }
    }

    func snapshot() -> (time: Double, mic: Double, level: Float, fault: String?) {
        queue.sync { (Double(frames) / 16_000, Double(micFrames) / 16_000, meter, fault) }
    }

    func draft() -> [Float] {
        queue.sync {
            guard recent.count >= 64_000 else { return [] }
            defer { recent.removeAll(keepingCapacity: true) }
            return recent
        }
    }

    func pause(_ value: Bool) {
        queue.sync {
            paused = value
            if value {
                do { try write(mix.finish()) } catch { fault = error.localizedDescription }
                meter = 0
            }
        }
    }

    @MainActor func stop() {
        session?.stopRunning()
        session = nil
        if let stream { Task { try? await stream.stopCapture() } }
        stream = nil
        queue.sync {
            guard !closed else { return }
            closed = true
            do { try write(mix.finish()) } catch { fault = error.localizedDescription }
            file.close()
        }
    }
}
