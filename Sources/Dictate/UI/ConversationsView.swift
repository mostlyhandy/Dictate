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
            sidebar.frame(width: 248)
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
            HStack {
                Button("Record…", systemImage: "record.circle.fill") { setup.wrappedValue = true }
                    .buttonStyle(.borderedProminent).tint(.red)
                Spacer()
                Button("Import…", systemImage: "square.and.arrow.down", action: importFile)
            }.padding(14).disabled(library.busy)
            HStack {
                SettingsSearch(prompt: "Search library", query: query.projectedValue)
                Toggle("Favorites", systemImage: favorites.wrappedValue ? "star.fill" : "star",
                       isOn: favorites.projectedValue)
                    .toggleStyle(.button).labelStyle(.iconOnly).help("Show favorites only")
            }.padding(.horizontal, 12).padding(.bottom, 10)
            List(matches, selection: Binding(get: { library.selection }, set: { id in
                if let item = library.items.first(where: { $0.id == id }) { library.select(item) }
            })) { item in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(item.title).font(.headline).lineLimit(1)
                        if item.document.favorite { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                    }
                    HStack {
                        Text(item.date, format: .dateTime.month().day().hour().minute())
                        Spacer()
                        Text(Passage.time(item.duration)).monospacedDigit()
                    }.font(.caption).foregroundStyle(.secondary)
                    if let peaks = item.document.waveform, !peaks.isEmpty {
                        Canvas { context, size in
                            let step = size.width / Double(peaks.count)
                            for i in stride(from: 0, to: peaks.count, by: 3) {
                                let height = max(1, CGFloat(peaks[i]) * size.height)
                                let rect = CGRect(x: Double(i) * step, y: (size.height - height) / 2, width: 1.5, height: height)
                                context.fill(Path(rect), with: .foreground)
                            }
                        }.frame(height: 16).opacity(0.55).accessibilityHidden(true)
                    }
                    if library.processing == item.id { Text("Processing…").font(.caption) }
                    else if library.recording == item.id { Text("Recording").font(.caption) }
                    else if item.document.passages.isEmpty { Text("Audio only").font(.caption) }
                }.padding(.vertical, 6)
            }
            .listStyle(.sidebar).disabled(library.isRecording)
            .overlay {
                if matches.isEmpty && !library.items.isEmpty { Text("No matches").foregroundStyle(.secondary) }
            }
        }.background(.bar)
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
            if system.wrappedValue {
                Text("Captures other apps, including alerts and calls. macOS may ask for Screen & System Audio Recording permission. No video is saved. Use headphones to avoid echo.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                    start(microphone.wrappedValue.isEmpty ? nil : microphone.wrappedValue, system.wrappedValue)
                    dismiss()
                }.buttonStyle(.borderedProminent).tint(.red).disabled(!model.canRecordConversation)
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
