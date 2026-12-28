import AVFoundation
import Foundation
import FoundationModels
import Observation

@Observable @MainActor
public final class Conversations {
    public private(set) var items: [Conversation] = []
    public private(set) var selection: UUID?
    public var selected: Conversation? { items.first { $0.id == selection } }
    public var transcript: String {
        guard let item = selected else { return "" }
        return item.document.revisions.isEmpty && !item.legacy.isEmpty ? item.legacy : item.document.transcript
    }
    public var summary: String { selected?.oldSummary ?? "" }
    public var error: String?
    public private(set) var recordedSeconds: TimeInterval?
    public private(set) var paused = false
    public private(set) var level: Float = 0
    public private(set) var draft = ""
    public private(set) var activity: String?
    public private(set) var processing: UUID?
    public private(set) var recording: UUID?
    public private(set) var includesSystem = false
    public var isRecording: Bool { recording != nil }
    public var busy: Bool { isRecording || activity != nil }
    @ObservationIgnored private var recorder: ConversationCapture?
    @ObservationIgnored private var progress = RecordingProgress()
    @ObservationIgnored private var check: Timer?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var draftTask: Task<Void, Never>?
    private let directory: URL
    private let transcriber: ParakeetTranscriber

    init(directory: URL, transcriber: ParakeetTranscriber) {
        self.directory = directory.appending(path: "Conversations")
        self.transcriber = transcriber
    }

    public func load() {
        guard !busy else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            items = try Conversation.load(from: directory)
            select(selected ?? items.first)
        } catch { self.error = error.localizedDescription }
    }

    public func select(_ item: Conversation?) {
        guard !isRecording else { return }
        selection = item?.id
    }

    private func newItem() -> Conversation {
        let id = UUID()
        return Conversation(id: id, date: Date(), audio: directory.appending(path: id.uuidString + ".caf"))
    }

    @discardableResult
    private func update(_ id: UUID, _ change: (inout ConversationDocument) -> Void) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        var item = items[index]
        change(&item.document)
        do {
            try item.persist()
            items[index] = item
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    public func rename(_ id: UUID, to name: String) {
        update(id) { $0.name = name.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    public func favorite(_ id: UUID) { update(id) { $0.favorite.toggle() } }

    public func bookmark(_ id: UUID, at seconds: Double) {
        update(id) { doc in
            if let i = doc.bookmarks.firstIndex(where: { abs($0 - seconds) < 0.5 }) {
                doc.bookmarks.remove(at: i)
            } else { doc.bookmarks.append(seconds); doc.bookmarks.sort() }
        }
    }

    @discardableResult
    public func edit(_ id: UUID, passage: UUID, text: String, speaker: String, all: Bool) -> Bool {
        guard processing != id, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let original = items.first(where: { $0.id == id })?.document.passages.first(where: { $0.id == passage })
        else { return false }
        let name = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        return update(id) { doc in
            doc.revise("Edit at \(original.timestamp)") { line in
                if line.id == passage {
                    line.text = text
                    line.uncertain = []
                    line.speaker = name
                } else if all && !original.speaker.isEmpty && line.speaker == original.speaker {
                    line.speaker = name
                }
            }
        }
    }

    public func undo(_ id: UUID, through revision: UUID) {
        guard processing != id else { return }
        update(id) { $0.undo(through: revision) }
    }

    public func trash(_ id: UUID) {
        guard id != processing, id != recording, let item = items.first(where: { $0.id == id }) else { return }
        let fm = FileManager.default
        let folder = directory.appending(path: "Deleted \(id.uuidString)")
        var moved: [URL] = []
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for file in [item.documentFile, item.summaryFile, item.transcriptFile, item.audio] where fm.fileExists(atPath: file.path) {
                let flags = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard flags.isRegularFile == true, flags.isSymbolicLink != true else {
                    throw DictateError.message("Unexpected file in the recording folder.")
                }
                try fm.moveItem(at: file, to: folder.appending(path: file.lastPathComponent))
                moved.append(file)
            }
            try fm.trashItem(at: folder, resultingItemURL: nil)
            items.removeAll { $0.id == id }
            if selection == id { selection = items.first?.id }
        } catch {
            for file in moved.reversed() { try? fm.moveItem(at: folder.appending(path: file.lastPathComponent), to: file) }
            // rmdir cannot remove files remaining after an incomplete rollback.
            _ = rmdir(folder.path)
            self.error = "Couldn’t move this conversation to Trash. Check the Conversations folder. \(error.localizedDescription)"
        }
    }

    func record(device: String? = nil, system: Bool = false,
                hasSystemAccess: () -> Bool = { Permissions.systemAudioAllowed }) {
        guard !busy else { return }
        // Authorization can be revoked while setup is open. Never create an
        // empty entry or silently switch to microphone-only recording.
        guard !system || hasSystemAccess() else {
            error = ConversationCapture.permissionMessage
            return
        }
        let item = newItem()
        do {
            let capture = try ConversationCapture(audio: item.audio)
            self.recorder = capture
            items.insert(item, at: 0)
            selection = item.id
            recording = item.id
            includesSystem = system
            draft = ""
            error = nil
            progress = RecordingProgress()
            startTask = Task { [self] in
                do {
                    try await capture.start(device: device, system: system)
                    guard recording == item.id else { capture.stop(); return }
                    recordedSeconds = 0
                    var ticks = 0
                    let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self, self.recording == item.id else { return }
                            ticks += 1
                            self.tick(capture, checkProgress: ticks.isMultiple(of: 10))
                        }
                    }
                    check = timer
                    RunLoop.main.add(timer, forMode: .common)
                } catch {
                    guard recording == item.id else { return }
                    stop(transcribe: false)
                    self.error = ConversationCapture.failureMessage(error)
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func tick(_ capture: ConversationCapture, checkProgress: Bool) {
        let state = capture.snapshot()
        if state.fault != nil || (!paused && checkProgress && !progress.observe(state.mic)) {
            stop(transcribe: false)
            if state.fault == nil, error == nil {
                error = "Recording interrupted. Review the saved audio before transcribing."
            }
            return
        }
        recordedSeconds = state.time
        level = state.level
        guard !paused, draftTask == nil, checkProgress else { return }
        let samples = capture.draft()
        guard !samples.isEmpty, AudioLevel.rms(samples) >= 0.000_5 else { return }
        draftTask = Task {
            let text = try? await transcriber.transcribe(samples).text
            guard recorder === capture else { return }
            if let text, !text.isEmpty { draft = String((draft + " " + text).suffix(1800)) }
            draftTask = nil
        }
    }

    public func togglePause() {
        guard let recorder, recordedSeconds != nil else { return }
        paused.toggle()
        recorder.pause(paused)
    }

    public func stop(transcribe: Bool = true) {
        guard let recorder, let id = recording else { return }
        check?.invalidate(); check = nil
        startTask?.cancel(); startTask = nil
        draftTask?.cancel(); draftTask = nil
        recorder.stop()
        let state = recorder.snapshot()
        self.recorder = nil
        recording = nil
        recordedSeconds = nil
        paused = false
        level = 0
        includesSystem = false
        draft = ""
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].duration = state.time }
        if let fault = state.fault { error = fault }
        else if state.time == 0 {
            error = "No audio was recorded."
            if selected?.id == id, let item = selected, item.saved == nil {
                try? FileManager.default.removeItem(at: item.audio)
                items.removeAll { $0.id == id }
                selection = items.first?.id
            }
        } else if transcribe { self.transcribe() }
    }

    public func importMedia(_ source: URL) {
        guard !busy else { return }
        let item = newItem()
        let prior = selection
        run("Importing audio…", id: item.id) {
            try await item.importMedia(source)
            var imported = item
            try imported.read()
            self.items.insert(imported, at: 0)
            if self.selection == prior { self.selection = item.id }
            self.rename(item.id, to: source.deletingPathExtension().lastPathComponent)
            self.activity = "Transcribing on this Mac…"
            try await self.recognize(imported)
        }
    }

    private func run(_ label: String, id: UUID, operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        activity = label
        processing = id
        error = nil
        task = Task {
            defer { activity = nil; processing = nil; task = nil }
            do { try await operation() }
            catch { self.error = Task.isCancelled ? "Processing stopped. Saved files are still available." : error.localizedDescription }
        }
    }

    private func recognize(_ item: Conversation) async throws {
        let lines = try await item.transcribe { [transcriber] samples in try await transcriber.recognize(samples) }
        let waveform = try? await item.waveform()
        if !update(item.id, { $0.passages = lines; $0.waveform = waveform }) { loadAfterFailedSave(item.id) }
    }

    private func loadAfterFailedSave(_ id: UUID) {
        // The immutable text may already exist even if saving richer timing failed.
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        try? items[index].read()
    }

    public func transcribe() {
        guard let item = selected, item.document.passages.isEmpty, item.problem == nil else { return }
        run("Transcribing on this Mac…", id: item.id) { try await self.recognize(item) }
    }

    public func detectSpeakers() {
        guard let item = selected, !item.document.passages.isEmpty else { return }
        run("Detecting speakers on this Mac…", id: item.id) {
            let turns = try await SpeakerTurn.detect(item.audio)
            try Task.checkCancellation()
            self.update(item.id) { $0.assign(turns) }
        }
    }

    public func localNotes() {
        guard let item = selected, processing != item.id, !item.document.passages.isEmpty else { return }
        update(item.id) { $0.setNotes(ConversationNote.local($0.passages), provider: "Local highlights") }
    }

    public var canSummarizeLocally: Bool { SystemLanguageModel.default.isAvailable }

    public func summarizeLocally() {
        guard let item = selected, !item.document.passages.isEmpty else { return }
        run("Summarizing on this Mac…", id: item.id) {
            let notes = try await ConversationNote.onDevice(item.document.passages)
            try Task.checkCancellation()
            self.update(item.id) { $0.setNotes(notes, provider: "On this Mac") }
        }
    }

    public func summarize(using account: any TranscriptCleaner) {
        guard let item = selected, !item.document.passages.isEmpty else { return }
        run("Summarizing with ChatGPT…", id: item.id) {
            do {
                try Task.checkCancellation()
                let notes = try await ConversationNote.request(item.document.passages, using: account)
                try Task.checkCancellation()
                self.update(item.id) { $0.setNotes(notes, provider: "ChatGPT") }
            } catch {
                if Task.isCancelled { self.error = "Stopped waiting. The transcript may already have been sent." }
                else { throw error }
            }
        }
    }

    public func cancelProcessing() { task?.cancel() }

    func shutdown() {
        stop(transcribe: false)
        task?.cancel()
    }
}
