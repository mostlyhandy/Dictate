import AppKit
import AVFoundation
import DictateCore
import SwiftUI
import UniformTypeIdentifiers

struct ConversationsView: View {
    let model: DictationModel
    let library: Conversations
    private var query = SwiftUI.State(initialValue: "")
    private var favorites = SwiftUI.State(initialValue: false)
    private var setup = SwiftUI.State(initialValue: false)

    init(model: DictationModel, library: Conversations) {
        self.model = model
        self.library = library
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 264)
            Divider()
            VStack(spacing: 0) {
                if let activity = library.activity {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(activity).lineLimit(1)
                        Spacer()
                        Button("Cancel") { library.cancelProcessing() }
                    }.padding(12)
                    Divider()
                }
                if let error = library.error {
                    HStack {
                        Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark") { library.error = nil }.labelStyle(.iconOnly)
                    }.padding(12).background(.orange.opacity(0.1))
                }
                if library.isRecording {
                    CaptureView(library: library)
                } else if let item = library.selected {
                    ConversationEditor(model: model, library: library, item: item).id(item.id)
                } else {
                    ContentUnavailableView("Your conversations", systemImage: "waveform", description:
                        Text("Record a conversation or import audio or video.\nTranscription runs on this Mac."))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 820, minHeight: 500)
        .onAppear { library.load() }
        .onDisappear { library.stop() }
        .sheet(isPresented: setup.projectedValue) {
            RecordingSetup(model: model) { device, system in
                query.wrappedValue = ""
                favorites.wrappedValue = false
                model.recordConversation(device: device, system: system)
            }
        }
    }

    private var sidebar: some View {
        let matches = library.items.filter {
            (!favorites.wrappedValue || $0.document.favorite) && $0.matches(query.wrappedValue)
        }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Library").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    Text(matches.count == 1 ? "1 recording" : "\(matches.count) recordings")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button(action: importFile) {
                    Label("Import…", systemImage: "square.and.arrow.down")
                        .labelStyle(.iconOnly).font(.title3)
                        .frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(library.busy).help("Import audio or video")
                Button { setup.wrappedValue = true } label: {
                    Label {
                        Text("Record…")
                    } icon: {
                        Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    }
                }.fixedSize().disabled(library.busy)
            }
            .padding(.horizontal, 16).padding(.vertical, 18)

            HStack(spacing: 8) {
                SettingsSearch(prompt: "Search library", query: query.projectedValue)
                Toggle("Favorites", systemImage: favorites.wrappedValue ? "star.fill" : "star",
                       isOn: favorites.projectedValue)
                    .toggleStyle(.button).labelStyle(.iconOnly).help("Show favorites only")
            }.padding(.horizontal, 16).padding(.bottom, 16)
            Divider()
            List(matches, selection: Binding(get: { library.selection }, set: { id in
                if let item = library.items.first(where: { $0.id == id }) { library.select(item) }
            })) { item in
                recordingRow(item)
            }
            .listStyle(.inset).scrollContentBackground(.hidden)
            .disabled(library.isRecording)
            .overlay {
                if matches.isEmpty && !library.items.isEmpty { Text("No matches").foregroundStyle(.secondary) }
            }
        }.background(.bar)
    }

    private func recordingRow(_ item: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                if item.document.favorite {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow)
                        .accessibilityLabel("Favorite")
                }
            }
            HStack(spacing: 8) {
                Text(item.date, format: .dateTime.month().day().hour().minute()).lineLimit(1).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let peaks = item.document.waveform, !peaks.isEmpty {
                    ConversationWaveform(peaks: peaks, progress: 0)
                        .frame(width: 46, height: 18).accessibilityHidden(true)
                }
                Text(Passage.time(item.duration)).monospacedDigit().fixedSize().foregroundStyle(.secondary)
            }.font(.callout)
            if library.processing == item.id { Text("Processing…").font(.caption) }
            else if library.recording == item.id { Text("Recording").font(.caption) }
            else if item.document.passages.isEmpty { Text("Audio only").font(.caption) }
        }.padding(.vertical, 9).help(item.title)
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.allowsMultipleSelection = false
        panel.message = "Dictate saves a local audio copy. The original stays where it is."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        favorites.wrappedValue = false
        query.wrappedValue = ""
        library.importMedia(url)
    }
}

private struct RecordingSetup: View {
    let model: DictationModel
    let start: (String?, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    private var microphone = SwiftUI.State(initialValue: "")
    private var system = SwiftUI.State(initialValue: false)
    private var allowed = SwiftUI.State(initialValue: false)
    private var requested = SwiftUI.State(initialValue: false)
    private let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                                                           mediaType: .audio, position: .unspecified).devices

    init(model: DictationModel, start: @escaping (String?, Bool) -> Void) {
        self.model = model
        self.start = start
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New recording").font(.title2.bold())
            Text("Ask everyone before recording. Audio and live transcription stay on this Mac.")
                .fixedSize(horizontal: false, vertical: true)
            Picker("Microphone", selection: microphone.projectedValue) {
                Text("System Default").tag("")
                ForEach(devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            Toggle("Include system audio", isOn: system.projectedValue)
                .onChange(of: system.wrappedValue) { _, enabled in
                    allowed.wrappedValue = enabled && Permissions.systemAudioAllowed
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    if system.wrappedValue { allowed.wrappedValue = Permissions.systemAudioAllowed }
                }
            if system.wrappedValue {
                Text("Records sound from other apps, including alerts and calls. No video is saved. Use headphones to avoid echo.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !allowed.wrappedValue {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Screen & System Audio Recording").fontWeight(.medium)
                        if requested.wrappedValue {
                            Text("Enable \(Installation.current.name) in System Settings. If Start Recording stays dimmed, click Cancel, choose Quit \(Installation.current.name) from the menu bar, then reopen the app.")
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Open System Settings…") { Permissions.openSystemAudioSettings() }
                        } else {
                            Text("Allow access before recording, or turn off system audio to use only the microphone.")
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Allow System Audio…") {
                                requested.wrappedValue = true
                                Permissions.requestSystemAudio()
                                allowed.wrappedValue = Permissions.systemAudioAllowed
                            }
                        }
                    }
                    .font(.callout).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 10))
                }
            }
            if model.permissions.microphone != .granted {
                Button("Allow Microphone…") { model.requestMicrophone() }
            } else if !model.canRecordConversation {
                Text("Finish dictation or reading and wait for the speech model to load.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start Recording") {
                    if system.wrappedValue && !Permissions.systemAudioAllowed {
                        allowed.wrappedValue = false
                        return
                    }
                    start(microphone.wrappedValue.isEmpty ? nil : microphone.wrappedValue, system.wrappedValue)
                    dismiss()
                }.buttonStyle(.borderedProminent).tint(.red)
                .disabled(!model.canRecordConversation || (system.wrappedValue && !allowed.wrappedValue))
            }
        }.padding(24).frame(width: 420)
    }
}

private struct CaptureView: View {
    let library: Conversations

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Label(library.paused ? "Paused" : library.includesSystem ? "Microphone and system audio" : "Microphone",
                  systemImage: library.paused ? "pause.circle" : "record.circle.fill").foregroundStyle(.red)
            Text(library.recordedSeconds.map(Passage.time) ?? "Starting…")
                .font(.system(size: 44, weight: .medium, design: .rounded)).monospacedDigit()
            ProgressView(value: Double(library.level)).frame(width: 240).accessibilityLabel("Audio level")
            Text(library.draft.isEmpty ? "Live draft will appear here" : library.draft)
                .foregroundStyle(.secondary).lineLimit(5).truncationMode(.head).frame(height: 110)
            HStack(spacing: 14) {
                Button(library.paused ? "Resume" : "Pause",
                       systemImage: library.paused ? "play.fill" : "pause.fill") { library.togglePause() }
                    .disabled(library.recordedSeconds == nil)
                Button("Bookmark", systemImage: "bookmark") {
                    if let id = library.recording, let time = library.recordedSeconds { library.bookmark(id, at: time) }
                }.disabled(library.recordedSeconds == nil)
                Button("Stop", systemImage: "stop.fill") { library.stop() }.tint(.red).buttonStyle(.borderedProminent)
            }.controlSize(.large)
            if let marks = library.selected?.document.bookmarks, !marks.isEmpty {
                Text(marks.map(Passage.time).joined(separator: "   ")).lineLimit(2).monospacedDigit()
            }
            Spacer()
            Text("Closing this window stops recording. Dictate transcribes the saved audio after you stop.")
                .foregroundStyle(.secondary).font(.callout).multilineTextAlignment(.center)
        }.padding(28).frame(maxWidth: .infinity)
    }
}
