import DictateCore
import SwiftUI

struct HistoryPane: View {
    let model: DictationModel
    private var query = SwiftUI.State(initialValue: "")
    private var expanded = SwiftUI.State(initialValue: UUID?.none)
    private var pendingRetention = SwiftUI.State(initialValue: HistoryRetention?.none)
    private var deleting = SwiftUI.State(initialValue: DictationResult?.none)
    private var confirmingClear = SwiftUI.State(initialValue: false)

    init(model: DictationModel) { self.model = model }

    var body: some View {
        let search = query.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = search.isEmpty ? model.history : model.history.filter {
            $0.text.localizedStandardContains(search) || $0.raw.localizedStandardContains(search)
                || $0.app?.localizedStandardContains(search) == true
        }
        @Bindable var model = model
        VStack(spacing: 10) {
            HStack {
                Toggle("Save dictation history", isOn: $model.settings.saveHistory)
                Spacer()
                Picker("Keep history", selection: Binding(get: { model.settings.retention }, set: { value in
                    if value == .forever { model.settings.retention = value }
                    else if value != model.settings.retention { pendingRetention.wrappedValue = value }
                })) {
                    ForEach(HistoryRetention.allCases, id: \.self) { Text($0.label).tag($0) }
                }.fixedSize()
            }
            if !model.settings.saveHistory {
                Text("New dictations won’t be saved. Copy Last still works until you quit. Existing entries follow the selected retention period.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = model.historyError { Text(error).foregroundStyle(.red) }
            HStack(spacing: 12) {
                SettingsSearch(prompt: "Filter by text, original transcript or app", query: query.projectedValue)
                Button("Clear All…") { confirmingClear.wrappedValue = true }
                    .disabled(model.history.isEmpty)
            }
            List(matches) { entry in
                historyRow(entry).padding(.vertical, 10)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    .alignmentGuide(.listRowSeparatorTrailing) { $0.width }
            }
            .settingsList()
            .overlay {
                if model.history.isEmpty {
                    ContentUnavailableView(model.settings.saveHistory ? "No dictations yet" : "History saving is off", systemImage: "waveform")
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .padding(20)
        .confirmationDialog("Change history retention?", isPresented: Binding(
            get: { pendingRetention.wrappedValue != nil },
            set: { if !$0 { pendingRetention.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: pendingRetention.wrappedValue) { value in
            Button("Keep for \(value.label)", role: .destructive) { model.settings.retention = value }
        } message: { value in
            Text("Permanently delete dictations older than \(value.label) now and as they expire on this Mac. Removing entries resets pending suggestions. Conversations and saved rules stay.")
        }
        .confirmationDialog("Delete this dictation?", isPresented: Binding(
            get: { deleting.wrappedValue != nil }, set: { if !$0 { deleting.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: deleting.wrappedValue) { entry in
            Button("Delete Dictation", role: .destructive) { model.deleteHistoryEntry(entry) }
        } message: { _ in
            Text("Delete the original and revised text from this Mac’s history and reset pending suggestions. Saved rules stay.")
        }
        .confirmationDialog("Clear all history?", isPresented: confirmingClear.projectedValue) {
            Button("Clear History", role: .destructive) { model.clearHistory() }
        } message: {
            Text("Delete all dictations on this Mac, including any hidden by search, and discard pending suggestions? Conversation recordings and saved rules will stay.")
        }
    }

    private func historyRow(_ entry: DictationResult) -> some View {
        let open = expanded.wrappedValue == entry.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Button {
                    expanded.wrappedValue = open ? nil : entry.id
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 10)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                if let app = entry.app { Text(app).fontWeight(.medium).lineLimit(1) }
                                Text(entry.date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                                    .foregroundStyle(.secondary)
                                if let recovery = entry.captureRecovery {
                                    Label(recovery == .audioGap ? "Audio gap" : "Fn interrupted",
                                          systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                                }
                                if entry.fallback {
                                    Label("Fallback", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                                } else if entry.cleanupTrace?.partial == true {
                                    Label("Partial cleanup", systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                                }
                            }.font(.callout)
                            Text(entry.text).lineLimit(open ? nil : 3)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(open ? "Hide original transcript" : "Show original transcript and actions")
                Button("Copy", systemImage: "doc.on.doc") { model.copyText(entry) }
                    .buttonStyle(.borderless).font(.callout)
            }
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                    Text("Original Transcript").font(.callout.weight(.medium))
                    Text(entry.raw).textSelection(.enabled)
                    Text(details(entry)).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Delete…", role: .destructive) { deleting.wrappedValue = entry }
                        Spacer()
                        Button("Copy Original") { model.copyRaw(entry) }
                        Button("Clean Again and Copy") { model.recleanHistoryEntry(entry) }
                    }
                    Text("Clean Again sends the original to ChatGPT. Only a full cleanup replaces the result in History.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .padding(.leading, 18)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func details(_ entry: DictationResult) -> String {
        let seconds = String(format: "%.1f s", entry.audioSeconds)
        var cleanup = entry.skipped ? "cleanup skipped" : "cleanup \(Int(entry.cleanupMs)) ms"
        if let trace = entry.cleanupTrace {
            if trace.retries > 0 { cleanup += " · retries \(trace.retries)" }
            if trace.partial { cleanup += " · kept some original wording" }
            if !entry.fallback, let issue = trace.issues.first { cleanup += " · rejected reply \(issue.rawValue)" }
        }
        let fallback = entry.fallback
            ? " · used original transcript" + (entry.fallbackReason.map { ": \($0.detail)" } ?? "") : ""
        let trimmed = entry.removedEcho ? " · removed repeated text" : ""
        let delivery = entry.pasteMs.map { " · release to paste \(Int($0)) ms" } ?? ""
        let style = entry.style.map { " · \($0.rawValue) style" } ?? ""
        return "\(seconds) spoken · speech \(Int(entry.asrMs)) ms · \(cleanup)\(delivery)\(fallback)\(trimmed)\(style)"
    }
}
