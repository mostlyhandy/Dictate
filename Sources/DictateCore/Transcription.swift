import Foundation
import FluidAudio
import CoreML
import os

public actor ParakeetTranscriber {
    private static let timing = Logger(subsystem: "com.mostlyhandy.dictate", category: "Recognition")
    private var loading: Task<AsrManager, any Error>?
    private var inference: Task<RecognitionResult, any Error>?
    private static let preparedKey = "preparedSpeechBuild"
    private var pendingOptimization: String?
    private var outstanding = 0
    private var lastActivity = ContinuousClock.now
    public init() {}

    public func warm() async throws {
        _ = try await manager()
    }

    static func needsRefresh(idle: Duration) -> Bool { idle >= .seconds(1_800) }

    /// Touch the model after sleep or a long gap, overlapping the first spoken words.
    /// Reuse the inference queue and never repeat while the model is in use.
    public func refreshAfterIdle() async {
        guard loading != nil, outstanding == 0, Self.needsRefresh(idle: ContinuousClock.now - lastActivity) else { return }
        lastActivity = .now
        let start = ContinuousClock.now
        _ = try? await transcribe([Float](repeating: 0, count: 16_000))
        Self.timing.notice("Idle warmup took \(Int(elapsedMs(since: start))) ms")
    }

    // Core ML specializes the encoder again after an app or OS update. Starting a
    // CPU load once specialization is underway blocks behind that same work.
    static func launchStamp() -> String? {
        guard let executable = Bundle.main.executableURL,
              let date = try? executable.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        return "\(date.timeIntervalSince1970)-\(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    func warmForLaunch() async throws {
        _ = try await manager(launch: Self.launchStamp())
    }

    private func manager(launch: String? = nil) async throws -> AsrManager {
        if let loading { return try await loading.value }
        let task = Task { [self] in
            if let launch, UserDefaults.standard.string(forKey: Self.preparedKey) != launch,
               let first = try? await Self.load(cpu: true) {
                // Give the first phrase priority over compilation. If there is
                // no dictation, still free the temporary model after startup.
                pendingOptimization = launch
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(30))
                    await self?.optimizeIfIdle()
                }
                return first
            }
            let preferred = try await Self.load(cpu: false)
            if let launch { UserDefaults.standard.set(launch, forKey: Self.preparedKey) }
            return preferred
        }
        loading = task
        do { return try await task.value }
        catch { loading = nil; throw error }
    }

    private func optimizeIfIdle() {
        guard outstanding == 0, let launch = pendingOptimization else { return }
        pendingOptimization = nil
        Task(priority: .utility) {
            do {
                let preferred = try await Self.load(cpu: false)
                // Existing inferences retain their manager until they finish.
                loading = Task { preferred }
                UserDefaults.standard.set(launch, forKey: Self.preparedKey)
            } catch {
                Self.timing.notice("Speech optimization unavailable. Keeping CPU recognition.")
            }
        }
    }

    @concurrent private static func load(cpu: Bool) async throws -> AsrManager {
        let start = ContinuousClock.now
        let models: AsrModels
        if cpu {
            let config = AsrModels.defaultConfiguration()
            config.computeUnits = .cpuOnly
            // downloadAndLoad compiles for the Neural Engine on a cache miss
            // before it applies the requested configuration.
            models = try await AsrModels.load(from: AsrModels.defaultCacheDirectory(), configuration: config)
        } else {
            models = try await AsrModels.downloadAndLoad(version: .v3)
        }
        let manager = AsrManager(models: models)
        let loaded = ContinuousClock.now
        var state = try TdtDecoderState()
        _ = try await manager.transcribe([Float](repeating: 0, count: 16_000), decoderState: &state, language: .english)
        let loadMs = Int((loaded - start) / .milliseconds(1))
        timing.notice("Startup model \(loadMs) ms, warmup \(Int(elapsedMs(since: loaded))) ms, CPU only \(cpu)")
        return manager
    }

    public func transcribe(_ samples: [Float]) async throws -> (text: String, milliseconds: Double) {
        let result = try await recognize(samples)
        return (result.text, result.milliseconds)
    }

    struct RecognitionResult: Sendable {
        let text: String
        let milliseconds: Double
        let tokens: [TokenTiming]
    }

    func recognize(_ samples: [Float]) async throws -> RecognitionResult {
        // Core ML awaits can reenter this actor. Explicitly serialize inference, including warmups.
        outstanding += 1
        defer {
            outstanding -= 1
            lastActivity = .now
            optimizeIfIdle()
        }
        let previous = inference
        let queued = ContinuousClock.now
        let task = Task {
            _ = try? await previous?.value
            try Task.checkCancellation()
            let wait = elapsedMs(since: queued)
            let result = try await self.performTranscription(samples)
            if wait + result.milliseconds > 1_000 {
                Self.timing.notice("Slow recognition queue \(Int(wait)) ms, inference \(Int(result.milliseconds)) ms")
            }
            return result
        }
        inference = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }
    private func performTranscription(_ samples: [Float]) async throws -> RecognitionResult {
        let manager = try await manager()
        let start = ContinuousClock.now
        var state = try TdtDecoderState()
        let result = try await manager.transcribe(samples, decoderState: &state, language: .english)
        return RecognitionResult(text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                 milliseconds: elapsedMs(since: start), tokens: result.tokenTimings ?? [])
    }
    public func loadFile(_ url: URL) throws -> [Float] {
        try AudioConverter().resampleAudioFile(url)
    }
}

@MainActor
public final class DictationPipeline {
    public let transcriber = ParakeetTranscriber()
    public let chatGPT: ChatGPTCleaner
    public let storage: DictateStorage
    private let prompt: CleanupPrompt
    private let editPrompt: EditPrompt
    public private(set) var lastTranscription: SegmentedTranscript?

    public convenience init(settings: DictateSettings) throws {
        let storage = try DictateStorage()
        try self.init(settings: settings, chatGPT: ChatGPTCleaner(directory: storage.directory), storage: storage)
    }
    init(settings: DictateSettings, chatGPT: ChatGPTCleaner, storage: DictateStorage) throws {
        self.storage = storage
        prompt = try CleanupPrompt()
        editPrompt = try EditPrompt()
        self.chatGPT = chatGPT
    }
    public func warm(settings: DictateSettings, launchingApp: Bool = false) async throws {
        if settings.cleanupEnabled { chatGPT.prewarm() }
        if launchingApp { try await transcriber.warmForLaunch() }
        else { try await transcriber.warm() }
    }
    public func prepareCleanup(settings: DictateSettings) {
        chatGPT.refreshStatus()
        if settings.cleanupEnabled { chatGPT.prewarm() }
    }
    public func process(_ samples: [Float], settings: DictateSettings, style: DictationStyle = .agent,
                        onCleaning: @MainActor () -> Void = {}) async throws -> DictationResult? {
        guard AudioCapture.hasAudio(samples) else { return nil }
        prepareCleanup(settings: settings)
        let recording = RecordingTranscription(transcriber: transcriber)
        // Headless replay uses the recording segmenter with tap-sized chunks and no sleeping.
        for offset in stride(from: 0, to: samples.count, by: AudioSegmenter.recordingChunkSize) {
            recording.append(Array(samples[offset..<min(samples.count, offset + AudioSegmenter.recordingChunkSize)]))
        }
        return try await process(recording, audioSeconds: Double(samples.count) / 16_000,
                                 settings: settings, style: style, onCleaning: onCleaning)
    }
    public func process(_ recording: RecordingTranscription, audioSeconds: Double, settings: DictateSettings,
                        style: DictationStyle = .agent, app: String? = nil, context: CursorContext? = nil,
                        onCleaning: @MainActor () -> Void = {}) async throws -> DictationResult? {
        let raw = try await recording.finish()
        return await process(raw, audioSeconds: audioSeconds, settings: settings, style: style, app: app,
                             context: context, onCleaning: onCleaning)
    }
    func process(_ raw: SegmentedTranscript, audioSeconds: Double, settings: DictateSettings,
                 style: DictationStyle = .agent, app: String? = nil, context: CursorContext? = nil,
                 onCleaning: @MainActor () -> Void = {}) async -> DictationResult? {
        lastTranscription = raw
        guard !raw.text.isEmpty else { return nil }
        // Dictionary is deliberately read for each turn, so external edits work too.
        let dictionary = (try? storage.dictionary()) ?? []
        let styles = (try? storage.styles()) ?? .defaults
        let learned = (try? storage.personalization()) ?? Personalization()
        // Skipping keeps the raw words, which only suits agents: a one-line Slack message still needs its tone.
        // Mid-sentence or ahead of more text, the raw words need Luna to fit in (capitals, closing period).
        let fitsAnywhere = context.map { !$0.midSentence && $0.after.allSatisfy(\.isWhitespace) } ?? true
        let local = style == .agent && fitsAnywhere ? AgentEdits.removingStutters(raw.text) : raw.text
        let skipped = style == .agent && styles.rewrite(for: style) == Rewrite() && fitsAnywhere
            && DictationQuality.contextual(raw.text, dictionary: dictionary) == raw.text
            && !learned.needsCleanup(raw.text)
            && Cleanup.shouldSkip(local, dictionary: dictionary)
            && (local == raw.text || AgentEdits.issue(raw.text, local, dictionary: dictionary, strict: true) == nil)
        let cleanup: CleanupResult
        chatGPT.refreshStatus()
        // Signed out, even a skipped phrase reports the fallback: every dictation is going in raw.
        if settings.cleanupEnabled && !chatGPT.isSignedIn {
            cleanup = Self.signedOut(raw.text)
        } else if settings.cleanupEnabled && !skipped {
            cleanup = await clean(raw.text, style: style, context: context, learned: learned, onCleaning: onCleaning)
        } else {
            let text = skipped && settings.cleanupEnabled ? learned.finish(learned.corrected(local), context: context) : raw.text
            cleanup = CleanupResult(text: text, milliseconds: 0, fallback: false)
        }
        var result = DictationResult(audioSeconds: audioSeconds, raw: raw.text,
                               text: Self.finish(cleanup.text, style: style), asrMs: raw.milliseconds,
                               cleanupMs: cleanup.milliseconds, fallback: cleanup.fallback, skipped: skipped,
                               firstTokenMs: cleanup.firstTokenMs, app: app, style: style,
                               fallbackReason: cleanup.reason, removedEcho: cleanup.trimmed != nil)
        if style == .agent && cleanup.milliseconds > 0 { result.cleanupTrace = cleanup.trace }
        return result
    }

    private func clean(_ raw: String, style: DictationStyle, context: CursorContext?, learned: Personalization,
                       onCleaning: @MainActor () -> Void = {}) async -> CleanupResult {
        chatGPT.refreshStatus()
        guard chatGPT.isSignedIn else { return Self.signedOut(raw) }
        onCleaning()
        let styles = (try? storage.styles()) ?? .defaults
        let dictionary: [String]
        do { dictionary = try storage.dictionary() } catch {
            return CleanupResult(text: raw, milliseconds: 0, fallback: true,
                                 reason: CleanupFallback(.failed, "Could not read the dictionary: \(error.localizedDescription)"))
        }
        return await learned.clean(raw, style: style, context: context, cleaner: chatGPT, prompt: prompt,
                                   dictionary: dictionary,
                                   instructions: styles.instructions(for: style), rewrite: styles.rewrite(for: style))
    }

    private static func signedOut(_ raw: String) -> CleanupResult {
        FileHandle.standardError.write(Data("cleanup fallback: ChatGPT sign-in or plan usage is unavailable\n".utf8))
        return CleanupResult(text: raw, milliseconds: 0, fallback: true,
                             reason: CleanupFallback(.signedOut, "ChatGPT sign-in or plan usage is unavailable"))
    }

    /// Fillers go even when Luna didn't run; agent text gets straight quotes, since it's read as code.
    public nonisolated static func finish(_ text: String, style: DictationStyle) -> String {
        if style == .agent { return AgentEdits.finish(text) }
        return Cleanup.stripFillers(text)
    }

    /// Cleans a history entry's raw words again, without the field it went into: that field is gone,
    /// and it's what a bad reply usually copied. The entry keeps its id, date and transcript.
    public func reclean(_ entry: DictationResult) async -> DictationResult {
        let style = entry.style ?? .agent
        let cleanup = await clean(entry.raw, style: style, context: nil, learned: (try? storage.personalization()) ?? Personalization())
        var result = entry
        result.text = Self.finish(cleanup.text, style: style)
        result.cleanupMs = cleanup.milliseconds; result.firstTokenMs = cleanup.firstTokenMs
        result.fallback = cleanup.fallback; result.fallbackReason = cleanup.reason; result.removedEcho = false
        result.skipped = false
        result.cleanupTrace = style == .agent && cleanup.milliseconds > 0 ? cleanup.trace : nil
        return result
    }

    /// Rewrites a selection. A fallback result carries the selection unchanged and must not be pasted.
    public func edit(_ selection: String, instruction: String, style: DictationStyle) async -> CleanupResult {
        chatGPT.refreshStatus()
        guard chatGPT.isSignedIn else { return CleanupResult(text: selection, milliseconds: 0, fallback: true) }
        let styles = (try? storage.styles()) ?? .defaults
        let assembled = editPrompt.assemble(selection: selection, instruction: instruction,
                                            dictionary: (try? storage.dictionary()) ?? [], style: styles.instructions(for: style))
        let result = await Cleanup.run(raw: selection, prompt: assembled, cleaner: chatGPT,
                                       timeout: Cleanup.timeoutSeconds(for: selection + " " + instruction))
        // Luna's reply is trimmed; keep the selection's own edges so a selected trailing newline survives.
        let leading = selection.prefix { $0.isWhitespace }, trailing = String(selection.reversed().prefix { $0.isWhitespace }.reversed())
        return CleanupResult(text: result.fallback ? selection : leading + result.text + trailing,
                             milliseconds: result.milliseconds, fallback: result.fallback, firstTokenMs: result.firstTokenMs)
    }
}
