import AppKit
import DictateCore
import SwiftUI
import UniformTypeIdentifiers

struct ConversationsView: View {
    let model: DictationModel
    let library: Conversations
    private var confirmSummary = SwiftUI.State(initialValue: false)
    private var exportError = SwiftUI.State(initialValue: String?.none)

    init(model: DictationModel, library: Conversations) {
        self.model = model
        self.library = library
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let seconds = library.recordedSeconds {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                    Text("Recording").bold()
                    Text(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                    Spacer()
                    Button("Stop and Transcribe", systemImage: "stop.fill") { library.stop() }
                        .buttonStyle(.borderedProminent).tint(.red)
                } else {
                    if let activity = library.activity {
                        ProgressView().controlSize(.small)
                        Text(activity)
                        Button("Cancel") { library.cancelProcessing() }
                    } else {
                        Text("Ask everyone before recording. Only your microphone is captured.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.permissions.microphone != .granted {
                        Button("Allow Microphone…") { model.requestMicrophone() }
                    } else {
                        Button("Record", systemImage: "record.circle") { model.recordConversation() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.canRecordConversation)
                            .help("Finish dictation and wait for the speech model to load before recording.")
                    }
                }
            }
            .padding()
            Divider()
            HStack(spacing: 0) {
                List(library.items, selection: Binding(
                    get: { library.selected?.id },
                    set: { id in
                        guard let item = library.items.first(where: { $0.id == id }) else { return }
                        library.select(item)
                    }
                )) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.date, format: .dateTime.month().day().year()).fontWeight(.medium)
                        Text(item.date, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }
                .disabled(library.busy)
                .frame(width: 172)
                Divider()
                if let item = library.selected {
                    detail(item)
                } else {
                    ContentUnavailableView("Record a conversation", systemImage: "waveform",
                        description: Text("Stop recording to get a local, timestamped transcript."))
                }
            }
            Divider()
            if let error = exportError.wrappedValue ?? library.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled).padding(10)
            }
            Text("Audio, transcripts and summaries stay in the Conversations folder on this Mac. Closing this window stops recording. Summaries require sending text to ChatGPT.")
                .font(.callout).foregroundStyle(.secondary).padding(12)
        }
        .frame(minWidth: 680, minHeight: 420)
        .onAppear { library.load() }
        .onDisappear { library.stop() }
        .onChange(of: library.selected?.id) { exportError.wrappedValue = nil }
    }

    private func detail(_ item: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(item.date.formatted(date: .long, time: .shortened)).font(.title2.bold())
            if library.isRecording {
                ContentUnavailableView("Listening", systemImage: "mic.fill",
                    description: Text("Fn dictation pauses while recording."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !library.summary.isEmpty {
                            Text("ChatGPT summary").font(.headline)
                            Text(library.summary)
                            Divider()
                        }
                        Text("Transcript").font(.headline)
                        if !library.transcript.isEmpty {
                            Text(library.transcript)
                        } else if !library.busy {
                            Button("Transcribe on This Mac") { library.transcribe() }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                HStack {
                    Button("Show Audio") { NSWorkspace.shared.activateFileViewerSelecting([item.audio]) }
                    Spacer()
                    if !library.transcript.isEmpty {
                        if library.summary.isEmpty {
                            if case .signedIn = model.chatGPTSignInStatus {
                                Button("Summarize…") { confirmSummary.wrappedValue = true }
                            } else {
                                Button("Sign In for Summary…") { model.signInWithChatGPT() }
                            }
                        }
                        Button("Export Text…") { export(item) }
                    }
                }.disabled(library.busy)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(20)
        .alert("Send this transcript to ChatGPT?", isPresented: confirmSummary.projectedValue) {
            Button("Cancel", role: .cancel) {}
            Button("Send Transcript") {
                if let account = model.chatGPTAccount { library.summarize(using: account) }
            }
        } message: {
            Text("The full transcript is sent through your signed-in account. Audio stays on this Mac. Only continue if everyone agrees to sharing the text.")
        }
    }

    private func export(_ item: Conversation) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Conversation-\(item.id.uuidString.prefix(8)).txt"
        let text = library.summary.isEmpty ? library.transcript :
            "ChatGPT summary\n\n\(library.summary)\n\nTranscript\n\n\(library.transcript)"
        exportError.wrappedValue = nil
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try text.write(to: url, atomically: true, encoding: .utf8) }
        catch { exportError.wrappedValue = error.localizedDescription }
    }
}
