import AppKit
import DictateCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
private final class EditorState {
    var player = ConversationPlayer()
    var query = ""
    var notes = false
    var review = false
    var editing: Passage?
    var title = ""
    var renaming = false
    var deleting = false
    var sending = false
    var detecting = false
    var restoring: ConversationRevision?
    var focus: UUID?
}

struct ConversationEditor: View {
    let model: DictationModel
    let library: Conversations
    let item: Conversation
    private var state = SwiftUI.State(initialValue: EditorState())
    private var editor: EditorState { state.wrappedValue }
    private var doc: ConversationDocument { item.document }
    private var locked: Bool { library.processing == item.id || item.problem != nil }

    init(model: DictationModel, library: Conversations, item: Conversation) {
        self.model = model
        self.library = library
        self.item = item
    }

    var body: some View {
        @Bindable var editor = editor
        VStack(spacing: 0) {
            header
            if let problem = item.problem {
                ContentUnavailableView("Couldn’t open transcript", systemImage: "exclamationmark.triangle",
                                       description: Text(problem))
            } else if doc.passages.isEmpty {
                VStack(spacing: 14) {
                    Spacer()
                    Image(systemName: "waveform").font(.largeTitle).foregroundStyle(.secondary)
                    Text(locked ? "Working on your transcript" : "Audio saved").font(.title3.bold())
                    if !locked {
                        Button("Transcribe on This Mac") { library.transcribe() }.disabled(library.busy)
                    }
                    Spacer()
                }
            } else {
                HStack(spacing: 12) {
                    Picker("View", selection: $editor.notes) {
                        Text("Transcript").tag(false)
                        Text("Notes").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                    if !editor.notes {
                        SettingsSearch(prompt: "Find text or speaker", query: $editor.query).frame(maxWidth: 228)
                        Toggle("Review uncertain words", systemImage: "exclamationmark.bubble", isOn: $editor.review)
                            .toggleStyle(.button).labelStyle(.iconOnly).help("Show passages with uncertain words")
                    }
                }.frame(minHeight: 28).padding(.horizontal, 24).padding(.bottom, 16)
                Divider()
                if editor.notes { notes } else { transcript }
            }
            Divider()
            PlaybackBar(item: item, player: editor.player) { library.bookmark(item.id, at: $0) }
                .disabled(item.problem != nil && item.duration == 0)
        }
        .task(id: item.id) { await editor.player.load(item) }
        .onDisappear { editor.player.pause(); model.editingConversation = false }
        .sheet(item: $editor.editing, onDismiss: { model.editingConversation = false }) { line in
            PassageEditor(line: line, speakers: doc.speakers) { text, name, all in
                library.edit(item.id, passage: line.id, text: text, speaker: name, all: all)
            }
        }
        .onChange(of: editor.renaming) { _, active in model.editingConversation = active }
        .alert("Rename conversation", isPresented: $editor.renaming) {
            TextField("Title", text: $editor.title)
            Button("Cancel", role: .cancel) {}
            Button("Save") { library.rename(item.id, to: editor.title) }
        }
        .alert("Move this conversation to Trash?", isPresented: $editor.deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) { editor.player.pause(); library.trash(item.id) }
        } message: { Text("This moves the audio copy, transcript, revisions and notes to the Mac’s Trash. Imported originals stay in place.") }
        .alert("Send this transcript to ChatGPT?", isPresented: $editor.sending) {
            Button("Cancel", role: .cancel) {}
            Button("Send Transcript") {
                if let account = model.chatGPTAccount { library.summarize(using: account) }
            }
        } message: {
            Text("The full current transcript, including speaker names, goes to your signed-in account. Audio stays here. Only continue with everyone’s permission. New notes replace the current notes.")
        }
        .alert("Detect speakers on this Mac?", isPresented: $editor.detecting) {
            Button("Cancel", role: .cancel) {}
            Button("Detect Speakers") { library.detectSpeakers() }
        } message: {
            Text("Downloads speaker models from Hugging Face if needed. Detection replaces speaker labels and may make mistakes. You can undo the change. No audio is sent.")
        }
        .confirmationDialog("Undo this change and every later edit?", isPresented: Binding(
            get: { editor.restoring != nil }, set: { if !$0 { editor.restoring = nil } }
        ), titleVisibility: .visible, presenting: editor.restoring) { revision in
            Button("Undo Through This Edit", role: .destructive) { library.undo(item.id, through: revision.id) }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.title.bold()).lineLimit(1).help(item.title)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    Text(item.date, format: .dateTime.month().day().year().hour().minute())
                    Text("·")
                    Text(Passage.time(item.duration)).monospacedDigit()
                    if !doc.speakers.isEmpty {
                        Text("·")
                        Text(doc.speakers.count == 1 ? "1 speaker" : "\(doc.speakers.count) speakers")
                    }
                }.font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Favorite", systemImage: doc.favorite ? "star.fill" : "star") { library.favorite(item.id) }
                .foregroundStyle(doc.favorite ? Color.yellow : .secondary).disabled(item.problem != nil)
                .help("Toggle favorite")
            Menu("Export", systemImage: "square.and.arrow.up") {
                ForEach(ConversationExport.allCases, id: \.self) { format in
                    Button("\(format.label) (.\(format.rawValue))…") { export(format) }
                }
                if doc.stale { Text("Outdated notes won’t be exported.") }
            }.disabled(doc.passages.isEmpty || item.problem != nil).help("Export transcript")
            Menu("More", systemImage: "ellipsis.circle") {
                Button("Rename…") { editor.title = item.title; editor.renaming = true }.disabled(item.problem != nil)
                Button("Show Audio in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.audio]) }
                Divider()
                Button("Detect Speakers…") { editor.detecting = true }
                    .disabled(library.busy || doc.passages.isEmpty || item.problem != nil)
                if let last = doc.revisions.last {
                    Button("Undo \(last.action)") { library.undo(item.id, through: last.id) }.disabled(locked)
                    Menu("Revision History") {
                        ForEach(doc.revisions.reversed()) { revision in
                            Button("\(revision.action) · \(revision.date.formatted())") { editor.restoring = revision }
                        }
                    }.disabled(locked)
                }
                Divider()
                Button("Move to Trash…", role: .destructive) { editor.deleting = true }.disabled(library.processing == item.id)
            }.help("More actions")
        }
        .labelStyle(.iconOnly).menuIndicator(.hidden).controlSize(.large)
        .padding(.horizontal, 24).padding(.vertical, 18)
    }

    private var transcript: some View {
        let speakers = doc.speakers
        let active = doc.passages.last { $0.start <= editor.player.position }?.id
        let matches = doc.passages.filter {
            (!editor.review || !$0.uncertain.isEmpty) &&
                (editor.query.isEmpty || $0.label.localizedStandardContains(editor.query))
        }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(matches) { line in
                        passage(line, active: line.id == active, speakers: speakers).id(line.id)
                    }
                }.padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
            }
            .overlay {
                if matches.isEmpty { Text("No matching passages").foregroundStyle(.secondary) }
            }
            .onChange(of: active) { _, id in
                if editor.player.playing, let id { proxy.scrollTo(id, anchor: .center) }
            }
            .onAppear {
                if let id = editor.focus { proxy.scrollTo(id, anchor: .center); editor.focus = nil }
            }
        }
    }

    private func passage(_ line: Passage, active: Bool, speakers: [String]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                editor.player.seek(line.start, play: true)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if !line.speaker.isEmpty {
                            let colors: [Color] = [.accentColor, .teal, .purple, .indigo, .pink]
                            let index = speakers.firstIndex(of: line.speaker) ?? 0
                            Circle().fill(colors[index % colors.count]).frame(width: 8, height: 8)
                            Text(line.speaker).font(.headline).lineLimit(1)
                        }
                        Text(line.timestamp).font(.callout.monospacedDigit())
                            .foregroundStyle(active ? Color.accentColor : .secondary).fixedSize()
                    }
                    Text(line.text).font(.system(size: 16)).lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                    if !line.uncertain.isEmpty {
                        Label("Check \(line.uncertain.joined(separator: ", "))", systemImage: "exclamationmark.bubble")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Play from here")
            Button("Edit text or speaker", systemImage: "pencil") {
                editor.player.pause()
                model.editingConversation = true
                editor.editing = line
            }
            .buttonStyle(.borderless).labelStyle(.iconOnly).foregroundStyle(.secondary)
            .disabled(locked).help("Edit text or speaker")
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(active ? Color.accentColor.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(alignment: .leading) {
            if active { Capsule().fill(.tint).frame(width: 3).padding(.vertical, 10) }
        }
        .contextMenu {
            Button("Copy Passage") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(line.label, forType: .string)
            }
        }
    }

    private var notes: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Button("Local Highlights") { library.localNotes() }.disabled(locked)
                    if library.canSummarizeLocally {
                        Button("Summarize on Mac") { library.summarizeLocally() }.disabled(library.busy)
                    }
                    if case .signedIn = model.chatGPTSignInStatus {
                        Button("Summarize with ChatGPT…") { editor.sending = true }.disabled(library.busy)
                    } else {
                        Button("Sign In for ChatGPT…") { model.signInWithChatGPT() }
                    }
                }
                Text("Local highlights pick out exact quotes using keywords. Generating new notes replaces the current set.")
                    .font(.callout).foregroundStyle(.secondary)
                if let provider = doc.notesProvider {
                    Text(doc.stale ? "Transcript changed. Refresh these notes before sharing." : "\(provider) · Select a point to hear its source.")
                        .foregroundStyle(doc.stale ? Color.orange : .secondary)
                }
                let categories = doc.notes.reduce(into: [String]()) { names, note in
                    if !names.contains(note.category) { names.append(note.category) }
                }
                ForEach(categories, id: \.self) { category in
                    Text(category).font(.title3.bold()).padding(.top, 6).accessibilityAddTraits(.isHeader)
                    ForEach(doc.notes.filter { $0.category == category }) { note in
                        if let line = doc.passages.first(where: { $0.id == note.source }) {
                            Button {
                                editor.focus = line.id
                                editor.query = ""
                                editor.review = false
                                editor.notes = false
                                editor.player.seek(line.start, play: true)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(line.timestamp).font(.callout.monospacedDigit()).foregroundStyle(.tint)
                                    Text(note.text).font(.system(size: 15)).lineSpacing(3)
                                        .fixedSize(horizontal: false, vertical: true)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityHint("Play source passage")
                        }
                    }
                }
                if !item.oldSummary.isEmpty {
                    Divider()
                    Text("Original ChatGPT summary").font(.headline)
                    Text(item.oldSummary).textSelection(.enabled)
                }
            }.padding(24).frame(maxWidth: 820, alignment: .leading).frame(maxWidth: .infinity)
        }
    }

    private func export(_ format: ConversationExport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        panel.nameFieldStringValue = item.title.replacingOccurrences(of: "/", with: "-") + "." + format.rawValue
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try item.writeExport(format, to: url) }
        catch { library.error = error.localizedDescription }
    }
}

private struct PassageEditor: View {
    let line: Passage
    let speakers: [String]
    let save: (String, String, Bool) -> Bool
    private var failed = SwiftUI.State(initialValue: false)
    @Environment(\.dismiss) private var dismiss
    private var text: SwiftUI.State<String>
    private var name: SwiftUI.State<String>
    private var all = SwiftUI.State(initialValue: false)

    init(line: Passage, speakers: [String], save: @escaping (String, String, Bool) -> Bool) {
        self.line = line
        self.speakers = speakers
        self.save = save
        text = .init(initialValue: line.text)
        name = .init(initialValue: line.speaker)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit passage · \(line.timestamp)").font(.title2.bold())
            HStack {
                TextField("Speaker name", text: name.projectedValue)
                if !speakers.isEmpty {
                    Menu("Assign to") {
                        ForEach(speakers, id: \.self) { speaker in Button(speaker) { name.wrappedValue = speaker } }
                    }.fixedSize()
                }
            }
            if !line.speaker.isEmpty {
                Toggle("Apply name to every passage by \(line.speaker)", isOn: all.projectedValue)
                if all.wrappedValue && speakers.contains(name.wrappedValue) && name.wrappedValue != line.speaker {
                    Text("This merges the two speaker labels.").foregroundStyle(.secondary)
                }
            }
            if failed.wrappedValue {
                Text("Couldn’t save. Copy your text before closing this editor.").foregroundStyle(.red)
            }
            TextEditor(text: text.projectedValue).font(.system(size: 15)).lineSpacing(3)
                .scrollContentBackground(.hidden).frame(height: 110).padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if save(text.wrappedValue, name.wrappedValue, all.wrappedValue) { dismiss() }
                    else { failed.wrappedValue = true }
                }.keyboardShortcut(.defaultAction).disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 480)
    }
}
