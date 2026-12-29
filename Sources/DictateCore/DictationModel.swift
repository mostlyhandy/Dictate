import AppKit
import ApplicationServices
import Foundation
import Observation
import os

public enum DictationState: Equatable, Sendable {
    case idle, recording(handsFree: Bool), transcribing, cleaning, failed(String)
    /// Nothing failed: the result is on the clipboard instead of pasted, and the message says why.
    case copied(String)
    /// Pasted, but something is worth knowing, such as cleanup falling back to the raw words.
    case notice(String)

    func afterCopy(_ result: Result<Void, Error>, message: String?) -> Self {
        // Fn and Escape both need the recording state to stop capture.
        if case .recording = self { return self }
        switch result {
        case .success: return message.map(Self.copied) ?? self
        case .failure(let error): return .failed(error.localizedDescription)
        }
    }
}

/// The UI replacement seam. Views read state and call these actions only.
@Observable @MainActor
public final class DictationModel {
    private static let captureLog = Logger(subsystem: "com.mostlyhandy.dictate", category: "Recording")
    public private(set) var state: DictationState = .idle
    public private(set) var inputLevel: Float = 0
    public private(set) var microphoneWarning: String?
    @ObservationIgnored private var progress = CaptureProgress(at: 0)
    public private(set) var lastResult: DictationResult?
    public private(set) var permissions = PermissionStatus()
    public private(set) var fnHasSystemAction = false
    public private(set) var waitingForDictate = false
    @ObservationIgnored private var switchingApps = false
    public private(set) var history: [DictationResult] = []
    public private(set) var historyError: String?
    public private(set) var cleanupMetrics = CleanupMetrics.load()

    public func resetCleanupMetrics() {
        cleanupMetrics = CleanupMetrics()
        cleanupMetrics.save()
    }

    private func recordCleanup(_ result: DictationResult) {
        guard let trace = result.cleanupTrace else { return }
        cleanupMetrics.record(trace, fallback: result.fallback, milliseconds: result.cleanupMs)
        cleanupMetrics.save()
    }
    public var editingConversation = false
    @ObservationIgnored private var historyTimer: Timer?
    @ObservationIgnored private var saveThisRecording = false
    public private(set) var dictionary: [String] = []
    public private(set) var styles = StyleSettings.defaults
    /// Chosen at Fn press from the app in front, so the pill can show it while recording.
    public private(set) var activeStyle: DictationStyle = .agent
    @ObservationIgnored private var activeApp: String?
    @ObservationIgnored private var activePID: pid_t?
    @ObservationIgnored private var targeting: Task<DictationTarget, Never>?
    /// Fn+Shift: the words are an instruction for the selected text, not text to paste.
    public private(set) var activeEdit = false
    public private(set) var isReady = false
    public private(set) var conversations: Conversations?
    public private(set) var chatGPTAccount: ChatGPTCleaner?
    public var chatGPTSignInStatus: ChatGPTSignInStatus { chatGPTAccount?.signInStatus ?? .signedOut }
    public var settings: DictateSettings {
        didSet {
            settings.save()
            if !settings.saveHistory { saveThisRecording = false }
            if settings.retention != oldValue.retention { expireHistory() }
            if !settings.suggestSpellings { resetSuggestions() }
            if settings.readVoice != reader.voice { reader.setVoice(settings.readVoice) }
            if settings.readSpeed != reader.speed { reader.setSpeed(settings.readSpeed) }
        }
    }
    /// Reads text aloud. The pill and menu observe its phase, clause and word.
    public let reader: Reader
    /// What the current fn press did to a read: nil if none was active, true if it paused one that
    /// was playing, false if the read was already paused. A tap uses this to pause or resume.
    @ObservationIgnored private var pressTouchedReader: Bool?
    @ObservationIgnored private var readCapture: Task<Void, Never>?
    /// Follows a dictation into T3 Code and hands back the agent's answer.
    @ObservationIgnored public let t3Replies = T3Replies()
    @ObservationIgnored private var replyDelivery: Task<Void, Never>?
    @ObservationIgnored private var pipeline: DictationPipeline?
    @ObservationIgnored private let capture = AudioCapture()
    @ObservationIgnored private let monitor = FnEventMonitor()
    @ObservationIgnored private let pasteboard = DictationPasteboard()
    @ObservationIgnored private var levelTimer: Timer?
    @ObservationIgnored private var permissionTimer: Timer?
    @ObservationIgnored private var processing: Task<Void, Never>?
    @ObservationIgnored private var warmup: Task<Void, Never>?
    @ObservationIgnored private var recording: RecordingTranscription?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var correctionCheck: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    private var corrections = CorrectionSuggestions()
    public var suggestions: [SpellingSuggestion] { corrections.suggestions }
    public var proposedRules: [LearnedRule] { corrections.proposed }
    public private(set) var personalization = Personalization()
    public private(set) var learningError: String?
    public private(set) var devices: DeviceSync?
    public private(set) var devicesError: String?

    public func dismiss(_ change: SpellingSuggestion) { corrections.dismiss(change) }
    public func dismiss(_ rule: LearnedRule) { corrections.dismiss(rule) }

    public func updateRule(_ rule: LearnedRule, accept: Bool) {
        guard let storage = pipeline?.storage else { return }
        do {
            var updated = try storage.personalization()
            if accept {
                guard proposedRules.contains(rule), rule.valid else { return }
                updated.accept(rule)
            } else { updated.remove(rule) }
            try storage.savePersonalization(updated)
            personalization = updated
            learningError = nil
            corrections.dismiss(rule)
        } catch { learningError = error.localizedDescription }
    }

    private func resetSuggestions() {
        correctionCheck?.cancel()
        corrections = CorrectionSuggestions()
    }

    private func checkSubmission() {
        guard settings.suggestSpellings, corrections.watching,
              let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == T3Code.bundleID else { return }
        let pid = app.processIdentifier
        let submitted = Date()
        correctionCheck?.cancel()
        correctionCheck = Task {
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, DictationPasteboard.isFrontmost(pid),
                  let root = await TextAccessibility.shared.t3Tree(pid: pid),
                  !Task.isCancelled, settings.suggestSpellings, DictationPasteboard.isFrontmost(pid),
                  let sent = T3Code.latestUserText(in: root.node) else { return }
            corrections.received(sent, dictionary: dictionary, approved: personalization.rules, now: submitted)
        }
    }

    public init() {
        settings = DictateSettings()
        let telemetry = ReadTelemetry()
        let synthesizer = IsolatedKokoroSynthesizer(telemetry: telemetry)
        reader = Reader(synthesizer: synthesizer, output: SpeechOutput(), telemetry: telemetry)
        reader.voice = settings.readVoice
        reader.speed = settings.readSpeed
        capture.onFailure = { [weak self] message in self?.failRecording(message) }
        reader.onFailure = { [weak self] message in
            // A delayed playback error must not hide the microphone or steal Fn release.
            guard let self, self.recording == nil, self.processing == nil else { return }
            self.state = .failed(message)
        }
        t3Replies.onReply = { [weak self] reply in self?.deliver(reply: reply) }
    }

    public func start() {
        guard !started else { return }
        started = true
        // Global fallback for AX objects without a shorter timeout. IPC runs on TextAccessibility.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        do {
            let pipeline = try DictationPipeline(settings: settings)
            self.pipeline = pipeline
            if !Installation.current.isPreview {
                do {
                    let devices = try DeviceSync(storage: pipeline.storage)
                    devices.refresh = { [weak self] in
                        guard let self else { return }
                        do {
                            let current = try pipeline.storage.profile()
                            if dictionary != current.dictionary { dictionary = current.dictionary }
                            if styles != current.styles { styles = current.styles }
                            if personalization != current.learned { personalization = current.learned }
                        } catch { devicesError = error.localizedDescription }
                    }
                    self.devices = devices
                    devices.start()
                } catch { devicesError = error.localizedDescription }
            }
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [transcriber = pipeline.transcriber] _ in Task { await transcriber.refreshAfterIdle() } }
            conversations = Conversations(directory: pipeline.storage.directory, transcriber: pipeline.transcriber)
            chatGPTAccount = pipeline.chatGPT
            dictionary = try pipeline.storage.dictionary()
            styles = try pipeline.storage.styles()
            do { personalization = try pipeline.storage.personalization() }
            catch { learningError = error.localizedDescription }
            do {
                history = try pipeline.storage.history().reversed()
                lastResult = history.first
                expireHistory()
            } catch { historyError = error.localizedDescription }
            let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.expireHistory() }
            }
            historyTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            warmup = Task {
                do {
                    try await pipeline.warm(settings: settings, launchingApp: true); isReady = true
                    // Then the reading voice, so no read ever waits ~2.5 s for a cold start.
                    reader.prewarm()
                }
                catch { failRecording(error.localizedDescription) }
            }
        } catch { state = .failed(error.localizedDescription) }
        monitor.onAction = { [weak self] action in self?.handle(action) }
        monitor.onShift = { [weak self] in
            if case .recording = self?.state { self?.activeEdit = true }
        }
        monitor.onRead = { [weak self] in
            guard let self, !shortcutsPaused else { return }
            readAloud()
        }
        monitor.onReturn = { [weak self] in
            guard let self, !shortcutsPaused else { return }
            checkSubmission()
        }
        monitor.onTap = { [weak self] in self?.tapped() }
        monitor.onEscape = { [weak self] tapPending in self?.escapePressed(tapPending: tapPending) }
        refreshPermissions()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
        permissionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    public func stop() {
        devices?.stop()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        resetSuggestions()
        conversations?.shutdown()
        t3Replies.cancel(); replyDelivery?.cancel()
        reader.shutdown()
        readCapture?.cancel()
        warmup?.cancel(); processing?.cancel(); targeting?.cancel()
        recording?.cancel(); recording = nil
        levelTimer?.invalidate(); permissionTimer?.invalidate(); historyTimer?.invalidate()
        monitor.stop()
        _ = try? capture.stop()
        pasteboard.restore()
    }

    public func cancel() {
        cancelRecording(resetGesture: true)
    }
    public func signInWithChatGPT() {
        Task { try? await chatGPTAccount?.signInWithChatGPT() }
    }
    public func signOutOfChatGPT() {
        Task { try? await chatGPTAccount?.signOutOfChatGPT() }
    }
    private func failRecording(_ message: String) {
        // Stop unconditionally before publishing failure; release/Esc require .recording.
        _ = try? capture.stop()
        levelTimer?.invalidate(); levelTimer = nil; inputLevel = 0
        recording?.cancel(); recording = nil
        monitor.reset()
        state = .failed(message)
    }
    private func cancelRecording(resetGesture: Bool) {
        guard recording != nil else { return }
        let samples = try? capture.stop()
        levelTimer?.invalidate(); levelTimer = nil; inputLevel = 0
        recording?.cancel(); recording = nil
        targeting?.cancel(); targeting = nil
        if resetGesture { monitor.reset() }
        if (samples?.count ?? 0) >= AudioSegmenter.sampleRate {
            Self.captureLog.notice("Recording canceled")
            state = .notice("Recording canceled")
        } else { state = .idle }
    }
    public func copyLast() {
        if let lastResult { copyResult(lastResult.text, message: nil) }
    }
    private func copyResult(_ text: String, message: String?) {
        let result = Result { try pasteboard.copy(text) }
        state = state.afterCopy(result, message: message)
    }
    public func copyText(_ entry: DictationResult) {
        copyResult(entry.text, message: "Dictation copied")
    }
    public func copyRaw(_ entry: DictationResult) {
        copyResult(entry.raw, message: "Raw transcript copied")
    }
    /// Runs cleanup on an entry's raw words again, updates it in history and copies the result.
    public func recleanHistoryEntry(_ entry: DictationResult) {
        guard processing == nil, let pipeline, history.contains(where: { $0.id == entry.id }) else { return }
        if case .recording = state { return }
        processing = Task {
            defer { processing = nil }
            state = .cleaning
            let result = await pipeline.reclean(entry)
            guard !Task.isCancelled else { return }
            recordCleanup(result)
            if let reason = result.fallbackReason {
                state = .failed("Couldn't clean again: \(reason.notice.components(separatedBy: ";")[0])"); return
            }
            if result.cleanupTrace?.partial == true {
                copyResult(result.text, message: "Partial cleanup copied. History unchanged.")
                return
            }
            do { try pipeline.storage.replace(result) } catch { state = .failed(error.localizedDescription); return }
            if let index = history.firstIndex(where: { $0.id == result.id }) { history[index] = result }
            if lastResult?.id == result.id { lastResult = result }
            copyResult(result.text, message: "Cleaned again and copied")
        }
    }

    private func expireHistory() {
        guard let cutoff = settings.retention.cutoff(now: Date()),
              history.contains(where: { $0.date <= cutoff }) else { return }
        removeHistory { $0.date <= cutoff }
    }

    public func deleteHistoryEntry(_ entry: DictationResult) {
        removeHistory { $0.id == entry.id }
    }

    private func removeHistory(where remove: (DictationResult) -> Bool) {
        guard let pipeline else { return }
        do {
            let ids = try pipeline.storage.removeHistory(where: remove)
            history.removeAll { ids.contains($0.id) }
            if let lastResult, ids.contains(lastResult.id) { self.lastResult = history.first }
            if !ids.isEmpty { resetSuggestions() }
            historyError = nil
        } catch { historyError = error.localizedDescription }
    }

    private func remember(_ result: DictationResult) {
        recordCleanup(result)
        lastResult = result
        guard saveThisRecording, settings.saveHistory, let pipeline else { return }
        do {
            try pipeline.storage.append(result)
            history.insert(result, at: 0)
        } catch {
            historyError = error.localizedDescription
            state = .failed("Could not save history: " + error.localizedDescription)
        }
    }

    public func clearHistory() {
        do {
            try pipeline?.storage.clearHistory()
            saveThisRecording = false
            history = []; lastResult = nil; historyError = nil; resetSuggestions()
        }
        catch { state = .failed(error.localizedDescription) }
    }
    public func addDictionaryTerm(_ term: String) {
        let additions = term.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        do {
            guard let storage = pipeline?.storage else { return }
            var terms = try storage.dictionary()
            for term in additions where !terms.contains(term) { terms.append(term) }
            try storage.saveDictionary(terms); dictionary = terms
        } catch { state = .failed(error.localizedDescription) }
    }
    public func removeDictionaryTerm(_ term: String) {
        do {
            guard let storage = pipeline?.storage else { return }
            let terms = try storage.dictionary().filter { $0 != term }
            try storage.saveDictionary(terms); dictionary = terms
        } catch { state = .failed(error.localizedDescription) }
    }
    public func updateStyles(_ change: (inout StyleSettings) -> Void) {
        guard let storage = pipeline?.storage else { return }
        var next = styles
        change(&next)
        do { try storage.saveStyles(next); styles = next }
        catch { state = .failed(error.localizedDescription) }
    }
    /// Rewrites the selection in the app in front without speaking, from the menu.
    public func editSelection(_ preset: EditPreset) {
        guard processing == nil else { return }
        if case .recording = state { return }
        let target = DictationTarget.currentApp()
        processing = Task {
            defer { processing = nil }
            guard let selection = await pasteboard.copySelection(pid: target.pid, userInputCount: { self.monitor.userInputCount }) else {
                state = .failed("Select some text to edit first."); return
            }
            let target = await target.readingPageTitle()
            await edit(selection: selection, instruction: preset.instruction, style: styles.style(for: target))
        }
    }
    private func edit(selection: DictationPasteboard.Selection, instruction: String, style: DictationStyle) async {
        guard !Task.isCancelled, let pipeline else { return }
        state = .cleaning
        guard !selection.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            state = .failed("Select some text to edit first."); return
        }
        let result = await pipeline.edit(selection.text, instruction: instruction, style: style)
        guard !Task.isCancelled else { return }
        // Pasting a fallback would replace the selection with itself at best; leave the text alone.
        guard !result.fallback else { state = .failed("Couldn't edit; your text is unchanged."); return }
        let released = await DictationPasteboard.waitForModifiers()
        guard !Task.isCancelled else { return }
        guard released else {
            copyResult(result.text, message: "Edit copied, not pasted: keys were held"); return
        }
        // A click elsewhere while Luna worked would paste the edit in the wrong place.
        let stillSelected = await pasteboard.stillSelected(selection)
        guard !Task.isCancelled else { return }
        if !stillSelected {
            copyResult(result.text, message: "Edit copied, not pasted: couldn't confirm the selection"); return
        }
        do { try pasteboard.paste(result.text); state = .idle }
        catch { copyResult(result.text, message: "Edit copied, not pasted: paste failed") }
    }
    public func requestMicrophone() {
        Task { await Permissions.requestMicrophone(); refreshPermissions() }
    }
    public func requestAccessibility() { Permissions.requestAccessibility(); refreshPermissions() }
    public func openKeyboardSettings() { Permissions.openKeyboardSettings() }
    private var shortcutsPaused: Bool {
        switchingApps || (Installation.current.isPreview && Installation.regularIsRunning)
    }

    public func refreshPermissions() {
        fnHasSystemAction = Permissions.fnHasSystemAction
        permissions = Permissions.status()
        waitingForDictate = Installation.current.isPreview && Installation.regularIsRunning
        if !permissions.accessibility {
            cancel()
            monitor.stop()
        } else if waitingForDictate || switchingApps {
            // A second launch must not discard a recording in progress. Still listen for its release.
            if recording == nil { monitor.stop() }
        } else {
            if !monitor.start() { state = .failed("Could not listen for Fn. Check Accessibility access and reopen \(Installation.current.name).") }
        }
    }

    public var canRecordConversation: Bool {
        switch state {
        case .recording, .transcribing, .cleaning: return false
        default:
            return isReady && permissions.microphone == .granted && conversations?.busy == false
                && processing == nil && recording == nil && readCapture == nil && !reader.isActive
        }
    }

    public func recordConversation(device: String? = nil, system: Bool = false) {
        guard canRecordConversation else { return }
        monitor.reset()
        conversations?.record(device: device, system: system)
    }

    // MARK: Reading

    /// fn + ⌥ or the menu: read the selection, or text after the cursor. Stops a read already going.
    public func readAloud() {
        guard conversations?.isRecording != true else { return }
        if reader.isActive { reader.stop(); return }
        switch state {
        case .recording, .transcribing, .cleaning: return
        default: break
        }
        guard processing == nil, readCapture == nil else { return }
        guard permissions.accessibility else {
            state = .failed("Grant Accessibility access in the \(Installation.current.name) menu."); return
        }
        let target = DictationTarget.currentApp()
        // If the TTS worker was unloaded while idle, start waking it while text is being captured.
        reader.prewarm()
        readCapture = Task {
            defer { readCapture = nil }
            await CursorContext.prepare(target)
            let found = await readableText(in: target)
            // fn went down while the text was being found: that recording comes first, and the
            // state belongs to it now.
            guard !Task.isCancelled, !isDictating else { return }
            guard case .text(let text) = found, reader.read(text, app: target.appName) else {
                state = .notice(found == .noReply ? "No reply to read yet" : "Select text to read"); return
            }
            state = .idle
        }
    }

    public var readyToRestart: Bool {
        !editingConversation && readyToRead && recording == nil && conversations?.busy != true && devices?.busy != true
    }

    public func beginSwitch() -> Bool {
        guard readyToRestart, !switchingApps else { return false }
        switchingApps = true
        monitor.stop()
        return true
    }

    public func cancelSwitch() {
        switchingApps = false
        refreshPermissions()
    }

    public func reviewTransfer(_ direction: PreviewTransfer.Direction) throws -> PreviewTransfer {
        guard let storage = pipeline?.storage, readyToRestart else { throw DeviceProfile.invalid }
        let (from, to) = try PreviewTransfer.stores(direction, preview: storage)
        return try PreviewTransfer.review(direction, from: from, to: to)
    }

    public func applyTransfer(_ review: PreviewTransfer, selected: Set<String>) throws {
        guard let storage = pipeline?.storage, readyToRestart else { throw DeviceProfile.invalid }
        let (from, to) = try PreviewTransfer.stores(review.direction, preview: storage)
        try review.commit(selected, from: from, to: to) { !Installation.regularIsRunning }
        if review.direction == .intoPreview {
            let profile = try storage.profile()
            dictionary = profile.dictionary
            personalization = profile.learned
            styles = profile.styles
            resetSuggestions()
        }
    }

    private var isDictating: Bool {
        if conversations?.isRecording == true { return true }
        return switch state {
        case .recording, .transcribing, .cleaning: true
        default: false
        }
    }

    /// Nothing is being dictated, processed or read, so a reply can start without talking over you.
    private var readyToRead: Bool {
        !isDictating && processing == nil && readCapture == nil && !reader.isActive
    }

    private func deliver(reply: String) {
        replyDelivery?.cancel()
        replyDelivery = Task {
            // Wait up to ten minutes for a quiet moment rather than interrupt.
            for _ in 0..<1_200 where !readyToRead {
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled, settings.readT3Replies, readyToRead else { return }
            reader.read(reply, app: "T3 Code")
        }
    }

    public func previewVoice(_ voice: ReadVoice) {
        guard !isDictating else { return }
        reader.stop(fade: 0.03)
        reader.read("Hi, I'm \(voice.name). This is how I'll sound when I read to you.", voice: voice, app: "Dictate Settings")
    }

    private enum Readable: Equatable { case text(String), noReply, nothing }

    private func readableText(in target: DictationTarget) async -> Readable {
        guard let pid = target.pid else { return .nothing }
        let selection = await TextAccessibility.shared.selection(pid: pid)
        if selection?.secure == true { return .nothing }
        if let text = selection?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .text(text) }
        // T3 Code with nothing selected: the agent's latest reply in the open thread.
        if target.bundleID == T3Code.bundleID {
            let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL
            switch await T3Code.capture(pid: pid, bundleURL: bundleURL)?.reply {
            case .text(let reply): return .text(reply)
            case .noReply?: return .noReply
            // Not a thread T3 could show us. The focused field would be your draft in the composer,
            // which isn't what fn + option means here.
            case nil: return .nothing
            }
        }
        // Only fall back to Copy when Accessibility couldn't tell us; an empty caret in an editor
        // would otherwise copy its whole line in some apps.
        if selection?.checkable != true,
           let copied = await pasteboard.copySelection(pid: pid, userInputCount: { self.monitor.userInputCount })?.text,
           !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(copied)
        }
        guard DictationPasteboard.isFrontmost(pid) else { return .nothing }
        if let text = await TextAccessibility.shared.textFromCursor(pid: pid),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(text)
        }
        return .nothing
    }

    /// A lone fn tap: pause a playing read (already paused when fn went down), or resume a paused one.
    private func tapped() {
        guard let wasPlaying = pressTouchedReader else { return }
        pressTouchedReader = nil
        if !wasPlaying { reader.resume() }
    }

    /// - Parameter tapPending: fn was tapped and released moments ago; the "recording" is only the
    ///   gesture waiting to see whether a second tap follows.
    private func escapePressed(tapPending: Bool) {
        // During a real recording, Esc belongs to dictation, which cancels it.
        if case .recording = state, !tapPending { return }
        pressTouchedReader = nil
        if reader.isActive { reader.stop() }
    }

    private func handle(_ action: FnGesture.Action) {
        if conversations?.isRecording == true { monitor.reset(); return }
        switch action {
        case .start:
            // Recheck here as well as on the timer. Older releases don't know about Preview.
            guard !shortcutsPaused else { monitor.reset(); return }
            // A read still finding its text gives way to the recording.
            readCapture?.cancel()
            // Before the microphone opens, so the recording never hears the voice.
            if reader.isActive {
                pressTouchedReader = reader.phase != .paused
                reader.pause()
            } else {
                pressTouchedReader = nil
            }
            beginRecording()
        case .latch:
            if case .recording = state { state = .recording(handsFree: true) }
        case .finish: finishRecording()
        case .recover: finishRecording(localOnly: true)
        case .interruptedShortcut: finishRecording(localOnly: true, shortcut: true)
        case .cancel: cancelRecording(resetGesture: false)
        }
    }
    private func beginRecording() {
        guard processing == nil, let pipeline else { monitor.reset(); return }
        guard permissions.ready else {
            state = .failed("Grant microphone and Accessibility access in the \(Installation.current.name) menu.")
            monitor.reset(); return
        }
        do {
            saveThisRecording = settings.saveHistory
            // Starting the microphone can itself be delayed under load.
            progress = CaptureProgress(at: monitor.holdStartedAt ?? ProcessInfo.processInfo.systemUptime)
            try capture.start()
            microphoneWarning = nil
            Task { await pipeline.transcriber.refreshAfterIdle() }
            let target = DictationTarget.currentApp()
            // Read per dictation, like the dictionary, so external edits to styles.json apply too.
            styles = (try? pipeline.storage.styles()) ?? styles
            activeStyle = styles.style(for: target)
            activeApp = target.appName
            activePID = target.pid
            activeEdit = false
            let recording = RecordingTranscription(transcriber: pipeline.transcriber)
            self.recording = recording
            // Wake Electron and read browser titles without blocking the Fn event tap.
            targeting = Task {
                await CursorContext.prepare(target)
                let target = await target.readingPageTitle()
                if self.recording === recording { activeStyle = styles.style(for: target) }
                return target
            }
            pipeline.prepareCleanup(settings: settings)
            state = .recording(handsFree: false)
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inputLevel = self.capture.inputLevel
                    if let recording = self.recording {
                        let samples = self.capture.samples(since: recording.sampleCount)
                        let warning = self.progress.warning(newSamples: samples, at: ProcessInfo.processInfo.systemUptime)
                        if warning != self.microphoneWarning {
                            if warning != nil { Self.captureLog.notice("Microphone input warning, samples \(recording.sampleCount)") }
                            self.microphoneWarning = warning
                        }
                        recording.append(samples)
                    }
                }
            }
            levelTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } catch { monitor.reset(); state = .failed(error.localizedDescription) }
    }
    /// A failed segment must not cost the entire dictation. Retry the original
    /// buffer once on device, without repeating a cleanup or saving microphone data.
    static func recognize(finish: () async throws -> SegmentedTranscript,
                          retry: () async throws -> (text: String, milliseconds: Double)) async throws -> SegmentedTranscript {
        let start = ContinuousClock.now
        do {
            let transcript = try await finish()
            try Task.checkCancellation()
            if !transcript.text.isEmpty { return transcript }
            captureLog.notice("Empty recognition, retrying original audio")
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            captureLog.notice("Segment recognition failed, retrying original audio")
        }
        let result = try await retry()
        try Task.checkCancellation()
        guard !result.text.isEmpty else {
            captureLog.notice("No recognized speech after retry")
            throw DictateError.message("No speech recognized. Check your microphone.")
        }
        return SegmentedTranscript(text: result.text, milliseconds: elapsedMs(since: start), segments: [])
    }

    private func finishRecording(localOnly: Bool = false, shortcut: Bool = false) {
        guard let recording, let pipeline else { return }
        let releasedAt = ContinuousClock.now
        let releasedUptime = ProcessInfo.processInfo.systemUptime
        self.recording = nil
        levelTimer?.invalidate(); levelTimer = nil; inputLevel = 0
        let targeting = self.targeting
        self.targeting = nil
        do {
            let samples = try capture.stop()
            let gap = progress.missingFrames(sampleCount: samples.count, at: releasedUptime)
            if shortcut && samples.count < AudioSegmenter.sampleRate && !gap {
                recording.cancel(); targeting?.cancel()
                state = .notice("Recording canceled by shortcut")
                return
            }
            guard AudioCapture.hasAudio(samples) else {
                recording.cancel(); targeting?.cancel()
                Self.captureLog.notice("No usable audio on release, samples \(samples.count)")
                if samples.isEmpty { state = .failed("Microphone delivered no audio. Try again.") }
                else if samples.count < 4_800 { state = .failed("Too little audio. Hold Fn while speaking.") }
                else { state = .failed("No sound detected. Check your microphone.") }
                return
            }
            Self.captureLog.notice("Recording finished, samples \(samples.count), gap \(gap), local recovery \(localOnly), shortcut \(shortcut)")
            recording.append(Array(samples.dropFirst(recording.sampleCount)))
            recording.flushTail()
            state = .transcribing
            let settings = settings, app = activeApp, pid = activePID, isEdit = activeEdit
            let seconds = Double(samples.count) / Double(AudioSegmenter.sampleRate)
            func recognize() async throws -> SegmentedTranscript {
                try await Self.recognize(finish: { try await recording.finish() },
                                         retry: { try await pipeline.transcriber.transcribe(samples) })
            }
            if localOnly || gap {
                targeting?.cancel()
                let style = activeStyle
                processing = Task {
                    defer { recording.cancel(); processing = nil }
                    do {
                        let transcript = try await recognize()
                        try Task.checkCancellation()
                        var result = DictationResult(audioSeconds: seconds, raw: transcript.text, text: transcript.text,
                            asrMs: transcript.milliseconds, cleanupMs: 0, fallback: false, skipped: true, app: app, style: style)
                        result.captureRecovery = gap ? .audioGap : .missedRelease
                        state = .notice(gap ? "Audio gap. Check Copy Last Dictation." : "Fn interrupted. Use Copy Last Dictation.")
                        // Edits and possible shortcuts never belong in History.
                        if isEdit || shortcut { lastResult = result } else { remember(result) }
                    } catch { state = .failed(error.localizedDescription) }
                }
                return
            }
            if isEdit {
                processing = Task {
                    defer { recording.cancel(); processing = nil }
                    do {
                        // Capture the target before ASR can yield long enough for the selection to move.
                        guard let selection = await pasteboard.copySelection(pid: pid, userInputCount: { self.monitor.userInputCount }) else {
                            recording.cancel(); state = .failed("Select some text to edit first."); return
                        }
                        let instruction = try await recognize().text
                        try Task.checkCancellation()
                        let target = await targeting?.value
                        try Task.checkCancellation()
                        await edit(selection: selection, instruction: instruction, style: target.map(styles.style(for:)) ?? activeStyle)
                    } catch { state = .failed(error.localizedDescription) }
                }
                return
            }
            processing = Task {
                defer { recording.cancel(); processing = nil }
                do {
                    let insertionTarget = await pasteboard.insertionTarget(pid: pid)
                    let context = await CursorContext.read(pid: pid)
                    let target = await targeting?.value
                    let style = target.map(styles.style(for:)) ?? activeStyle
                    try Task.checkCancellation()
                    let raw = try await recognize()
                    try Task.checkCancellation()
                    guard var result = await pipeline.process(raw, audioSeconds: seconds,
                        settings: settings, style: style, app: app, context: context, onCleaning: { self.state = .cleaning }) else {
                        state = .failed("No speech recognized. Check your microphone."); return
                    }
                    try Task.checkCancellation()
                    defer { remember(result) }
                    let released = await DictationPasteboard.waitForModifiers()
                    try Task.checkCancellation()
                    guard released else {
                        copyResult(result.text, message: "Copied, not pasted: keys were held"); return
                    }
                    // Spaces come from the field as it is now; unknown means paste as is.
                    let pasteContext = await CursorContext.read(pid: pid)
                    try Task.checkCancellation()
                    guard let pid, DictationPasteboard.isFrontmost(pid) else {
                        copyResult(result.text, message: "Copied, not pasted: you switched apps"); return
                    }
                    if let insertionTarget, !(await pasteboard.stillSelected(insertionTarget)) {
                        try Task.checkCancellation()
                        copyResult(result.text, message: "Copied, not pasted: the cursor moved"); return
                    }
                    try Task.checkCancellation()
                    try pasteboard.paste(pasteContext?.joined(result.text) ?? result.text)
                    result.pasteMs = elapsedMs(since: releasedAt)
                    let bundleID = target?.bundleID ?? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                    if settings.readT3Replies, bundleID == T3Code.bundleID { t3Replies.watch(pasted: result.text) }
                    if settings.suggestSpellings, bundleID == T3Code.bundleID, style == .agent {
                        corrections.pasted(result.text, raw: result.raw)
                    }
                    let warning: DictationState? = style == .agent && DictationQuality.ambiguous(result.raw)
                        ? .notice("Check the last instruction before sending") : nil
                    let partial: DictationState? = result.cleanupTrace?.partial == true
                        ? .notice("Some passages kept your original words") : nil
                    state = warning ?? result.fallbackReason.map { .notice($0.notice) } ?? partial ?? .idle
                } catch { state = .failed(error.localizedDescription) }
            }
        } catch {
            recording.cancel(); targeting?.cancel()
            Self.captureLog.notice("Microphone stop failed")
            state = .failed(error.localizedDescription)
        }
    }
}
