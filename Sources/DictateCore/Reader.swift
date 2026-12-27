import AVFoundation
import FluidAudio
import Foundation
import Observation
import Synchronization

/// The five Kokoro voices Dictate offers. Each is a small style file sharing one model.
public enum ReadVoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case heart = "af_heart", george = "bm_george", michael = "am_michael", bella = "af_bella", emma = "bf_emma"
    public var id: Self { self }
    public var name: String {
        switch self {
        case .heart: "Heart"
        case .george: "George"
        case .michael: "Michael"
        case .bella: "Bella"
        case .emma: "Emma"
        }
    }
    public var accent: String {
        switch self {
        case .heart, .bella, .michael: "American"
        case .george, .emma: "British"
        }
    }
}

/// One synthesized clause.
public struct Speech: Sendable {
    /// 24 kHz mono.
    public let samples: [Float]
    /// When each spoken word starts, in seconds, if the synthesizer knows. Nil means estimate.
    public let wordStarts: [Double]?
    public init(samples: [Float], wordStarts: [Double]? = nil) { self.samples = samples; self.wordStarts = wordStarts }
}

/// Text to speech. An isolated worker actor in production; a fake in tests.
public protocol ReadSynthesizer: Sendable {
    /// Loads the model. With `warm`, also spends Core ML's slow first prediction (~1.2 s on the
    /// M1 Air), so the first real clause is fast.
    func prepare(warm: Bool) async throws
    func synthesize(_ text: String, voice: ReadVoice, speed: Float) async throws -> Speech
    /// Cancels or kills an in-flight synthesis call when the user stops reading.
    func abortInFlight(reason: String) async
    /// Releases all model memory (and terminates any worker process).
    func unload(reason: String) async
    /// Physical footprint of the TTS worker process in MB, or nil when in-process / unloaded.
    func currentWorkerFootprintMB() async -> Int?
    /// Registers a callback invoked if macOS reports critical memory pressure.
    func setMemoryPressureHandler(_ handler: (@Sendable () -> Void)?) async
}

public extension ReadSynthesizer {
    func abortInFlight(reason: String) async {}
    func unload(reason: String) async {}
    func currentWorkerFootprintMB() async -> Int? { nil }
    func setMemoryPressureHandler(_ handler: (@Sendable () -> Void)?) async {}
}

/// Kokoro-82M on the legacy FluidAudio runtime. v3 crashed on the M1 Air.
public actor KokoroSynthesizer: ReadSynthesizer {
    private var manager: KokoroAneManager?
    private var loading: Task<KokoroAneManager, Error>?
    private var warmed = false
    public init() {}

    public func prepare(warm: Bool) async throws {
        let manager = try await loaded()
        guard warm, !warmed else { return }
        _ = try await manager.synthesizeDetailed(text: "Ready.", voice: ReadVoice.heart.rawValue)
        warmed = true
    }

    private func loaded() async throws -> KokoroAneManager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let task = Task {
            let manager = KokoroAneManager(variant: .english)
            try await manager.initialize(preloadVoices: Set(ReadVoice.allCases.map(\.rawValue)))
            return manager
        }
        loading = task
        do {
            let manager = try await task.value
            self.manager = manager; loading = nil
            return manager
        } catch { loading = nil; throw error }
    }

    public func synthesize(_ text: String, voice: ReadVoice, speed: Float) async throws -> Speech {
        let manager = try await loaded()
        let result = try await manager.synthesizeDetailed(text: text, voice: voice.rawValue, speed: speed)
        warmed = true
        return Speech(samples: result.samples,
                      wordStarts: ReadText.spokenWordStarts(phonemes: result.phonemes, tokens: result.inputIds.count,
                                                            durations: result.predictedDurations, samples: result.samples.count))
    }
}

/// Where synthesized clauses play. Real output is AVAudioEngine; tests use a fake.
@MainActor public protocol ReadOutput: AnyObject {
    /// 0…1 on the same scale as the microphone level.
    var level: Float { get }
    /// Samples played since the last `stop`, across every scheduled buffer.
    var playedSamples: Int { get }
    /// The output device changed while audio was scheduled; the engine has stopped.
    var onRouteChange: (() -> Void)? { get set }
    func schedule(_ samples: [Float], fadeIn: Bool, completion: @escaping @MainActor @Sendable () -> Void) throws
    func play()
    /// Mutes at once, before returning. A recording is about to open the microphone.
    func silence()
    /// Fades out over `fade` seconds, drops everything scheduled and resets `playedSamples`.
    func stop(fade: Double) async
}

/// Reads clauses aloud in order, synthesizing ahead while one plays. One instance for the app's lifetime.
@Observable @MainActor
public final class Reader {
    public enum Phase: Equatable, Sendable { case idle, loading, speaking, paused }

    public private(set) var phase: Phase = .idle
    public private(set) var clauses: [ReadClause] = []
    public private(set) var clauseIndex = 0
    public private(set) var wordIndex = 0
    /// Seconds into the current clause as heard, updated 30 times a second, for a smooth ticker.
    public private(set) var playhead: Double = 0
    /// When each word of the current clause starts, in seconds.
    public private(set) var wordStarts: [Double] = []
    public private(set) var outputLevel: Float = 0
    public var voice: ReadVoice = .heart
    public var speed: Float = 1.0
    /// A message the pill should show, such as a failed model load.
    public var onFailure: ((String) -> Void)?

    public static let sampleRate = 24_000.0
    static let lookahead = 2
    static let resumeWindow: TimeInterval = 600

    private enum SynthesisOutcome: Sendable {
        case ok(Speech, synthMs: Double, workerMB: Int?)
        case skipped
        case fatal(ReadGuardError)
    }

    @ObservationIgnored private let synthesizer: any ReadSynthesizer
    @ObservationIgnored private let output: any ReadOutput
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let telemetry: ReadTelemetry?
    @ObservationIgnored private let limits: ReadMemoryLimits
    @ObservationIgnored private let parentFootprintMB: @Sendable () -> Int?
    @ObservationIgnored private var audio: [Int: Task<SynthesisOutcome, Never>] = [:]
    /// Each start, pause or stop begins a new generation; stale callbacks compare and do nothing.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var timeline: [(index: Int, start: Int, count: Int, starts: [Double])] = []
    @ObservationIgnored private var scheduledSamples = 0
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var memoryWatchdog: Timer?
    @ObservationIgnored private var warnedParentSoftLimit = false
    @ObservationIgnored private var source: String?
    @ObservationIgnored private var stopped: (source: String, clause: Int, date: Date)?

    public init(synthesizer: any ReadSynthesizer, output: any ReadOutput, now: @escaping () -> Date = Date.init,
                telemetry: ReadTelemetry? = nil, limits: ReadMemoryLimits = .defaults(),
                parentFootprintMB: @escaping @Sendable () -> Int? = { ProcessMemory.footprintMB() }) {
        self.synthesizer = synthesizer
        self.output = output
        self.now = now
        self.telemetry = telemetry
        self.limits = limits
        self.parentFootprintMB = parentFootprintMB
        output.onRouteChange = { [weak self] in self?.restartAfterRouteChange() }
        Task { [weak self] in
            await synthesizer.setMemoryPressureHandler { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    self.fail(ReadGuardError.systemMemoryPressure.userMessage, reason: "memory_pressure")
                }
            }
        }
    }

    public var isActive: Bool { phase != .idle }
    public var currentClause: ReadClause? { clauses.indices.contains(clauseIndex) ? clauses[clauseIndex] : nil }

    /// Starts reading `text`, or resumes it if the same text was stopped partway within ten minutes.
    /// Returns false when there's nothing to say.
    @discardableResult
    public func read(_ text: String, voice override: ReadVoice? = nil, app: String? = nil) -> Bool {
        let clauses = ReadText.clauses(from: text)
        guard !clauses.isEmpty else { return false }
        var start = 0
        if let stopped, stopped.source == text, now().timeIntervalSince(stopped.date) < Self.resumeWindow,
           stopped.clause < clauses.count {
            start = stopped.clause
        }
        if phase != .idle {
            halt()
            // Cached audio belongs to the old text's clause numbers.
            for task in audio.values { task.cancel() }
            audio = [:]; synthesisTail = nil
        }
        stopped = nil
        source = text
        activeVoice = override ?? voice
        self.clauses = clauses
        clauseIndex = start; wordIndex = 0; playhead = 0; wordStarts = []
        warnedParentSoftLimit = false
        phase = .loading
        let voice = activeVoice, speed = speed, totalChars = text.count, telemetry = telemetry, synthesizer = synthesizer
        Task {
            let workerMB = await synthesizer.currentWorkerFootprintMB()
            telemetry?.beginRead(app: app, totalChars: totalChars, clauses: clauses, voice: voice, speed: speed,
                                 workerMB: workerMB)
        }
        startPump(from: start, fadeIn: true)
        return true
    }

    /// Stops sound at once and keeps the place. A tap of fn, or any recording, calls this.
    public func pause() {
        guard phase == .speaking || phase == .loading else { return }
        // Silent before this returns: the caller may open the microphone next.
        output.silence()
        halt()
        phase = .paused
    }

    /// Headphones in or out: the engine stopped. Pick up from the start of the current clause on the new route.
    private func restartAfterRouteChange() {
        guard phase == .speaking || phase == .loading else { return }
        halt()
        phase = .loading
        startPump(from: clauseIndex, fadeIn: true)
    }

    /// Picks up again from the start of the clause that was playing.
    public func resume() {
        guard phase == .paused else { return }
        phase = .loading
        startPump(from: clauseIndex, fadeIn: true)
    }

    /// Ends the read. The place is remembered so reading the same text again resumes it.
    public func stop(fade: Double = 0.08) {
        guard phase != .idle else { return }
        let endedClause = clauseIndex, totalClauses = clauses.count
        if let source, clauseIndex < clauses.count { stopped = (source, clauseIndex, now()) }
        halt(fade: fade)
        for task in audio.values { task.cancel() }
        audio = [:]; synthesisTail = nil
        clauses = []; source = nil
        phase = .idle
        let synthesizer = synthesizer, telemetry = telemetry
        Task {
            let workerMB = await synthesizer.currentWorkerFootprintMB()
            await synthesizer.abortInFlight(reason: "user_stop")
            telemetry?.recordEnd(reason: "user_stop", clauseIndex: endedClause, totalClauses: totalClauses,
                                 workerMB: workerMB)
        }
    }

    /// Stops reading and tears down any isolated TTS worker immediately (for app quit).
    public func shutdown() {
        stop(fade: 0)
        let synthesizer = synthesizer
        Task { await synthesizer.unload(reason: "app_shutdown") }
    }

    public func setVoice(_ voice: ReadVoice) { self.voice = voice; activeVoice = voice; dropPendingAudio() }
    public func setSpeed(_ speed: Float) { self.speed = speed; dropPendingAudio() }

    /// Clauses not yet scheduled are synthesized again with the new voice or speed.
    private func dropPendingAudio() {
        let scheduled = Set(timeline.map(\.index))
        for (index, task) in audio where !scheduled.contains(index) {
            task.cancel(); audio[index] = nil
        }
    }

    /// Loads the voice and spends its slow first prediction, so every read starts in a clause's time.
    /// Called once at launch; the voice then stays loaded (about 215 MB on the M1 Air).
    public func prewarm() {
        let synthesizer = synthesizer
        Task { try? await synthesizer.prepare(warm: true) }
    }

    // MARK: Internals

    private func halt(fade: Double = 0) {
        generation += 1
        pump?.cancel(); pump = nil
        ticker?.invalidate(); ticker = nil
        memoryWatchdog?.invalidate(); memoryWatchdog = nil
        timeline = []
        outputLevel = 0
        // Later audio waits for this stop, so a fading stop can't cut off a quick resume.
        let output = output, previous = stopping
        stopping = Task { await previous?.value; await output.stop(fade: fade) }
    }

    private func startPump(from start: Int, fadeIn: Bool) {
        generation += 1
        let generation = generation
        startMemoryWatchdog()
        timeline = []; scheduledSamples = 0; pendingBuffers = 0
        pumpFinished = false; lastScheduled = nil; lastCompleted = nil
        let stopping = stopping
        pump = Task { [weak self] in
            await stopping?.value
            guard let self else { return }
            var index = start, first = true, failures = 0
            while index < self.clauses.count, self.generation == generation, !Task.isCancelled {
                // Don't synthesize a long document all at once: wait while the clause playing and
                // `lookahead` more are queued. Counted in buffers, so skipped clauses can't stall the read.
                if self.pendingBuffers > Self.lookahead {
                    try? await Task.sleep(for: .milliseconds(50)); continue
                }
                // The clause playing now plus `lookahead` more, never fewer than the one needed next.
                let through = min(max(index, self.clauseIndex + Self.lookahead), self.clauses.count - 1)
                for ahead in index...through { self.synthesize(ahead) }
                guard let task = self.audio[index] else { return }
                let outcome = await task.value
                guard self.generation == generation, !Task.isCancelled else { return }
                let speech: Speech, synthMs: Double, workerMB: Int?
                switch outcome {
                case .fatal(let guardError):
                    self.fail(guardError.userMessage, reason: String(describing: guardError))
                    return
                case .skipped:
                    // Cancelled by a voice or speed change: synthesize again. Otherwise skip the bad clause.
                    if task.isCancelled { self.audio[index] = nil; continue }
                    self.audio[index] = nil
                    index += 1; failures += 1
                    // Nothing has played and the first clauses all failed: the voice itself is unavailable.
                    if self.lastScheduled == nil, failures >= 3 { self.fail("Couldn't load the reading voice"); return }
                    continue
                case .ok(let produced, let ms, let mb):
                    guard !produced.samples.isEmpty else {
                        self.audio[index] = nil
                        index += 1; failures += 1
                        if self.lastScheduled == nil, failures >= 3 { self.fail("Couldn't load the reading voice"); return }
                        continue
                    }
                    speech = produced; synthMs = ms; workerMB = mb
                }
                let clause = index, samples = speech.samples
                self.telemetry?.recordClause(
                    index: clause,
                    clause: self.clauses[clause],
                    synthMs: synthMs,
                    audioSeconds: Double(samples.count) / Self.sampleRate,
                    workerMB: workerMB,
                    pendingBuffers: self.pendingBuffers
                )
                do {
                    try self.output.schedule(samples, fadeIn: first && fadeIn) { [weak self] in
                        guard let self, self.generation == generation else { return }
                        self.audio[clause] = nil
                        self.pendingBuffers -= 1
                        self.lastCompleted = clause
                        self.finishIfDone()
                    }
                } catch {
                    // No output device right now: keep the place, so a tap of fn resumes once there is one.
                    self.output.silence()
                    self.halt()
                    self.phase = .paused
                    self.onFailure?("Couldn't play audio; tap fn to resume")
                    return
                }
                // The player's clock keeps running while it waits for audio, so after a gap this clause
                // starts at the player's current time, not where the previous one ended.
                let start = max(self.scheduledSamples, self.pendingBuffers == 0 ? self.output.playedSamples : 0)
                self.pendingBuffers += 1
                let words = self.clauses[index].words
                let starts = speech.wordStarts.map { ReadText.align($0, toWords: words.count) }
                    ?? ReadText.wordStarts(words, duration: Double(samples.count) / Self.sampleRate)
                self.timeline.append((index, start, samples.count, starts))
                self.scheduledSamples = start + samples.count
                self.lastScheduled = clause
                if first {
                    first = false
                    self.output.play()
                    self.phase = .speaking
                    self.startTicker(generation: generation)
                }
                index += 1
            }
            guard self.generation == generation, !Task.isCancelled else { return }
            self.pumpFinished = true
            // Nothing could be synthesized at all: the voice itself is unavailable.
            if self.lastScheduled == nil { self.fail("Couldn't load the reading voice") } else { self.finishIfDone() }
        }
    }

    @ObservationIgnored private var stopping: Task<Void, Never>?
    @ObservationIgnored private var synthesisTail: Task<SynthesisOutcome, Never>?
    /// `voice`, or a one-off voice for this read (a Settings preview).
    @ObservationIgnored private var activeVoice: ReadVoice = .heart
    @ObservationIgnored private var pumpFinished = false
    @ObservationIgnored private var lastScheduled: Int?
    @ObservationIgnored private var lastCompleted: Int?
    /// Buffers handed to the output that haven't finished playing.
    @ObservationIgnored private var pendingBuffers = 0

    private func finishIfDone() {
        if pumpFinished, let lastScheduled, lastCompleted == lastScheduled { finish() }
    }

    private func synthesize(_ index: Int) {
        guard audio[index] == nil else { return }
        let text = clauses[index].text, voice = activeVoice, speed = speed, synthesizer = synthesizer
        // One at a time, in reading order: concurrent requests could reach Kokoro out of order
        // and make the next clause wait behind a later one.
        let previous = synthesisTail
        let task = Task<SynthesisOutcome, Never> {
            _ = await previous?.value
            let started = ContinuousClock.now
            do {
                try Task.checkCancellation()
                let speech = try await synthesizer.synthesize(text, voice: voice, speed: speed)
                let elapsed = ContinuousClock.now - started
                let ms = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
                let workerMB = await synthesizer.currentWorkerFootprintMB()
                return .ok(speech, synthMs: ms, workerMB: workerMB)
            } catch let guardError as ReadGuardError {
                return .fatal(guardError)
            } catch {
                return .skipped
            }
        }
        audio[index] = task
        synthesisTail = task
    }

    /// Watches `Dictate.app`'s own physical footprint while reading is active, so even a leak outside
    /// the isolated TTS worker (e.g. SwiftUI HUD or CoreAudio) trips the safety valve and dumps telemetry.
    private func startMemoryWatchdog() {
        memoryWatchdog?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkParentMemory() }
        }
        memoryWatchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkParentMemory() {
        guard isActive, let mb = parentFootprintMB() else { return }
        if mb >= limits.parentHardMB {
            telemetry?.recordIncident(
                event: "parent_memory_limit",
                detail: "Dictate parent footprint \(mb) MB >= hard limit \(limits.parentHardMB) MB while reading clause \(clauseIndex)/\(clauses.count)"
            )
            fail(ReadGuardError.parentMemoryLimit(footprintMB: mb, limitMB: limits.parentHardMB).userMessage,
                 reason: "parent_memory_limit")
            let synthesizer = synthesizer
            Task { await synthesizer.unload(reason: "parent_memory_limit") }
        } else if !warnedParentSoftLimit, mb >= limits.parentSoftMB {
            warnedParentSoftLimit = true
            telemetry?.recordIncident(
                event: "parent_memory_soft_warning",
                detail: "Dictate parent footprint \(mb) MB >= soft limit \(limits.parentSoftMB) MB at clause \(clauseIndex)/\(clauses.count)"
            )
        }
    }

    private func startTicker(generation: Int) {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                self.tick()
            }
        }
        ticker = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tick() {
        outputLevel = output.level
        let played = output.playedSamples
        guard let entry = timeline.last(where: { $0.start <= played }) else { return }
        if clauseIndex != entry.index || wordStarts != entry.starts { clauseIndex = entry.index; wordStarts = entry.starts }
        let seconds = min(Double(played - entry.start), Double(entry.count)) / Self.sampleRate
        playhead = seconds
        let word = ReadText.wordIndex(at: seconds, starts: entry.starts)
        if wordIndex != word { wordIndex = word }
    }

    private func finish() {
        let endedClause = clauseIndex, totalClauses = clauses.count
        stopped = nil
        halt(fade: 0)
        audio = [:]; synthesisTail = nil
        clauses = []; source = nil
        phase = .idle
        let synthesizer = synthesizer, telemetry = telemetry
        Task {
            let workerMB = await synthesizer.currentWorkerFootprintMB()
            telemetry?.recordEnd(reason: "completed", clauseIndex: endedClause, totalClauses: totalClauses,
                                 workerMB: workerMB)
        }
    }

    private func fail(_ message: String, reason: String = "failed") {
        let endedClause = clauseIndex, totalClauses = clauses.count
        halt()
        for task in audio.values { task.cancel() }
        audio = [:]; synthesisTail = nil; clauses = []; source = nil
        phase = .idle
        let synthesizer = synthesizer, telemetry = telemetry
        Task {
            let workerMB = await synthesizer.currentWorkerFootprintMB()
            await synthesizer.abortInFlight(reason: reason)
            telemetry?.recordEnd(reason: reason, clauseIndex: endedClause, totalClauses: totalClauses,
                                 workerMB: workerMB)
        }
        onFailure?(message)
    }
}

/// AVAudioEngine playback at Kokoro's 24 kHz mono, with level metering and short fades.
@MainActor
public final class SpeechOutput: ReadOutput {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Reader.sampleRate, channels: 1)!
    private let meter = LevelMeter()
    private var configured = false
    private var observer: (any NSObjectProtocol)?
    /// Audio is scheduled and not yet stopped.
    private var active = false
    public var onRouteChange: (() -> Void)?

    public init() {}

    private func configure() {
        guard !configured else { return }
        configured = true
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        player.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tapBlock(meter))
        // A device change stops the engine and drops what was scheduled; the reader schedules it again.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                self.active = false
                self.onRouteChange?()
            }
        }
    }

    /// AVAudioEngine calls these on its own threads. Built outside the main actor so Swift doesn't
    /// stamp main-actor isolation on them and trap when audio plays (as AudioCapture does).
    nonisolated private static func tapBlock(_ meter: LevelMeter) -> AVAudioNodeTapBlock {
        { buffer, _ in meter.update(buffer) }
    }
    nonisolated private static func completionBlock(_ completion: @escaping @MainActor @Sendable () -> Void)
        -> AVAudioPlayerNodeCompletionHandler {
        { _ in Task { @MainActor in completion() } }
    }

    public var level: Float { player.isPlaying ? meter.level : 0 }

    /// What has been heard, not just rendered: the device's latency (large on Bluetooth headphones)
    /// is taken off, so the ticker matches the voice.
    public var playedSamples: Int {
        guard player.isPlaying, let nodeTime = player.lastRenderTime,
              let time = player.playerTime(forNodeTime: nodeTime) else { return 0 }
        let latency = engine.outputNode.presentationLatency * Reader.sampleRate
        return max(0, Int(Double(time.sampleTime) - latency))
    }

    public func schedule(_ samples: [Float], fadeIn: Bool, completion: @escaping @MainActor @Sendable () -> Void) throws {
        configure()
        if !engine.isRunning { try engine.start() }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw DictateError.message("Couldn't allocate audio") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        if fadeIn {
            let ramp = min(samples.count, Int(Reader.sampleRate * 0.03))
            for index in 0..<ramp { channel[index] *= Float(index) / Float(ramp) }
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack,
                              completionHandler: Self.completionBlock(completion))
        active = true
    }

    public func play() {
        player.volume = 1
        if !player.isPlaying { player.play() }
    }

    public func silence() { player.volume = 0 }

    public func stop(fade: Double) async {
        active = false
        if fade > 0, player.isPlaying, player.volume > 0 {
            // Small steps, about 5 ms each, so the fade doesn't step audibly.
            let steps = max(2, Int(fade / 0.005)), start = player.volume
            for step in 1...steps {
                player.volume = start * (1 - Float(step) / Float(steps))
                try? await Task.sleep(for: .seconds(fade / Double(steps)))
            }
        }
        player.stop()
        player.volume = 1
        meter.reset()
        // Release the output device between reads.
        if engine.isRunning { engine.pause() }
    }
}

/// RMS of the audio being played, written on the render thread and read on the main thread.
final class LevelMeter: Sendable {
    private let rms = Mutex<Float>(0)
    var level: Float { AudioLevel.normalized(rms: rms.withLock { $0 }) }
    func reset() { rms.withLock { $0 = 0 } }
    func update(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += channel[index] * channel[index] }
        let value = (sum / Float(buffer.frameLength)).squareRoot()
        rms.withLock { $0 = value }
    }
}
