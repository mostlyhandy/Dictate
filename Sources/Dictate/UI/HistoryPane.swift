import DictateCore
import SwiftUI

struct HistoryPane: View {
    let model: DictationModel
    private var query = SwiftUI.State(initialValue: "")
    private var expanded = SwiftUI.State(initialValue: UUID?.none)
    private var confirmingClear = SwiftUI.State(initialValue: false)

    init(model: DictationModel) { self.model = model }

    var body: some View {
        let search = query.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = search.isEmpty ? model.history : model.history.filter {
            $0.text.localizedStandardContains(search) || $0.raw.localizedStandardContains(search)
                || $0.app?.localizedStandardContains(search) == true
        }
        VStack(spacing: 10) {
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
                    ContentUnavailableView("No dictations yet", systemImage: "waveform",
                                           description: Text("Hold Fn, speak and release to dictate."))
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
        }
        .padding(20)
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
                                if entry.fallback {
                                    Label("Fallback", systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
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
                        Button("Copy Original") { model.copyRaw(entry) }
                        Button("Clean Again and Copy") { model.recleanHistoryEntry(entry) }
                    }
                    Text("Clean Again sends the original to ChatGPT and replaces the result in history.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .padding(.leading, 18)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func details(_ entry: DictationResult) -> String {
        let seconds = String(format: "%.1f s", entry.audioSeconds)
        let cleanup = entry.skipped ? "cleanup skipped" : "cleanup \(Int(entry.cleanupMs)) ms"
        let fallback = entry.fallback
            ? " · raw transcript pasted" + (entry.fallbackReason.map { ": \($0.detail)" } ?? "") : ""
        let trimmed = entry.trimmedEcho.map { " · cut repeated “\($0)”" } ?? ""
        let style = entry.style.map { " · \($0.rawValue) style" } ?? ""
        return "\(seconds) spoken · speech \(Int(entry.asrMs)) ms · \(cleanup)\(fallback)\(trimmed)\(style)"
    }
}
