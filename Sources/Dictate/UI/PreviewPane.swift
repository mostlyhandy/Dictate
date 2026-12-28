import DictateCore
import SwiftUI

struct PreviewPane: View {
    static let waitingHint = "Finish your work, then choose Quit Dictate from the waveform menu. Preview will take over Fn automatically."

    let model: DictationModel
    private let review = SwiftUI.State<PreviewTransfer?>(initialValue: nil)
    private let notice = SwiftUI.State<String?>(initialValue: nil)
    private let problem = SwiftUI.State<String?>(initialValue: nil)

    init(model: DictationModel) { self.model = model }

    var body: some View {
        Form {
            Section {
                SettingsSummary(title: "Dictate Preview", subtitle: "Build " +
                    (Bundle.main.object(forInfoDictionaryKey: "DictatePreviewRevision") as? String ?? "local"))
                if model.waitingForDictate {
                    SettingsDescription(title: "Dictate is using Fn", detail: Self.waitingHint)
                }
                SwitchApp(model: model)
            } footer: {
                Text("Preview has its own settings, sign-in, history and recordings. It doesn’t sync or install public updates.")
            }
            Section {
                transfer("Import from Dictate", "Choose dictionary terms, saved rules and styles.", .intoPreview)
                transfer("Send to Dictate", "Add new terms and saved rules. Existing rules stay in place.", .intoDictate)
            } header: {
                Text("Profile on this Mac")
            } footer: {
                if model.waitingForDictate {
                    Text("Quit Dictate to review changes.")
                } else if !model.readyToRestart {
                    Text("Finish recording, playback or editing before transferring changes.")
                } else if let problem = problem.wrappedValue {
                    Text(problem).foregroundStyle(.red)
                } else if let notice = notice.wrappedValue {
                    Text(notice)
                }
            }
        }
        .sheet(item: review.projectedValue) { snapshot in
            ReviewTransfer(review: snapshot, model: model) { selected in
                do {
                    try model.applyTransfer(snapshot, selected: selected)
                    notice.wrappedValue = snapshot.direction == .intoPreview ? "Imported into Preview." : "Added to Dictate on this Mac."
                } catch { problem.wrappedValue = error.localizedDescription }
                review.wrappedValue = nil
            }
        }
    }

    private func transfer(_ title: String, _ detail: String, _ direction: PreviewTransfer.Direction) -> some View {
        HStack(spacing: 16) {
            SettingsDescription(title: title, detail: detail)
            Spacer()
            Button("Review…") {
                notice.wrappedValue = nil
                problem.wrappedValue = nil
                do { review.wrappedValue = try model.reviewTransfer(direction) }
                catch { problem.wrappedValue = error.localizedDescription }
            }
            .accessibilityLabel("Review \(title)")
            .disabled(model.waitingForDictate || !model.readyToRestart)
        }
    }
}

private struct ReviewTransfer: View {
    let review: PreviewTransfer
    let model: DictationModel
    let apply: (Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    private let selection = SwiftUI.State<Set<String>>(initialValue: [])
    private var selected: Set<String> {
        get { selection.wrappedValue }
        nonmutating set { selection.wrappedValue = newValue }
    }

    init(review: PreviewTransfer, model: DictationModel, apply: @escaping (Set<String>) -> Void) {
        self.review = review
        self.model = model
        self.apply = apply
    }

    private var importing: Bool { review.direction == .intoPreview }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(importing ? "Import from Dictate" : "Send to Dictate")
                .font(.title2.weight(.semibold))
            Text(importing
                ? "Only selected changes will apply to Preview. Check custom instructions before importing."
                : "Selected additions will sync to paired Macs and may be used for ChatGPT cleanup. Styles and deletions stay in Preview.")
                .fixedSize(horizontal: false, vertical: true)
            if review.conflicts > 0 {
                Text("Skipped \(review.conflicts) conflicting rules. Dictate keeps its existing versions.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if review.changes.isEmpty {
                ContentUnavailableView("No changes to copy", systemImage: "checkmark.circle")
            } else {
                List(review.changes) { change in
                    Toggle(isOn: Binding(get: { selected.contains(change.id) }, set: { enabled in
                        if enabled { selected.insert(change.id) } else { selected.remove(change.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: change.label)
                            if let old = change.replacing {
                                Text("Replaces in Preview: \(old)").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 5)
                    }.toggleStyle(.checkbox)
                }.listStyle(.bordered)
            }
            if model.waitingForDictate {
                Text("Quit Dictate and review again before copying.").foregroundStyle(.secondary)
            }
            HStack {
                if importing && !review.changes.isEmpty {
                    Button(selected.count == review.changes.count ? "Clear Selection" : "Select All") {
                        selected = selected.count == review.changes.count ? [] : Set(review.changes.map(\.id))
                    }
                }
                Spacer()
                Button(review.changes.isEmpty ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if !review.changes.isEmpty {
                    Button(importing ? "Import (\(selected.count))" : "Add to Dictate (\(selected.count))") { apply(selected) }
                        .buttonStyle(.borderedProminent)
                        .disabled(selected.isEmpty || !model.readyToRestart || model.waitingForDictate)
                }
            }
        }
        .padding(22)
        .frame(width: 540, height: 450)
    }
}
